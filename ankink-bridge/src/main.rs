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
use anki::timestamp::TimestampMillis;
use anki_proto::collection::{CloseCollectionRequest, OpenCollectionRequest};
use anki_proto::decks::DeckTreeNode;
use anki_proto::scheduler::bury_or_suspend_cards_request::Mode as BuryOrSuspendMode;
use anki_proto::sync::{
    sync_collection_response::ChangesRequired, FullUploadOrDownloadRequest, SyncAuth,
    SyncCollectionRequest, SyncLoginRequest,
};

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

fn wait_for_media_sync(backend: &Backend) {
    // Keep below ankink_rpc.lua's 30s TCP timeout (75 * 200ms = 15s max)
    for _ in 0..75 {
        if let Ok(st) = backend.media_sync_status() {
            if !st.active {
                break;
            }
        } else {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
}

fn run_sync(
    guard: &mut AppState,
    params: &Value,
    force_download: bool,
) -> Result<Value> {
    let hkey = params["hkey"]
        .as_str()
        .ok_or_else(|| anyhow!("missing hkey"))?
        .to_string();
    let mut endpoint = params["endpoint"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string);
    let data_dir = guard.data_dir.clone();

    // Drop local Collection handle before Backend opens/replaces collection.anki2
    guard.col = None;
    let backend = ensure_backend(guard)?;
    fs::create_dir_all(&data_dir)?;

    let col_path = data_dir.join("collection.anki2");
    let media_dir = data_dir.join("collection.media");
    let media_db = data_dir.join("collection.media.db2");

    let open_req = || OpenCollectionRequest {
        collection_path: col_path.to_string_lossy().into_owned(),
        media_folder_path: media_dir.to_string_lossy().into_owned(),
        media_db_path: media_db.to_string_lossy().into_owned(),
        ..Default::default()
    };

    backend.open_collection(open_req())?;

    let sync_res: Result<(String, Option<String>)> = (|| {
        let res = backend.sync_collection(SyncCollectionRequest {
            auth: Some(SyncAuth {
                hkey: hkey.clone(),
                endpoint: endpoint.clone(),
                io_timeout_secs: None,
            }),
            sync_media: !force_download,
        })?;

        if let Some(new_ep) = res.new_endpoint.as_ref().filter(|s| !s.trim().is_empty()) {
            endpoint = Some(new_ep.clone());
        }

        let req_kind = res.required();
        eprintln!(
            "ankink-bridge sync_collection: required={:?} force_download={} endpoint={:?}",
            req_kind, force_download, endpoint
        );

        let effective_label = if force_download {
            "FullDownload".to_string()
        } else {
            format!("{:?}", req_kind)
        };

        if force_download {
            // Close collection BEFORE full_upload_or_download so rslib can replace collection.anki2 cleanly
            let _ = backend.close_collection(CloseCollectionRequest {
                downgrade_to_schema11: false,
                ..Default::default()
            });
            backend.full_upload_or_download(FullUploadOrDownloadRequest {
                auth: Some(SyncAuth {
                    hkey: hkey.clone(),
                    endpoint: endpoint.clone(),
                    io_timeout_secs: None,
                }),
                upload: false,
                server_usn: Some(res.server_media_usn),
            })?;
            backend.open_collection(open_req())?;
            let _ = backend.sync_collection(SyncCollectionRequest {
                auth: Some(SyncAuth {
                    hkey: hkey.clone(),
                    endpoint: endpoint.clone(),
                    io_timeout_secs: None,
                }),
                sync_media: true,
            });
            wait_for_media_sync(backend);
        } else {
            match req_kind {
                ChangesRequired::FullDownload | ChangesRequired::FullUpload => {
                    let upload = matches!(req_kind, ChangesRequired::FullUpload);
                    let _ = backend.close_collection(CloseCollectionRequest {
                        downgrade_to_schema11: false,
                        ..Default::default()
                    });
                    backend.full_upload_or_download(FullUploadOrDownloadRequest {
                        auth: Some(SyncAuth {
                            hkey: hkey.clone(),
                            endpoint: endpoint.clone(),
                            io_timeout_secs: None,
                        }),
                        upload,
                        server_usn: Some(res.server_media_usn),
                    })?;
                    backend.open_collection(open_req())?;
                    let _ = backend.sync_collection(SyncCollectionRequest {
                        auth: Some(SyncAuth {
                            hkey: hkey.clone(),
                            endpoint: endpoint.clone(),
                            io_timeout_secs: None,
                        }),
                        sync_media: true,
                    });
                    wait_for_media_sync(backend);
                }
                ChangesRequired::FullSync => {
                    return Err(anyhow!(
                        "Full sync required (local and AnkiWeb diverged); use Force Download or delete /mnt/us/anki_data/collection.anki2*"
                    ));
                }
                ChangesRequired::NoChanges | ChangesRequired::NormalSync => {
                    wait_for_media_sync(backend);
                }
            }
        }

        Ok((effective_label, endpoint))
    })();

    let _ = backend.close_collection(CloseCollectionRequest {
        downgrade_to_schema11: false,
        ..Default::default()
    });

    let (req_label, final_endpoint) = sync_res?;
    Ok(serde_json::json!({
        "required": req_label,
        "endpoint": final_endpoint,
    }))
}

fn handle_method(state: &Arc<Mutex<AppState>>, method: &str, params: Value) -> Result<Value> {
    let mut guard = state.lock().unwrap();
    match method {
        "ping" => Ok(serde_json::json!({ "status": "ok" })),

        "list_decks" => {
            let col = ensure_collection(&mut guard)?;
            let tree = col.deck_tree(None)?;
            let mut out = Vec::new();
            fn walk(node: &DeckTreeNode, out: &mut Vec<Value>) {
                // Skip synthetic root node (deck_id == 0, empty name)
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
            Ok(serde_json::json!({ "decks": out }))
        }

        "select_deck" => {
            let deck_id = params["deck_id"].as_i64().unwrap_or(1);
            let col = ensure_collection(&mut guard)?;
            col.set_current_deck(DeckId(deck_id))?;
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
            let card_id = params["card_id"]
                .as_i64()
                .ok_or_else(|| anyhow!("missing card_id"))?;
            let ease = params["ease"].as_u64().unwrap_or(3);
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
            let card_id = params["card_id"]
                .as_i64()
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
            let force_download = params["force_download"].as_bool().unwrap_or(false);
            run_sync(&mut guard, &params, force_download)
        }

        "full_download" => run_sync(&mut guard, &params, true),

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
