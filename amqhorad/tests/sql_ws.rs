//! SQL over Hrana's WebSocket protocol at `/sql/<bucket>`: the same streams,
//! guard and writer queue as over HTTP.

mod common;

use common::*;
use futures::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

type Socket = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// A WebSocket to the bucket, offering Hrana 3 and 2; the protocol the
/// server chose.
async fn connect(s: &Server, bucket: &str) -> (Socket, String) {
    let mut req = format!("ws://{}/sql/{bucket}", s.addr).into_client_request().unwrap();
    req.headers_mut().insert("Sec-WebSocket-Protocol", "hrana3, hrana2".parse().unwrap());
    let (ws, resp) = tokio_tungstenite::connect_async(req).await.unwrap();
    let protocol = resp.headers()["sec-websocket-protocol"].to_str().unwrap().to_string();
    (ws, protocol)
}

async fn send(ws: &mut Socket, msg: Value) {
    ws.send(Message::text(msg.to_string())).await.unwrap();
}

/// The next message, or `None` once the server closed the socket.
async fn recv(ws: &mut Socket) -> Option<Value> {
    loop {
        match ws.next().await? {
            Ok(Message::Text(t)) => return Some(serde_json::from_str(&t).unwrap()),
            Ok(Message::Close(_)) | Err(_) => return None,
            Ok(_) => continue,
        }
    }
}

/// Sends request `id` and returns its response, panicking on an error.
async fn ok(ws: &mut Socket, id: i64, request: Value) -> Value {
    let r = call(ws, id, request).await;
    assert_eq!(r["type"], "response_ok", "{r}");
    r["response"].clone()
}

async fn call(ws: &mut Socket, id: i64, request: Value) -> Value {
    send(ws, json!({"type": "request", "request_id": id, "request": request})).await;
    let r = recv(ws).await.unwrap();
    assert_eq!(r["request_id"], id, "{r}");
    r
}

async fn hello(ws: &mut Socket) {
    send(ws, json!({"type": "hello", "jwt": SECRET_KEY})).await;
    assert_eq!(recv(ws).await.unwrap(), json!({"type": "hello_ok"}));
}

