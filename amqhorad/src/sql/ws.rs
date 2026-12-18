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
//! a request on it fails until the cursor is closed. A cursor whose client
//! fetches nothing for a while ends with an error ([`super::Outbox`]).
//!
//! The limits ([`super::SqlLimits`]): a socket that sends nothing for a
//! while is closed; a transaction idle too long, or holding the writer too
//! long, is rolled back, and its stream then refuses requests until it is
//! closed; a socket has only so many streams and cursors, an account only
//! so many sockets and cursors.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Instant;

use axum::extract::ws::{CloseFrame, Message, WebSocket};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};

use super::{Outbox, SqlService, Stream, Ticket, account, error, failed_entry, run_steps};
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
    /// Its stream, once the batch has ended, until the cursor is closed.
    returned: Option<Stream>,
    /// The error that ended it early, sent after its entries.
    failed: Arc<Mutex<Option<Value>>>,
    /// Its place among the account's open cursors.
    _ticket: Ticket,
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

/// Serves one socket until it closes. `ticket` is its place among its
/// account's sockets if the upgrade named the account; else the hello
/// takes one.
pub async fn serve(
    mut ws: WebSocket,
    sql: Arc<SqlService>,
    accounts: Accounts,
    bucket: String,
    ticket: Option<Ticket>,
) {
    let mut ticket = ticket;
    let mut open: Option<Socket> = None;
    let mut tick = tokio::time::interval(sql.sweep_every());
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut heard = Instant::now();
    loop {
        let msg = tokio::select! {
            msg = ws.recv() => msg,
            _ = tick.tick() => {
                let idle = sql.limits().socket_idle;
                if heard.elapsed() >= idle {
                    let reason = format!("nothing came for {idle:?}");
                    let _ = ws.send(Message::Close(Some(CloseFrame { code: 1000, reason: reason.into() }))).await;
                    break;
                }
                if let Some(s) = &mut open {
                    s.tick().await;
                }
                continue;
            }
        };
        let Some(Ok(msg)) = msg else { break };
        heard = Instant::now();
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
                let refused = match accounts.who(token.as_deref()) {
                    // a later hello renews the token of the same account
                    // (Hrana 2 and 3); its streams were opened, and are
                    // checked, as that account's
                    Some(who) if open.as_ref().is_some_and(|s| account(&s.who) != account(&who)) => {
                        Some(error("a later hello must give the key of the same account", "UNAUTHORIZED"))
                    }
                    Some(who) if who.may_use(&bucket) => {
                        // the socket counts for the account of its hello
                        if ticket.as_ref().is_none_or(|t| t.key() != account(&who)) {
                            ticket = sql.socket_ticket(&who);
                        }
                        if ticket.is_none() {
                            let most = sql.limits().account_sockets;
                            let m = format!("this key has {most} WebSockets open, the most it may have");
                            Some(error(m, "TOO_MANY_SOCKETS"))
                        } else {
                            match &mut open {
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
                            None
                        }
                    }
                    Some(_) => Some(error("this key may not use the bucket", "UNAUTHORIZED")),
                    None => Some(error("the secret key is needed as the token", "UNAUTHORIZED")),
                };
                if let Some(e) = refused {
                    let _ = ws.send(Message::text(json!({"type": "hello_error", "error": e}).to_string())).await;
                    break;
                }
                json!({"type": "hello_ok"})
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

/// Fails with a Hrana error when the bucket cannot be used.
fn internal(e: (u16, String)) -> Value {
    error(e.1, "STREAM_OPEN")
}

/// Runs `f` on a blocking thread, once `bucket` has a task free.
async fn blocking<T: Send + 'static>(
    sql: &SqlService,
    bucket: &str,
    f: impl FnOnce() -> T + Send + 'static,
) -> Result<T, Value> {
    let permit = sql.permit(bucket).await.map_err(internal)?;
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        f()
    })
    .await
    .map_err(|_| error("the request failed", "INTERNAL"))
}

