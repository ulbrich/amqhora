//! Requests another website can make a visitor's browser send: forms, simple
//! `fetch` calls and WebSockets, which carry the Basic login the browser
//! saved for the server. None of them may change anything.

mod common;

use common::*;
use futures::{SinkExt, StreamExt};
use reqwest::StatusCode;
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

async fn setup() -> Server {
    let s = Server::start().await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    s
}

fn http() -> reqwest::Client {
    reqwest::Client::new()
}

/// The pipeline that makes the table `x_owned`.
fn create_table() -> String {
    json!({"requests": [{"type": "execute", "stmt": {"sql": "CREATE TABLE x_owned (v)"}}, {"type": "close"}]})
        .to_string()
}

/// Whether the table `x_owned` exists, asked with the bearer token.
async fn owned(s: &Server) -> bool {
    let body = json!({"requests": [
        {"type": "execute", "stmt": {"sql": "SELECT count(*) FROM sqlite_master WHERE name = 'x_owned'"}},
        {"type": "close"}
    ]});
    let r = http()
        .post(format!("{}/sql/box/v2/pipeline", s.url()))
        .bearer_auth(SECRET_KEY)
        .json(&body)
        .send()
        .await
        .unwrap();
    let body: Value = r.json().await.unwrap();
    body["results"][0]["response"]["result"]["rows"][0][0]["value"] != "0"
}

/// What a browser sends without asking the server first: the content types
/// of forms, and none at all (a `fetch` of bytes).
const SIMPLE: [Option<&str>; 4] =
    [Some("text/plain"), Some("application/x-www-form-urlencoded"), Some("multipart/form-data; boundary=x"), None];

// A browser sends the saved Basic login with a form's POST; SQL over HTTP
// with that login runs only for a JSON body, which no form can send.
#[tokio::test]
async fn sql_with_the_saved_login_needs_json() {
    let s = setup().await;
    for path in ["v2/pipeline", "v3/pipeline", "v3/cursor"] {
        for content_type in SIMPLE {
            let mut r = http()
                .post(format!("{}/sql/box/{path}", s.url()))
                .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
                .header("origin", "https://elsewhere.example")
                .body(create_table());
            if let Some(t) = content_type {
                r = r.header("content-type", t);
            }
            let r = r.send().await.unwrap();
            assert_eq!(r.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE, "{path} as {content_type:?}");
            assert!(!owned(&s).await, "{path} as {content_type:?} ran");
        }
    }
    // also without the keys: the type is checked first
    let r = http().post(format!("{}/sql/box/v2/pipeline", s.url())).body(create_table()).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE);
    for content_type in ["application/json", "Application/JSON", "application/json; charset=utf-8"] {
        let r = http()
            .post(format!("{}/sql/box/v2/pipeline", s.url()))
            .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
            .header("content-type", content_type)
            .body(json!({"requests": [{"type": "close"}]}).to_string())
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::OK, "{content_type}");
    }
    let r = http()
        .post(format!("{}/sql/box/v2/pipeline", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .header("content-type", "application/jsonx")
        .body(json!({"requests": [{"type": "close"}]}).to_string())
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE);
}

// A bearer token is never sent by a browser on its own: a page must set the
// header, which takes a CORS preflight. libSQL clients send it, some
// without a content type (the Rust crate), and keep working.
#[tokio::test]
async fn sql_with_a_bearer_token_takes_any_body_type() {
    let s = setup().await;
    let r = http()
        .post(format!("{}/sql/box/v2/pipeline", s.url()))
        .header("authorization", format!("Bearer {SECRET_KEY}"))
        .body(create_table())
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    assert!(owned(&s).await);
}

// No route answers a CORS preflight with permission, so a page elsewhere
// cannot send JSON, an `Authorization` header, or a WebDAV method.
#[tokio::test]
async fn no_preflight_is_granted() {
    let s = setup().await;
    for path in ["/sql/box/v2/pipeline", "/sql/box/v3/pipeline", "/sql/box/v3/cursor", "/sql/box", "/dav/box/", "/box"]
    {
        let r = http()
            .request(reqwest::Method::OPTIONS, format!("{}{path}", s.url()))
            .header("origin", "https://elsewhere.example")
            .header("access-control-request-method", "POST")
            .header("access-control-request-headers", "content-type, authorization")
            .send()
            .await
            .unwrap();
        let granted: Vec<_> = r.headers().keys().filter(|k| k.as_str().starts_with("access-control-")).collect();
        assert!(granted.is_empty(), "{path}: {granted:?}");
    }
}

type Socket = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// A WebSocket to the bucket's SQL, with the saved Basic login and `origin`
/// as a browser sends them; the status of a refused upgrade.
async fn socket(s: &Server, origin: Option<&str>) -> Result<Socket, u16> {
    use base64::Engine;
    let mut req = format!("ws://{}/sql/box", s.addr).into_client_request().unwrap();
    let basic = base64::engine::general_purpose::STANDARD.encode(format!("{ACCESS_KEY}:{SECRET_KEY}"));
    req.headers_mut().insert("Sec-WebSocket-Protocol", "hrana3".parse().unwrap());
    req.headers_mut().insert("Authorization", format!("Basic {basic}").parse().unwrap());
    if let Some(o) = origin {
        req.headers_mut().insert("Origin", o.parse().unwrap());
    }
    match tokio_tungstenite::connect_async(req).await {
        Ok((ws, _)) => Ok(ws),
        Err(tokio_tungstenite::tungstenite::Error::Http(r)) => Err(r.status().as_u16()),
        Err(e) => panic!("{e}"),
    }
}

