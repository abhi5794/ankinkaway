use anyhow::{anyhow, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use anki::card::CardId;
use anki::collection::{Collection, CollectionBuilder};
use anki::decks::DeckId;
use anki::scheduler::answering::{CardAnswer, Rating};
use anki::template::RenderedNode;
use anki::timestamp::TimestampMillis;

const SOCK_PATH: &str = "/tmp/ankink-bridge.sock";

struct AppState {
    col: Option<Collection>,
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

fn handle_method(state: &Arc<Mutex<AppState>>, method: &str, params: Value) -> Result<Value> {
    let mut guard = state.lock().unwrap();
    match method {
        "ping" => Ok(serde_json::json!({ "status": "ok" })),

        "list_decks" => {
            let col = ensure_collection(&mut guard)?;
            let tree = col.deck_tree(None)?;
            let mut out = Vec::new();
            fn walk(node: &anki_proto::decks::DeckTreeNode, out: &mut Vec<Value>) {
                out.push(serde_json::json!({
                    "id": node.deck_id,
                    "name": node.name,
                    "level": node.level,
                    "new_count": node.new_count,
                    "learn_count": node.learn_count,
                    "review_count": node.review_count,
                }));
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
                let rendered = col.render_card(&card)?;
                let media_dir = data_dir.join("collection.media");
                Ok(serde_json::json!({
                    "has_card": true,
                    "card_id": card.id.0,
                    "note_id": card.note_id.0,
                    "front_html": rendered.question_html,
                    "back_html": rendered.answer_html,
                    "css": rendered.css,
                    "media_dir": media_dir.to_string_lossy(),
                    "counts": {
                        "new": queue.new_count,
                        "learn": queue.learning_count,
                        "review": queue.review_count,
                    },
                    "intervals": {
                        "again": queued.next_states.again_label,
                        "hard": queued.next_states.hard_label,
                        "good": queued.next_states.good_label,
                        "easy": queued.next_states.easy_label,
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
            col.answer_card_with_rating(CardId(card_id), rating)?;
            Ok(serde_json::json!({ "answered": true }))
        }

        "undo" => {
            let col = ensure_collection(&mut guard)?;
            let undone = col.undo()?;
            Ok(serde_json::json!({ "undone": undone.operation }))
        }

        "bury_card" => {
            let card_id = params["card_id"]
                .as_i64()
                .ok_or_else(|| anyhow!("missing card_id"))?;
            let col = ensure_collection(&mut guard)?;
            col.bury_cards(&[CardId(card_id)])?;
            Ok(serde_json::json!({ "buried": true }))
        }

        "sync_login" => {
            let user = params["username"].as_str().unwrap_or("");
            let pass = params["password"].as_str().unwrap_or("");
            let endpoint = params["endpoint"]
                .as_str()
                .filter(|s| !s.trim().is_empty());
            let col = ensure_collection(&mut guard)?;
            let auth = col.sync_login(user, pass, endpoint)?;
            Ok(serde_json::json!({
                "hkey": auth.hkey,
                "endpoint": auth.endpoint
            }))
        }

        "sync_collection" => {
            let hkey = params["hkey"]
                .as_str()
                .ok_or_else(|| anyhow!("missing hkey"))?;
            let endpoint = params["endpoint"]
                .as_str()
                .filter(|s| !s.trim().is_empty());
            let col = ensure_collection(&mut guard)?;
            let res = col.sync_collection(hkey, endpoint)?;
            let media_dir = guard.data_dir.join("collection.media");
            col.sync_media(&media_dir, hkey, endpoint)?;
            Ok(serde_json::json!({ "required": format!("{:?}", res.required) }))
        }

        _ => Err(anyhow!("unknown method: {}", method)),
    }
}

fn handle_client(stream: UnixStream, state: Arc<Mutex<AppState>>) {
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
                    error: Some(e.to_string()),
                },
            },
            Err(e) => RpcResponse {
                id: 0,
                ok: false,
                result: None,
                error: Some(e.to_string()),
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

    if Path::new(SOCK_PATH).exists() {
        let _ = fs::remove_file(SOCK_PATH);
    }

    let listener = UnixListener::bind(SOCK_PATH)?;
    let state = Arc::new(Mutex::new(AppState {
        col: None,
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
