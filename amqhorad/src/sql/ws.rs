//! Hrana over WebSocket (protocols `hrana3`, `hrana2` and `hrana1`, JSON
//! only) at `/sql/<bucket>`, for libSQL clients given a `libsql://` or
//! `ws://` URL. The client authenticates in its `hello` with the secret key
//! as the token, as over HTTP with the bearer token.
//!
//! Streams and stored SQL belong to the socket: they end when it closes,
//! and a transaction left open in a stream rolls back. Each request on a
//! stream is a pipeline of one: it takes a turn at the bucket's writer queue
//! if it writes, registers the tables it made, and ends its turn. The
//! requests of a socket run one after the other, in the order they came.
//!
//! A cursor runs its batch in a task of its own and hands its entries over
//! a bounded channel, so `fetch_cursor` reads only as far as it asks and
//! the rows wait in SQLite, not in memory. Its stream waits meanwhile:
//! a request on it fails until the cursor is closed.

use std::collections::HashMap;
use std::sync::Arc;

use axum::extract::ws::{Message, WebSocket};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};

use super::{SqlService, Stream, error, run_steps};
use crate::access::{Accounts, Who};

/// The subprotocols, best first.
pub const PROTOCOLS: [&str; 3] = ["hrana3", "hrana2", "hrana1"];

/// How many entries of a cursor wait for a `fetch_cursor`.
const CURSOR_AHEAD: usize = 256;

/// A cursor whose batch runs: its entries, and its stream once it ends.
struct OpenCursor {
    stream_id: i64,
    entries: mpsc::Receiver<Value>,
    back: oneshot::Receiver<Stream>,
}

/// What one socket has open.
struct Socket {
    sql: Arc<SqlService>,
    bucket: String,
    who: Who,
    /// By stream ID; `None` while a cursor runs on it.
    streams: HashMap<i64, Option<Stream>>,
    cursors: HashMap<i64, OpenCursor>,
    sqls: HashMap<i64, String>,
}

/// Serves one socket until it closes.
pub async fn serve(mut ws: WebSocket, sql: Arc<SqlService>, accounts: Accounts, bucket: String) {
    let mut open: Option<Socket> = None;
    while let Some(Ok(msg)) = ws.recv().await {
        let text = match msg {
            Message::Text(t) => t,
            Message::Close(_) => break,
            Message::Binary(_) => {
                tracing::debug!("a binary Hrana message: only JSON is spoken");
                break;
            }
            _ => continue,
        };
        let Ok(msg) = serde_json::from_str::<Value>(&text) else { break };
        let reply = match msg["type"].as_str() {
            Some("hello") => {
                let token = msg["jwt"].as_str().map(|t| format!("Bearer {t}"));
                match accounts.who(token.as_deref()) {
                    Some(who) if who.may_use(&bucket) => {
                        match &mut open {
                            // a later hello renews the token
                            Some(s) => s.who = who,
                            None => {
                                open = Some(Socket {
                                    sql: sql.clone(),
                                    bucket: bucket.clone(),
                                    who,
                                    streams: HashMap::new(),
                                    cursors: HashMap::new(),
                                    sqls: HashMap::new(),
                                })
                            }
                        }
                        json!({"type": "hello_ok"})
                    }
                    Some(_) => {
                        let e = error("this key may not use the bucket", "UNAUTHORIZED");
                        let _ = ws.send(Message::text(json!({"type": "hello_error", "error": e}).to_string())).await;
                        break;
                    }
                    None => {
                        let e = error("the secret key is needed as the token", "UNAUTHORIZED");
                        let _ = ws.send(Message::text(json!({"type": "hello_error", "error": e}).to_string())).await;
                        break;
                    }
                }
            }
            Some("request") => {
                let Some(s) = &mut open else { break };
                let id = msg["request_id"].clone();
                match s.request(msg["request"].clone()).await {
                    Ok(response) => json!({"type": "response_ok", "request_id": id, "response": response}),
                    Err(e) => json!({"type": "response_error", "request_id": id, "error": e}),
                }
            }
            _ => break,
        };
        if ws.send(Message::text(reply.to_string())).await.is_err() {
            break;
        }
    }
    if let Some(s) = open {
        s.end().await;
    }
}

