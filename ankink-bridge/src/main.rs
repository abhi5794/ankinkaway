use anyhow::{anyhow, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use anki::backend::{init_backend, Backend};
use anki::card::CardId;
use anki::collection::{Collection, CollectionBuilder};
use anki::decks::DeckId;
use anki::scheduler::answering::{CardAnswer, Rating};
use anki::services::{BackendCollectionService, BackendSyncService};
use anki::timestamp::{TimestampMillis, TimestampSecs};
use anki_proto::collection::{CloseCollectionRequest, OpenCollectionRequest};
use anki_proto::decks::DeckTreeNode;
use anki_proto::scheduler::bury_or_suspend_cards_request::Mode as BuryOrSuspendMode;
use anki_proto::sync::{SyncAuth, SyncCollectionRequest, SyncLoginRequest};

const LISTEN_ADDR: &str = "127.0.0.1:47321";

struct AppState {
    col: Option<Collection>,
    backend: Option<Backend>,
    data_dir: PathBuf,
}

#[derive(Deserialize)]
struct RpcRequest {
    id: u64,
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Serialize)]
struct RpcResponse {
    id: u64,
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn ensure_collection(state: &mut AppState) -> Result<&mut Collection> {
    if state.col.is_none() {
        fs::create_dir_all(&state.data_dir)?;
        let col_path = state.data_dir.join("collection.anki2");
        let col = CollectionBuilder::new(&col_path).build()?;
        state.col = Some(col);
    }
    Ok(state.col.as_mut().unwrap())
}

fn ensure_backend(state: &mut AppState) -> Result<&Backend> {
    if state.backend.is_none() {
        let backend = init_backend(&[]).map_err(|e| anyhow!(e))?;
        state.backend = Some(backend);
    }
    Ok(state.backend.as_ref().unwrap())
}

/// Flatten the deck tree. The synthetic root node (id 0, empty name) is skipped, and counts are
/// only computed by Anki when a timestamp is passed to `deck_tree`.
fn collect_decks(col: &mut Collection) -> Result<Vec<Value>> {
    let tree = col.deck_tree(Some(TimestampSecs::now()))?;
    let mut out = Vec::new();
    fn walk(node: &DeckTreeNode, out: &mut Vec<Value>) {
        if node.deck_id != 0 {
            out.push(serde_json::json!({
                "id": node.deck_id,
                "name": node.name,
                "level": node.level,
                "new_count": node.new_count,
                "learn_count": node.learn_count,
                "review_count": node.review_count,
            }));
        }
        for child in &node.children {
            walk(child, out);
        }
    }
    walk(&tree, &mut out);
    Ok(out)
}

/// Ids can arrive as ints, floats (Lua numbers) or strings depending on the JSON encoder.
fn param_i64(v: &Value) -> Option<i64> {
    v.as_i64()
        .or_else(|| v.as_f64().map(|f| f as i64))
        .or_else(|| v.as_str().and_then(|s| s.trim().parse::<i64>().ok()))
}

fn handle_method(state: &Arc<Mutex<AppState>>, method: &str, params: Value) -> Result<Value> {
    let mut guard = state.lock().unwrap();
    match method {
        "ping" => Ok(serde_json::json!({ "status": "ok" })),

        "list_decks" => {
            let col = ensure_collection(&mut guard)?;
            let out = collect_decks(col)?;
            eprintln!("list_decks: {} decks", out.len());
            Ok(serde_json::json!({ "decks": out }))
        }

        "select_deck" => {
            let deck_id = param_i64(&params["deck_id"])
                .ok_or_else(|| anyhow!("missing or invalid deck_id: {}", params["deck_id"]))?;
            let col = ensure_collection(&mut guard)?;
            col.set_current_deck(DeckId(deck_id))?;
            eprintln!("select_deck: {}", deck_id);
            Ok(serde_json::json!({ "deck_id": deck_id }))
        }

        "get_next_card" => {
            let data_dir = guard.data_dir.clone();
            let col = ensure_collection(&mut guard)?;
            let mut queue = col.get_queued_cards(1, false)?;
            if let Some(queued) = queue.cards.pop() {
                let card = queued.card;
                let rendered = col.render_existing_card(card.id(), false, false)?;
                let labels = col.describe_next_states(&queued.states)?;
                let media_dir = data_dir.join("collection.media");
                Ok(serde_json::json!({
                    "has_card": true,
                    "card_id": card.id().0,
                    "note_id": card.note_id().0,
                    "front_html": rendered.question().into_owned(),
                    "back_html": rendered.answer().into_owned(),
                    "css": rendered.css,
                    "media_dir": media_dir.to_string_lossy(),
                    "counts": {
                        "new": queue.new_count,
                        "learn": queue.learning_count,
                        "review": queue.review_count,
                    },
                    "intervals": {
                        "again": labels.first().cloned().unwrap_or_default(),
                        "hard": labels.get(1).cloned().unwrap_or_default(),
                        "good": labels.get(2).cloned().unwrap_or_default(),
                        "easy": labels.get(3).cloned().unwrap_or_default(),
                    }
                }))
            } else {
                Ok(serde_json::json!({ "has_card": false }))
            }
        }

        "answer_card" => {
            let card_id = param_i64(&params["card_id"])
                .ok_or_else(|| anyhow!("missing card_id"))?;
            let ease = param_i64(&params["ease"]).unwrap_or(3);
            let rating = match ease {
                1 => Rating::Again,
                2 => Rating::Hard,
                3 => Rating::Good,
                4 => Rating::Easy,
                _ => Rating::Good,
            };
            let col = ensure_collection(&mut guard)?;
            let cid = CardId(card_id);
            let states = col.get_scheduling_states(cid)?;
            let new_state = match rating {
                Rating::Again => states.again,
                Rating::Hard => states.hard,
                Rating::Good => states.good,
                Rating::Easy => states.easy,
            };
            col.answer_card(&mut CardAnswer {
                card_id: cid,
                current_state: states.current,
                new_state,
                rating,
                answered_at: TimestampMillis::now(),
                milliseconds_taken: 0,
                custom_data: None,
                from_queue: false,
            })?;
            Ok(serde_json::json!({ "answered": true }))
        }

        "undo" => {
            let col = ensure_collection(&mut guard)?;
            let undone = col.undo()?;
            Ok(serde_json::json!({ "undone": format!("{:?}", undone.output.undone_op) }))
        }

        "bury_card" => {
            let card_id = param_i64(&params["card_id"])
                .ok_or_else(|| anyhow!("missing card_id"))?;
            let col = ensure_collection(&mut guard)?;
            col.bury_or_suspend_cards(&[CardId(card_id)], BuryOrSuspendMode::BuryUser)?;
            Ok(serde_json::json!({ "buried": true }))
        }

        "sync_login" => {
            let user = params["username"].as_str().unwrap_or("").to_string();
            let pass = params["password"].as_str().unwrap_or("").to_string();
            let endpoint = params["endpoint"]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string);
            let backend = ensure_backend(&mut guard)?;
            let auth = backend.sync_login(SyncLoginRequest {
                username: user,
                password: pass,
                endpoint,
            })?;
            Ok(serde_json::json!({
                "hkey": auth.hkey,
                "endpoint": auth.endpoint
            }))
        }

        "sync_collection" => {
            use anki_proto::sync::{
                sync_collection_response::ChangesRequired,
                FullUploadOrDownloadRequest,
            };
            let hkey = params["hkey"]
                .as_str()
                .ok_or_else(|| anyhow!("missing hkey"))?
                .to_string();
            let mut endpoint = params["endpoint"]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string);
            let data_dir = guard.data_dir.clone();
            // Drop local Collection handle before Backend opens it
            guard.col = None;
            let backend = ensure_backend(&mut guard)?;
            fs::create_dir_all(&data_dir)?;
            let col_path = data_dir.join("collection.anki2");
            let media_dir = data_dir.join("collection.media");
            let media_db = data_dir.join("collection.media.db2");
            backend.open_collection(OpenCollectionRequest {
                collection_path: col_path.to_string_lossy().into_owned(),
                media_folder_path: media_dir.to_string_lossy().into_owned(),
                media_db_path: media_db.to_string_lossy().into_owned(),
                ..Default::default()
            })?;
            let sync_res: Result<_> = (|| {
                let res = backend.sync_collection(SyncCollectionRequest {
                    auth: Some(SyncAuth {
                        hkey: hkey.clone(),
                        endpoint: endpoint.clone(),
                        io_timeout_secs: None,
                    }),
                    sync_media: true,
                })?;
                if let Some(new_ep) = res.new_endpoint.as_ref().filter(|s| !s.trim().is_empty()) {
                    endpoint = Some(new_ep.clone());
                }
                let req_kind = res.required();
                match req_kind {
                    ChangesRequired::FullDownload => {
                        eprintln!("sync: full download starting");
                        backend.full_upload_or_download(FullUploadOrDownloadRequest {
                            auth: Some(SyncAuth {
                                hkey: hkey.clone(),
                                endpoint: endpoint.clone(),
                                io_timeout_secs: None,
                            }),
                            upload: false,
                            server_usn: Some(res.server_media_usn),
                        })?;
                        eprintln!("sync: full download finished");
                    }
                    ChangesRequired::FullSync => {
                        return Err(anyhow!(
                            "Full sync required (local and AnkiWeb collections diverged); delete /mnt/us/anki_data/collection.anki2* to download from AnkiWeb"
                        ));
                    }
                    ChangesRequired::FullUpload => {
                        backend.full_upload_or_download(FullUploadOrDownloadRequest {
                            auth: Some(SyncAuth {
                                hkey: hkey.clone(),
                                endpoint: endpoint.clone(),
                                io_timeout_secs: None,
                            }),
                            upload: true,
                            server_usn: Some(res.server_media_usn),
                        })?;
                    }
                    ChangesRequired::NoChanges | ChangesRequired::NormalSync => {}
                }
                // Wait briefly for background media sync so close_collection doesn't abort it
                for _ in 0..300 {
                    if let Ok(st) = backend.media_sync_status() {
                        if !st.active {
                            break;
                        }
                    } else {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(200));
                }
                Ok((req_kind, endpoint))
            })();
            let _ = backend.close_collection(CloseCollectionRequest {
                downgrade_to_schema11: false,
                ..Default::default()
            });
            let (req_kind, final_endpoint) = match sync_res {
                Ok(v) => v,
                Err(e) => {
                    eprintln!("sync: failed: {:?}", e);
                    return Err(e);
                }
            };
            // A downloaded collection replaces collection.anki2; make sure no stale WAL/SHM from the
            // old (empty) database is picked up by the next open.
            if matches!(req_kind, ChangesRequired::FullDownload) {
                for ext in ["-wal", "-shm"] {
                    let _ = fs::remove_file(format!("{}{}", col_path.display(), ext));
                }
            }
            // Re-open from disk and report what we actually ended up with.
            guard.col = None;
            let col_bytes = fs::metadata(&col_path).map(|m| m.len()).unwrap_or(0);
            let deck_count = match ensure_collection(&mut guard).and_then(|c| collect_decks(c)) {
                Ok(d) => d.len() as i64,
                Err(e) => {
                    eprintln!("sync: could not read decks after sync: {:?}", e);
                    -1
                }
            };
            eprintln!(
                "sync: required={:?} collection_bytes={} decks={}",
                req_kind, col_bytes, deck_count
            );
            Ok(serde_json::json!({
                "required": format!("{:?}", req_kind),
                "endpoint": final_endpoint,
                "deck_count": deck_count,
                "collection_bytes": col_bytes,
            }))
        }

