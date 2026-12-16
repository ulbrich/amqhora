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