#[tokio::test]
async fn streams_statements_and_cursors() {
    let s = Server::start().await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let (mut ws, protocol) = connect(&s, "box").await;
    assert_eq!(protocol, "hrana3");
    hello(&mut ws).await;

    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    let r = ok(&mut ws, 2, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": "CREATE TABLE x_t (v INTEGER)"}}))
        .await;
    assert_eq!(r["type"], "execute");
    // stored SQL belongs to the connection, not to a stream
    ok(&mut ws, 3, json!({"type": "store_sql", "sql_id": 9, "sql": "INSERT INTO x_t VALUES (?)"})).await;
    let steps: Vec<Value> = (1..=5)
        .map(|i| json!({"stmt": {"sql_id": 9, "args": [{"type": "integer", "value": i.to_string()}]}}))
        .collect();
    let r = ok(&mut ws, 4, json!({"type": "batch", "stream_id": 1, "batch": {"steps": steps}})).await;
    assert_eq!(r["result"]["step_results"].as_array().unwrap().len(), 5, "{r}");
    let r = ok(&mut ws, 5, json!({"type": "describe", "stream_id": 1, "sql": "SELECT v FROM x_t"})).await;
    assert_eq!(r["result"]["cols"][0]["decltype"], "INTEGER");

    // a cursor hands out its entries as they are fetched
    ok(
        &mut ws,
        6,
        json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1,
               "batch": {"steps": [{"stmt": {"sql": "SELECT v FROM x_t ORDER BY v"}}]}}),
    )
    .await;
    let r = ok(&mut ws, 7, json!({"type": "fetch_cursor", "cursor_id": 1, "max_count": 3})).await;
    let kinds: Vec<&str> = r["entries"].as_array().unwrap().iter().map(|e| e["type"].as_str().unwrap()).collect();
    assert_eq!(kinds, ["step_begin", "row", "row"]);
    assert_eq!(r["done"], false);
    let r = ok(&mut ws, 8, json!({"type": "fetch_cursor", "cursor_id": 1, "max_count": 100})).await;
    assert_eq!(r["entries"].as_array().unwrap().len(), 4, "three rows and the step's end: {r}");
    assert_eq!(r["done"], true);
    // the stream waits while its cursor is open
    let r = call(&mut ws, 9, json!({"type": "get_autocommit", "stream_id": 1})).await;
    assert_eq!(r["type"], "response_error", "{r}");
    ok(&mut ws, 10, json!({"type": "close_cursor", "cursor_id": 1})).await;
    let r = ok(&mut ws, 11, json!({"type": "get_autocommit", "stream_id": 1})).await;
    assert_eq!(r["is_autocommit"], true);

    // a transaction left open in a stream rolls back when the stream closes
    ok(&mut ws, 12, json!({"type": "sequence", "stream_id": 1, "sql": "BEGIN; DELETE FROM x_t;"})).await;
    let r = ok(&mut ws, 13, json!({"type": "get_autocommit", "stream_id": 1})).await;
    assert_eq!(r["is_autocommit"], false);
    ok(&mut ws, 14, json!({"type": "close_stream", "stream_id": 1})).await;
    ok(&mut ws, 15, json!({"type": "open_stream", "stream_id": 2})).await;
    let r =
        ok(&mut ws, 16, json!({"type": "execute", "stream_id": 2, "stmt": {"sql": "SELECT count(*) FROM x_t"}})).await;
    assert_eq!(r["result"]["rows"][0][0]["value"], "5");

    // the guard holds here too
    let r = call(&mut ws, 17, json!({"type": "execute", "stream_id": 2, "stmt": {"sql": "DELETE FROM nodes"}})).await;
    assert_eq!(r["type"], "response_error");
    assert_eq!(r["error"]["code"], "SQLITE_AUTH", "{r}");
    // a stream that is not open
    let r = call(&mut ws, 18, json!({"type": "execute", "stream_id": 7, "stmt": {"sql": "SELECT 1"}})).await;
    assert_eq!(r["type"], "response_error");
}