impl Socket {
    async fn request(&mut self, req: Value) -> Result<Value, Value> {
        let kind = req["type"].as_str().unwrap_or("").to_string();
        let limits = self.sql.limits().clone();
        match kind.as_str() {
            "open_stream" => {
                let id = stream_id(&req)?;
                if self.streams.contains_key(&id) {
                    return Err(error(format!("stream {id} is open already"), "STREAM_EXISTS"));
                }
                if self.streams.len() >= limits.socket_streams {
                    let m = format!("a WebSocket has at most {} streams: close one first", limits.socket_streams);
                    return Err(error(m, "STREAM_LIMIT"));
                }
                let (sql, bucket, who) = (self.sql.clone(), self.bucket.clone(), self.who.clone());
                let opened = blocking(&self.sql, &self.bucket, move || sql.open_stream(&bucket, &who)).await?;
                let stream = opened.map_err(|(_, message)| error(message, "STREAM_OPEN"))?;
                self.streams.insert(id, Some(stream));
                Ok(json!({"type": "open_stream"}))
            }
            "close_stream" => {
                let id = stream_id(&req)?;
                let cursor = self.cursors.iter().find_map(|(c, o)| (o.stream_id == id).then_some(*c));
                if let Some(c) = cursor {
                    self.close_cursor(c).await;
                }
                if let Some(Some(stream)) = self.streams.remove(&id) {
                    let sql = self.sql.clone();
                    let _ = blocking(&self.sql, &self.bucket, move || {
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
                let ran = blocking(&self.sql, &self.bucket, move || {
                    let mut closed = false;
                    sql.begin(&mut stream);
                    let r = sql.request(&mut stream, &req, &mut closed);
                    sql.done(&mut stream);
                    stream.touch();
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
                if self.cursors.len() >= limits.socket_cursors {
                    let m = format!("a WebSocket has at most {} open cursors: close one first", limits.socket_cursors);
                    return Err(error(m, "CURSOR_LIMIT"));
                }
                self.take(id).map(|s| self.streams.insert(id, Some(s)))?;
                let Some(ticket) = self.sql.cursor_ticket(&self.who) else {
                    let m = format!("this key has {} open cursors, the most it may have", limits.account_cursors);
                    return Err(error(m, "CURSOR_LIMIT"));
                };
                let permit = self.sql.permit(&self.bucket).await.map_err(internal)?;
                let mut stream = self.take(id)?;
                stream.sqls = self.sqls.clone();
                let steps = req["batch"]["steps"].as_array().cloned().unwrap_or_default();
                let (tx, entries) = mpsc::channel(CURSOR_AHEAD);
                let (give_back, back) = oneshot::channel();
                let failed = Arc::new(Mutex::new(None));
                let sql = self.sql.clone();
                let ended = failed.clone();
                tokio::task::spawn_blocking(move || {
                    let _permit = permit;
                    let out = Outbox::new(tx, |v| v, sql.limits().cursor_wait);
                    sql.begin(&mut stream);
                    run_steps(&mut stream, &steps, &out);
                    sql.done(&mut stream);
                    stream.touch();
                    let why = out.failed().lock().unwrap_or_else(PoisonError::into_inner).take();
                    *ended.lock().unwrap_or_else(PoisonError::into_inner) = why;
                    // the entries end only now, after the error is in place
                    drop(out);
                    let _ = give_back.send(stream);
                });
                self.streams.insert(id, None);
                self.cursors.insert(
                    cursor,
                    OpenCursor { stream_id: id, entries, back, returned: None, failed, _ticket: ticket },
                );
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
                            if let Some(e) = c.failed.lock().unwrap_or_else(PoisonError::into_inner).take() {
                                entries.push(failed_entry(e));
                            }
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
        let Some(OpenCursor { stream_id, entries, back, returned, .. }) = self.cursors.remove(&id) else { return };
        // the batch stops at its next entry
        drop(entries);
        let stream = match returned {
            Some(s) => Some(s),
            None => back.await.ok(),
        };
        if let Some(stream) = stream {
            self.streams.insert(stream_id, Some(stream));
        }
    }

    /// Rolls back the transactions that waited for a request too long, or
    /// held the writer too long, also of streams whose cursor has ended.
    async fn tick(&mut self) {
        for c in self.cursors.values_mut() {
            if c.returned.is_none()
                && let Ok(s) = c.back.try_recv()
            {
                c.returned = Some(s);
            }
        }
        let due: Vec<i64> = self
            .streams
            .iter()
            .filter_map(|(id, s)| s.as_ref().is_some_and(|s| self.sql.is_due(s)).then_some(*id))
            .collect();
        for id in due {
            let Ok(mut stream) = self.take(id) else { continue };
            let sql = self.sql.clone();
            let ran = blocking(&self.sql, &self.bucket, move || {
                sql.expire_if_due(&mut stream);
                stream
            })
            .await;
            match ran {
                Ok(stream) => {
                    self.streams.insert(id, Some(stream));
                }
                Err(_) => {
                    self.streams.remove(&id);
                }
            }
        }
        let due: Vec<i64> = self
            .cursors
            .iter()
            .filter_map(|(id, c)| c.returned.as_ref().is_some_and(|s| self.sql.is_due(s)).then_some(*id))
            .collect();
        for id in due {
            let Some(mut stream) = self.cursors.get_mut(&id).and_then(|c| c.returned.take()) else { continue };
            let sql = self.sql.clone();
            let ran = blocking(&self.sql, &self.bucket, move || {
                sql.expire_if_due(&mut stream);
                stream
            })
            .await;
            if let (Ok(stream), Some(c)) = (ran, self.cursors.get_mut(&id)) {
                c.returned = Some(stream);
            }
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
        let streams: Vec<Stream> = std::mem::take(&mut self.streams).into_values().flatten().collect();
        if streams.is_empty() {
            return;
        }
        let _ = blocking(&self.sql, &self.bucket, move || {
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