async fn recv(ws: &mut Socket) -> Value {
    loop {
        match ws.next().await.unwrap().unwrap() {
            Message::Text(t) => return serde_json::from_str(&t).unwrap(),
            _ => continue,
        }
    }
}

// A browser sends the saved login with a WebSocket upgrade too, and its
// `Origin`. An upgrade from another origin is refused; one from the
// server's own, or from a program that sends no `Origin`, is not.
#[tokio::test]
async fn sockets_from_another_origin_are_refused() {
    let s = setup().await;
    for origin in [
        "https://elsewhere.example",
        "null",
        &format!("http://{}.example", s.addr.ip()),
        &format!("http://{}:1", s.addr.ip()),
    ] {
        assert_eq!(socket(&s, Some(origin)).await.err(), Some(403), "{origin}");
    }
    for origin in [None, Some(format!("http://{}", s.addr)), Some(format!("HTTP://{}", s.addr))] {
        let mut ws = socket(&s, origin.as_deref()).await.unwrap_or_else(|e| panic!("{origin:?}: {e}"));
        ws.send(Message::text(json!({"type": "hello", "jwt": SECRET_KEY}).to_string())).await.unwrap();
        assert_eq!(recv(&mut ws).await, json!({"type": "hello_ok"}), "{origin:?}");
    }
}

// The saved login on the upgrade does not log the socket in: only the
// token in the hello does, which a page elsewhere does not know.
#[tokio::test]
async fn a_socket_logs_in_only_with_the_token() {
    let s = setup().await;
    let mut ws = socket(&s, None).await.unwrap();
    ws.send(Message::text(json!({"type": "hello"}).to_string())).await.unwrap();
    let r = recv(&mut ws).await;
    assert_eq!(r["type"], "hello_error", "{r}");
}

// WebDAV changes things only with methods a form cannot send: a POST, in
// any of a form's types, changes nothing.
#[tokio::test]
async fn webdav_posts_change_nothing() {
    let s = setup().await;
    for content_type in SIMPLE {
        for path in ["/dav/box/a.txt", "/dav/box/", "/dav/box/folder/", "/dav/new/"] {
            let mut r =
                http().post(format!("{}{path}", s.url())).basic_auth(ACCESS_KEY, Some(SECRET_KEY)).body("content");
            if let Some(t) = content_type {
                r = r.header("content-type", t);
            }
            // dav-server knows no POST: 501
            let status = r.send().await.unwrap().status();
            assert!(!status.is_success(), "{path} as {content_type:?}: {status}");
        }
    }
    let listed = s.client().list_objects_v2().bucket("box").send().await.unwrap();
    assert_eq!(listed.key_count(), Some(0));
    assert!(s.client().head_bucket().bucket("new").send().await.is_err());
}

// S3 takes only signed requests: the saved Basic login does not let a form
// put, post or delete.
#[tokio::test]
async fn s3_ignores_the_saved_login() {
    let s = setup().await;
    s.client()
        .put_object()
        .bucket("box")
        .key("keep.txt")
        .body(aws_sdk_s3::primitives::ByteStream::from_static(b"x"))
        .send()
        .await
        .unwrap();
    let basic = |r: reqwest::RequestBuilder| r.basic_auth(ACCESS_KEY, Some(SECRET_KEY));
    let r = basic(http().put(format!("{}/box/a.txt", s.url()))).body("x").send().await.unwrap();
    assert!(r.status().is_client_error(), "PUT: {}", r.status());
    let r = basic(http().delete(format!("{}/box/keep.txt", s.url()))).send().await.unwrap();
    assert!(r.status().is_client_error(), "DELETE: {}", r.status());
    // a browser form's upload (PostObject), with and without a key field
    let form = "--x\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\nform.txt\r\n\
                --x\r\nContent-Disposition: form-data; name=\"file\"; filename=\"f\"\r\n\r\ncontent\r\n--x--\r\n";
    let r = basic(http().post(format!("{}/box", s.url())))
        .header("content-type", "multipart/form-data; boundary=x")
        .body(form)
        .send()
        .await
        .unwrap();
    assert!(r.status().is_client_error(), "PostObject: {}", r.status());
    for content_type in SIMPLE {
        for path in ["/box?delete", "/box/b.txt?uploads", "/new"] {
            let mut r = basic(http().post(format!("{}{path}", s.url()))).body("<Delete/>");
            if let Some(t) = content_type {
                r = r.header("content-type", t);
            }
            let status = r.send().await.unwrap().status();
            assert!(status.is_client_error(), "{path} as {content_type:?}: {status}");
        }
    }
    let listed = s.client().list_objects_v2().bucket("box").send().await.unwrap();
    let keys: Vec<_> = listed.contents().iter().filter_map(|o| o.key()).collect();
    assert_eq!(keys, ["keep.txt"]);
    let uploads = s.client().list_multipart_uploads().bucket("box").send().await.unwrap();
    assert!(uploads.uploads().is_empty());
}