#[tokio::test]
async fn hello_first_and_with_the_key() {
    let s = Server::start().await;
    s.client().create_bucket().bucket("box").send().await.unwrap();

    let (mut ws, _) = connect(&s, "box").await;
    send(&mut ws, json!({"type": "hello", "jwt": "wrong"})).await;
    assert_eq!(recv(&mut ws).await.unwrap()["type"], "hello_error");
    assert!(recv(&mut ws).await.is_none(), "the server closes after a failed hello");

    let (mut ws, _) = connect(&s, "box").await;
    send(&mut ws, json!({"type": "request", "request_id": 1, "request": {"type": "open_stream", "stream_id": 1}}))
        .await;
    assert!(recv(&mut ws).await.is_none(), "a request before the hello closes the socket");

    let (mut ws, _) = connect(&s, "nobucket").await;
    hello(&mut ws).await;
    let r = call(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    assert_eq!(r["type"], "response_error", "{r}");
}

fn ms(n: u64) -> std::time::Duration {
    std::time::Duration::from_millis(n)
}

/// A server with SQL limits changed, and a bucket `box` with a table `x_t`.
async fn limited(change: impl FnOnce(&mut amqhorad::SqlLimits)) -> Server {
    let s = Server::start_with(|c| change(&mut c.sql_limits)).await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    ok(&mut ws, 2, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": "CREATE TABLE x_t (v INTEGER)"}})).await;
    s
}

/// Writes a row in a stream of a new socket, to show that the bucket's
/// writer is free.
async fn write_elsewhere(s: &Server, v: i64) {
    let (mut ws, _) = connect(s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    let sql = format!("INSERT INTO x_t VALUES ({v})");
    ok(&mut ws, 2, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": sql}})).await;
}

// A transaction left open without a request is rolled back after the idle
// time, so that it does not hold the bucket's writer; the stream then
// refuses every request with the reason until it is closed.
#[tokio::test]
async fn idle_transactions_roll_back() {
    let s = limited(|l| l.idle = ms(300)).await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    ok(&mut ws, 2, json!({"type": "sequence", "stream_id": 1, "sql": "BEGIN IMMEDIATE; INSERT INTO x_t VALUES (1);"}))
        .await;
    tokio::time::sleep(ms(700)).await;
    write_elsewhere(&s, 2).await;
    let r = call(&mut ws, 3, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": "COMMIT"}})).await;
    assert_eq!(r["type"], "response_error", "{r}");
    assert_eq!(r["error"]["code"], "TRANSACTION_TIMEOUT", "{r}");
    ok(&mut ws, 4, json!({"type": "close_stream", "stream_id": 1})).await;
    ok(&mut ws, 5, json!({"type": "open_stream", "stream_id": 1})).await;
    let r =
        ok(&mut ws, 6, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": "SELECT group_concat(v) FROM x_t"}}))
            .await;
    assert_eq!(r["result"]["rows"][0][0]["value"], "2", "the first insert was rolled back");
    // a stream without a transaction stays
    tokio::time::sleep(ms(700)).await;
    ok(&mut ws, 7, json!({"type": "get_autocommit", "stream_id": 1})).await;
}

// A transaction that holds the writer ends after the longest time, even
// while its client keeps sending requests; a statement still running then
// is interrupted.
#[tokio::test]
async fn write_transactions_end_after_their_time() {
    let s = limited(|l| l.tx_max = ms(400)).await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    ok(&mut ws, 2, json!({"type": "sequence", "stream_id": 1, "sql": "BEGIN IMMEDIATE; INSERT INTO x_t VALUES (1);"}))
        .await;
    let started = std::time::Instant::now();
    let mut id = 3;
    let r = loop {
        let r = call(&mut ws, id, json!({"type": "get_autocommit", "stream_id": 1})).await;
        if r["type"] == "response_error" {
            break r;
        }
        assert!(started.elapsed() < ms(2000), "the transaction should have ended");
        id += 1;
        tokio::time::sleep(ms(50)).await;
    };
    assert_eq!(r["error"]["code"], "TRANSACTION_TIMEOUT", "{r}");
    write_elsewhere(&s, 2).await;

    // a statement that runs longer than the time is interrupted
    ok(&mut ws, 100, json!({"type": "close_stream", "stream_id": 1})).await;
    ok(&mut ws, 101, json!({"type": "open_stream", "stream_id": 1})).await;
    let started = std::time::Instant::now();
    let long = "INSERT INTO x_t WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i FROM n";
    let r = call(&mut ws, 102, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": long}})).await;
    assert_eq!(r["error"]["code"], "TRANSACTION_TIMEOUT", "{r}");
    assert!(started.elapsed() < ms(2000));
    write_elsewhere(&s, 3).await;
}

// A socket that sends nothing for the idle time is closed.
#[tokio::test]
async fn idle_sockets_close() {
    let s = Server::start_with(|c| c.sql_limits.socket_idle = ms(300)).await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    let started = std::time::Instant::now();
    assert!(tokio::time::timeout(ms(2000), recv(&mut ws)).await.unwrap().is_none());
    assert!(started.elapsed() >= ms(250));
}

// A socket has at most so many streams and open cursors.
#[tokio::test]
async fn streams_and_cursors_per_socket() {
    let s = limited(|l| {
        l.socket_streams = 2;
        l.socket_cursors = 1;
    })
    .await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    ok(&mut ws, 2, json!({"type": "open_stream", "stream_id": 2})).await;
    let r = call(&mut ws, 3, json!({"type": "open_stream", "stream_id": 3})).await;
    assert_eq!(r["error"]["code"], "STREAM_LIMIT", "{r}");
    assert!(r["error"]["message"].as_str().unwrap().contains('2'), "{r}");
    let select = json!({"steps": [{"stmt": {"sql": "SELECT 1"}}]});
    ok(&mut ws, 4, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": select})).await;
    let r = call(&mut ws, 5, json!({"type": "open_cursor", "stream_id": 2, "cursor_id": 2, "batch": select})).await;
    assert_eq!(r["error"]["code"], "CURSOR_LIMIT", "{r}");
    ok(&mut ws, 6, json!({"type": "close_cursor", "cursor_id": 1})).await;
    ok(&mut ws, 7, json!({"type": "open_cursor", "stream_id": 2, "cursor_id": 2, "batch": select})).await;
    ok(&mut ws, 8, json!({"type": "close_stream", "stream_id": 1})).await;
    ok(&mut ws, 9, json!({"type": "open_stream", "stream_id": 3})).await;
}

/// A WebSocket that sends the key in the upgrade request already.
async fn connect_with_key(s: &Server) -> Result<Socket, u16> {
    let mut req = format!("ws://{}/sql/box", s.addr).into_client_request().unwrap();
    req.headers_mut().insert("Sec-WebSocket-Protocol", "hrana3".parse().unwrap());
    req.headers_mut().insert("Authorization", format!("Bearer {SECRET_KEY}").parse().unwrap());
    match tokio_tungstenite::connect_async(req).await {
        Ok((ws, _)) => Ok(ws),
        Err(tokio_tungstenite::tungstenite::Error::Http(r)) => Err(r.status().as_u16()),
        Err(e) => panic!("{e}"),
    }
}

// An account has at most so many sockets: one over the limit is refused at
// the upgrade if it names its key there, else at its hello.
#[tokio::test]
async fn sockets_per_account() {
    let s = Server::start_with(|c| c.sql_limits.account_sockets = 1).await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let (mut first, _) = connect(&s, "box").await;
    hello(&mut first).await;
    assert_eq!(connect_with_key(&s).await.err(), Some(429));
    let (mut second, _) = connect(&s, "box").await;
    send(&mut second, json!({"type": "hello", "jwt": SECRET_KEY})).await;
    let r = recv(&mut second).await.unwrap();
    assert_eq!(r["type"], "hello_error", "{r}");
    assert_eq!(r["error"]["code"], "TOO_MANY_SOCKETS", "{r}");
    first.close(None).await.unwrap();
    drop(first);
    let started = std::time::Instant::now();
    let mut third = loop {
        if let Ok(ws) = connect_with_key(&s).await {
            break ws;
        }
        assert!(started.elapsed() < ms(2000), "the first socket's place should be free");
        tokio::time::sleep(ms(20)).await;
    };
    hello(&mut third).await;
}

// An account has at most so many open cursors, over WebSocket and HTTP
// together.
#[tokio::test]
async fn cursors_per_account() {
    let s = limited(|l| l.account_cursors = 1).await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    let select = json!({"steps": [{"stmt": {"sql": "SELECT 1"}}]});
    ok(&mut ws, 2, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": select})).await;
    let http = reqwest::Client::new();
    let cursor = |http: &reqwest::Client| {
        http.post(format!("{}/sql/box/v3/cursor", s.url()))
            .bearer_auth(SECRET_KEY)
            .json(&json!({"baton": null, "batch": select}))
            .send()
    };
    let r = cursor(&http).await.unwrap();
    assert_eq!(r.status(), 429);
    let (mut other, _) = connect(&s, "box").await;
    hello(&mut other).await;
    ok(&mut other, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    let r = call(&mut other, 2, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": select})).await;
    assert_eq!(r["error"]["code"], "CURSOR_LIMIT", "{r}");
    ok(&mut ws, 3, json!({"type": "close_cursor", "cursor_id": 1})).await;
    let r = cursor(&http).await.unwrap();
    assert_eq!(r.status(), 200);
    r.text().await.unwrap();
}

// A cursor whose client reads nothing for a while ends with an error, and
// frees its thread and its place in the bucket's SQL tasks.
#[tokio::test]
async fn unread_cursors_end() {
    let s = limited(|l| {
        l.cursor_wait = ms(200);
        l.bucket_tasks = 1;
    })
    .await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    let many = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1000000) SELECT i FROM n";
    let batch = json!({"steps": [{"stmt": {"sql": many}}]});
    ok(&mut ws, 2, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": batch})).await;
    // the cursor holds the bucket's only task until it gives up
    let started = std::time::Instant::now();
    write_elsewhere(&s, 1).await;
    assert!(started.elapsed() >= ms(150), "{:?}", started.elapsed());
    assert!(started.elapsed() < ms(2000));
    let r = ok(&mut ws, 3, json!({"type": "fetch_cursor", "cursor_id": 1, "max_count": 2_000_000})).await;
    assert_eq!(r["done"], true);
    let entries = r["entries"].as_array().unwrap();
    assert!(entries.len() < 1_000_000);
    let last = entries.last().unwrap();
    assert_eq!(last["type"], "error", "{last}");
    assert_eq!(last["error"]["code"], "CURSOR_TIMEOUT", "{last}");
    ok(&mut ws, 4, json!({"type": "close_cursor", "cursor_id": 1})).await;
    ok(&mut ws, 5, json!({"type": "get_autocommit", "stream_id": 1})).await;
}

// A later hello renews the token of the socket's account; one with another
// account's key is refused and closes the socket, so that streams opened as
// one account never run as another.
#[tokio::test]
async fn a_later_hello_keeps_the_account() {
    let s = Server::start_with(|c| {
        c.accounts = vec![amqhorad::Account {
            access_key: "viewer".into(),
            secret_key: "viewer-secret".into(),
            buckets: vec!["*".into()],
            read_only: true,
            author: None,
            may_purge: false,
        }];
    })
    .await;
    s.client().create_bucket().bucket("box").send().await.unwrap();

    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    hello(&mut ws).await;
    let r = ok(&mut ws, 2, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": "CREATE TABLE x_a (v)"}})).await;
    assert_eq!(r["type"], "execute");

    // the read-only account's key on the same socket
    send(&mut ws, json!({"type": "hello", "jwt": "viewer-secret"})).await;
    assert_eq!(recv(&mut ws).await.unwrap()["type"], "hello_error");
    assert!(recv(&mut ws).await.is_none(), "the server closes after a refused hello");

    // and the other way round: streams of a read-only account stay read-only
    let (mut ws, _) = connect(&s, "box").await;
    send(&mut ws, json!({"type": "hello", "jwt": "viewer-secret"})).await;
    assert_eq!(recv(&mut ws).await.unwrap(), json!({"type": "hello_ok"}));
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    send(&mut ws, json!({"type": "hello", "jwt": SECRET_KEY})).await;
    assert_eq!(recv(&mut ws).await.unwrap()["type"], "hello_error");
    assert!(recv(&mut ws).await.is_none());
}

// Only JSON is spoken: a binary message or a message of no known type
// closes the socket; a ping is answered and changes nothing.
#[tokio::test]
async fn messages_the_socket_does_not_speak() {
    let s = Server::start().await;
    s.client().create_bucket().bucket("box").send().await.unwrap();

    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ws.send(Message::Ping(b"are you there".to_vec().into())).await.unwrap();
    match ws.next().await.unwrap().unwrap() {
        Message::Pong(p) => assert_eq!(&p[..], b"are you there"),
        other => panic!("{other:?}"),
    }
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    ws.send(Message::Binary(b"{}".to_vec().into())).await.unwrap();
    assert!(recv(&mut ws).await.is_none(), "a binary message closes the socket");

    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    send(&mut ws, json!({"type": "goodbye"})).await;
    assert!(recv(&mut ws).await.is_none(), "a message of no known type closes the socket");
}

// A hello with the key of an account that may not use the bucket is
// refused, and the socket closes.
#[tokio::test]
async fn a_hello_for_another_bucket_is_refused() {
    let s = Server::start_with(|c| {
        c.accounts = vec![amqhorad::Account {
            access_key: "other".into(),
            secret_key: "other-secret".into(),
            buckets: vec!["other".into()],
            read_only: false,
            author: None,
            may_purge: false,
        }];
    })
    .await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let (mut ws, _) = connect(&s, "box").await;
    send(&mut ws, json!({"type": "hello", "jwt": "other-secret"})).await;
    let r = recv(&mut ws).await.unwrap();
    assert_eq!(r["type"], "hello_error", "{r}");
    assert_eq!(r["error"]["code"], "UNAUTHORIZED", "{r}");
    assert!(recv(&mut ws).await.is_none());
}

/// The error code of request `id`, which must fail.
async fn fails(ws: &mut Socket, id: i64, request: Value) -> String {
    let r = call(ws, id, request).await;
    assert_eq!(r["type"], "response_error", "{r}");
    r["error"]["code"].as_str().unwrap().to_string()
}

// Requests the socket refuses, each with its code; the socket stays open
// and the stream usable after each.
#[tokio::test]
async fn refused_requests() {
    let s = limited(|_| {}).await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    assert_eq!(fails(&mut ws, 2, json!({"stream_id": 1})).await, "PROTO");
    assert_eq!(fails(&mut ws, 3, json!({"type": "prepare", "stream_id": 1})).await, "NOT_SUPPORTED");
    assert_eq!(fails(&mut ws, 4, json!({"type": "open_stream", "stream_id": 1})).await, "STREAM_EXISTS");
    assert_eq!(fails(&mut ws, 5, json!({"type": "open_stream"})).await, "PROTO");
    assert_eq!(fails(&mut ws, 6, json!({"type": "store_sql", "sql": "SELECT 1"})).await, "PROTO");
    let select = json!({"steps": [{"stmt": {"sql": "SELECT 1"}}]});
    assert_eq!(fails(&mut ws, 7, json!({"type": "open_cursor", "stream_id": 1, "batch": select})).await, "PROTO");
    ok(&mut ws, 8, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": select})).await;
    ok(&mut ws, 9, json!({"type": "open_stream", "stream_id": 2})).await;
    let again = json!({"type": "open_cursor", "stream_id": 2, "cursor_id": 1, "batch": select});
    assert_eq!(fails(&mut ws, 10, again).await, "CURSOR_EXISTS");
    assert_eq!(fails(&mut ws, 11, json!({"type": "fetch_cursor", "cursor_id": 2})).await, "CURSOR_NOT_FOUND");
    ok(&mut ws, 12, json!({"type": "close_cursor", "cursor_id": 1})).await;
    let r = ok(&mut ws, 13, json!({"type": "execute", "stream_id": 2, "stmt": {"sql": "SELECT 2"}})).await;
    assert_eq!(r["result"]["rows"][0][0]["value"], "2");
}

// Stored SQL is gone once closed; closing what is not stored is no error.
#[tokio::test]
async fn stored_sql_closes() {
    let s = limited(|_| {}).await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    ok(&mut ws, 2, json!({"type": "store_sql", "sql_id": 5, "sql": "SELECT 5"})).await;
    let by_id = json!({"type": "execute", "stream_id": 1, "stmt": {"sql_id": 5}});
    let r = ok(&mut ws, 3, by_id.clone()).await;
    assert_eq!(r["result"]["rows"][0][0]["value"], "5");
    ok(&mut ws, 4, json!({"type": "close_sql", "sql_id": 5})).await;
    ok(&mut ws, 5, json!({"type": "close_sql", "sql_id": 6})).await;
    let r = call(&mut ws, 6, by_id).await;
    assert_eq!(r["type"], "response_error", "{r}");
}

// Closing a stream closes its cursor; closing the socket closes its
// cursors and gives back their places among the account's cursors.
#[tokio::test]
async fn cursors_close_with_their_stream_and_socket() {
    let s = limited(|l| l.account_cursors = 1).await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    let many = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) SELECT i FROM n";
    let batch = json!({"steps": [{"stmt": {"sql": many}}]});
    ok(&mut ws, 2, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": batch})).await;
    ok(&mut ws, 3, json!({"type": "close_stream", "stream_id": 1})).await;
    assert_eq!(fails(&mut ws, 4, json!({"type": "fetch_cursor", "cursor_id": 1})).await, "CURSOR_NOT_FOUND");
    assert_eq!(fails(&mut ws, 5, json!({"type": "get_autocommit", "stream_id": 1})).await, "STREAM_NOT_FOUND");
    // the place is free again: a cursor on another socket, left open as
    // that socket closes
    let (mut other, _) = connect(&s, "box").await;
    hello(&mut other).await;
    ok(&mut other, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    ok(&mut other, 2, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": batch})).await;
    other.close(None).await.unwrap();
    drop(other);
    ok(&mut ws, 6, json!({"type": "open_stream", "stream_id": 1})).await;
    let started = std::time::Instant::now();
    let mut id = 7;
    loop {
        let open = json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": batch});
        let r = call(&mut ws, id, open).await;
        if r["type"] == "response_ok" {
            break;
        }
        assert_eq!(r["error"]["code"], "CURSOR_LIMIT", "{r}");
        assert!(started.elapsed() < ms(2000), "the closed socket's cursor should be closed");
        id += 1;
        tokio::time::sleep(ms(20)).await;
    }
}

// A transaction that a cursor's batch leaves open rolls back after the idle
// time, also while the cursor is still open: it does not hold the bucket's
// writer. The stream then refuses requests with the reason.
#[tokio::test]
async fn a_transaction_left_by_a_cursor_rolls_back() {
    let s = limited(|l| l.idle = ms(300)).await;
    let (mut ws, _) = connect(&s, "box").await;
    hello(&mut ws).await;
    ok(&mut ws, 1, json!({"type": "open_stream", "stream_id": 1})).await;
    let steps = json!({"steps": [
        {"stmt": {"sql": "BEGIN IMMEDIATE"}},
        {"stmt": {"sql": "INSERT INTO x_t VALUES (1)"}},
    ]});
    ok(&mut ws, 2, json!({"type": "open_cursor", "stream_id": 1, "cursor_id": 1, "batch": steps})).await;
    let r = ok(&mut ws, 3, json!({"type": "fetch_cursor", "cursor_id": 1, "max_count": 100})).await;
    assert_eq!(r["done"], true, "{r}");
    tokio::time::sleep(ms(800)).await;
    write_elsewhere(&s, 2).await;
    ok(&mut ws, 4, json!({"type": "close_cursor", "cursor_id": 1})).await;
    let r = call(&mut ws, 5, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": "COMMIT"}})).await;
    assert_eq!(r["error"]["code"], "TRANSACTION_TIMEOUT", "{r}");
    ok(&mut ws, 6, json!({"type": "close_stream", "stream_id": 1})).await;
    ok(&mut ws, 7, json!({"type": "open_stream", "stream_id": 1})).await;
    let sql = "SELECT group_concat(v) FROM x_t";
    let r = ok(&mut ws, 8, json!({"type": "execute", "stream_id": 1, "stmt": {"sql": sql}})).await;
    assert_eq!(r["result"]["rows"][0][0]["value"], "2", "the cursor's insert was rolled back");
}