impl Socket {
    async fn request(&mut self, req: Value) -> Result<Value, Value> {
        let kind = req["type"].as_str().unwrap_or("").to_string();
        match kind.as_str() {
            "open_stream" => {
                let id = stream_id(&req)?;
                if self.streams.contains_key(&id) {
                    return Err(error(format!("stream {id} is open already"), "STREAM_EXISTS"));
                }
                let (sql, bucket, who) = (self.sql.clone(), self.bucket.clone(), self.who.clone());
                let opened = tokio::task::spawn_blocking(move || sql.stream(&bucket, &Value::Null, &who))
                    .await
                    .map_err(|_| error("opening the stream failed", "INTERNAL"))?;
                let (_, stream) = opened.map_err(|(_, message)| error(message, "STREAM_OPEN"))?;
                self.streams.insert(id, Some(stream));
                Ok(json!({"type": "open_stream"}))
            }
            "close_stream" => {
                let id = stream_id(&req)?;
                if let Some(c) = self.cursors.iter().find_map(|(c, o)| (o.stream_id == id).then_some(*c)) {
                    self.close_cursor(c).await;
                }
                if let Some(Some(stream)) = self.streams.remove(&id) {
                    let sql = self.sql.clone();
                    let _ = tokio::task::spawn_blocking(move || {
                        let bucket = stream.bucket.clone();
                        sql.keep(&bucket, stream, None)
                    })
                    .await;
                }
                Ok(json!({"type": "close_stream"}))
            }
            "store_sql" => {
                let id = req["sql_id"].as_i64().ok_or_else(|| error("store_sql needs sql_id", "PROTO"))?;
                self.sqls.insert(id, req["sql"].as_str().unwrap_or("").to_string());
                Ok(json!({"type": "store_sql"}))
            }
            "close_sql" => {
                if let Some(id) = req["sql_id"].as_i64() {
                    self.sqls.remove(&id);
                }
                Ok(json!({"type": "close_sql"}))
            }
            "execute" | "batch" | "sequence" | "describe" | "get_autocommit" => {
                let id = stream_id(&req)?;
                let mut stream = self.take(id)?;
                stream.sqls = self.sqls.clone();
                let sql = self.sql.clone();
                let ran = tokio::task::spawn_blocking(move || {
                    let mut closed = false;
                    let r = sql.request(&mut stream, &req, &mut closed);
                    sql.register(&mut stream);
                    stream.conn.leave();
                    (stream, r)
                })
                .await;
                let Ok((stream, r)) = ran else {
                    self.streams.remove(&id);
                    return Err(error("the request failed", "INTERNAL"));
                };
                self.streams.insert(id, Some(stream));
                r
            }
            "open_cursor" => {
                let id = stream_id(&req)?;
                let cursor = req["cursor_id"].as_i64().ok_or_else(|| error("open_cursor needs cursor_id", "PROTO"))?;
                if self.cursors.contains_key(&cursor) {
                    return Err(error(format!("cursor {cursor} is open already"), "CURSOR_EXISTS"));
                }
                let mut stream = self.take(id)?;
                stream.sqls = self.sqls.clone();
                let steps = req["batch"]["steps"].as_array().cloned().unwrap_or_default();
                let (tx, entries) = mpsc::channel(CURSOR_AHEAD);
                let (give_back, back) = oneshot::channel();
                let sql = self.sql.clone();
                tokio::task::spawn_blocking(move || {
                    run_steps(&mut stream, &steps, &mut |e| tx.blocking_send(e).is_ok());
                    sql.register(&mut stream);
                    stream.conn.leave();
                    let _ = give_back.send(stream);
                });
                self.streams.insert(id, None);
                self.cursors.insert(cursor, OpenCursor { stream_id: id, entries, back });
                Ok(json!({"type": "open_cursor"}))
            }
            "fetch_cursor" => {
                let id = req["cursor_id"].as_i64().ok_or_else(|| error("fetch_cursor needs cursor_id", "PROTO"))?;
                let max = req["max_count"].as_u64().unwrap_or(1).max(1) as usize;
                let c =
                    self.cursors.get_mut(&id).ok_or_else(|| error(format!("no cursor {id}"), "CURSOR_NOT_FOUND"))?;
                let mut entries = Vec::new();
                let mut done = false;
                while entries.len() < max {
                    match c.entries.recv().await {
                        Some(e) => entries.push(e),
                        None => {
                            done = true;
                            break;
                        }
                    }
                }
                Ok(json!({"type": "fetch_cursor", "entries": entries, "done": done}))
            }
            "close_cursor" => {
                let id = req["cursor_id"].as_i64().ok_or_else(|| error("close_cursor needs cursor_id", "PROTO"))?;
                self.close_cursor(id).await;
                Ok(json!({"type": "close_cursor"}))
            }
            "" => Err(error("a request needs a type", "PROTO")),
            other => Err(error(format!("{other} is not supported"), "NOT_SUPPORTED")),
        }
    }

    /// The stream `id` for a request; it is put back after.
    fn take(&mut self, id: i64) -> Result<Stream, Value> {
        match self.streams.get_mut(&id) {
            Some(slot @ Some(_)) => Ok(slot.take().expect("matched Some")),
            Some(None) => Err(error(format!("stream {id} has an open cursor"), "STREAM_BUSY")),
            None => Err(error(format!("no stream {id}"), "STREAM_NOT_FOUND")),
        }
    }

    /// Stops cursor `id`, if it is open, and gives its stream back.
    async fn close_cursor(&mut self, id: i64) {
        let Some(OpenCursor { stream_id, entries, back }) = self.cursors.remove(&id) else { return };
        // the batch stops at its next entry
        drop(entries);
        if let Ok(stream) = back.await {
            self.streams.insert(stream_id, Some(stream));
        }
    }

    /// Ends what the socket has open: cursors stop, open transactions roll
    /// back, connections go back to the pool.
    async fn end(mut self) {
        let cursors: Vec<i64> = self.cursors.keys().copied().collect();
        for c in cursors {
            self.close_cursor(c).await;
        }
        let sql = self.sql.clone();
        let streams: Vec<Stream> = self.streams.into_values().flatten().collect();
        let _ = tokio::task::spawn_blocking(move || {
            for stream in streams {
                let bucket = stream.bucket.clone();
                sql.keep(&bucket, stream, None);
            }
        })
        .await;
    }
}

fn stream_id(req: &Value) -> Result<i64, Value> {
    req["stream_id"].as_i64().ok_or_else(|| error("the request needs stream_id", "PROTO"))
}