        _ => Err(anyhow!("unknown method: {}", method)),
    }
}

fn handle_client(stream: TcpStream, state: Arc<Mutex<AppState>>) {
    let reader_stream = match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    };
    let reader = BufReader::new(reader_stream);
    let mut writer = stream;

    for line in reader.lines().flatten() {
        if line.trim().is_empty() {
            continue;
        }
        let resp = match serde_json::from_str::<RpcRequest>(&line) {
            Ok(req) => match handle_method(&state, &req.method, req.params) {
                Ok(result) => RpcResponse {
                    id: req.id,
                    ok: true,
                    result: Some(result),
                    error: None,
                },
                Err(e) => RpcResponse {
                    id: req.id,
                    ok: false,
                    result: None,
                    error: Some(format!("{:?}", e)),
                },
            },
            Err(e) => RpcResponse {
                id: 0,
                ok: false,
                result: None,
                error: Some(format!("{:?}", e)),
            },
        };
        let mut encoded = serde_json::to_string(&resp).unwrap();
        encoded.push('\n');
        if writer.write_all(encoded.as_bytes()).is_err() {
            break;
        }
        let _ = writer.flush();
    }
}

fn main() -> Result<()> {
    let data_dir = std::env::args()
        .nth(1)
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/mnt/us/anki_data"));


    let listener = TcpListener::bind(LISTEN_ADDR)?;
    let state = Arc::new(Mutex::new(AppState {
        col: None,
        backend: None,
        data_dir,
    }));

    for stream in listener.incoming() {
        if let Ok(stream) = stream {
            let st = Arc::clone(&state);
            std::thread::spawn(move || handle_client(stream, st));
        }
    }
    Ok(())
}
