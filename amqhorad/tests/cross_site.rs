//! Requests another website can make a visitor's browser send: forms, simple
//! `fetch` calls and WebSockets, which carry the Basic login the browser
//! saved for the server, and on a server without keys need none. None of
//! them may change anything.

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

// No route answers a CORS preflight with permission, with keys or without,
// so a page elsewhere cannot send JSON, an `Authorization` header, a PUT or
// DELETE, or a WebDAV method.
#[tokio::test]
async fn no_preflight_is_granted() {
    for s in [setup().await, anonymous().await] {
        for path in [
            "/sql/box/v2/pipeline",
            "/sql/box/v3/pipeline",
            "/sql/box/v3/cursor",
            "/sql/box",
            "/dav/box/",
            "/dav/box/a.txt",
            "/box",
            "/box/a.txt",
            "/",
        ] {
            for method in ["POST", "PUT", "DELETE", "MKCOL"] {
                let r = http()
                    .request(reqwest::Method::OPTIONS, format!("{}{path}", s.url()))
                    .header("origin", "https://elsewhere.example")
                    .header("sec-fetch-site", "cross-site")
                    .header("access-control-request-method", method)
                    .header("access-control-request-headers", "content-type, authorization")
                    .send()
                    .await
                    .unwrap();
                let granted: Vec<_> =
                    r.headers().keys().filter(|k| k.as_str().starts_with("access-control-")).collect();
                assert!(granted.is_empty(), "{method} {path}: {granted:?}");
            }
        }
    }
}

type Socket = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// A WebSocket to the bucket's SQL, with the saved Basic login and `origin`
/// as a browser sends them; the status of a refused upgrade.
async fn socket(s: &Server, origin: Option<&str>) -> Result<Socket, u16> {
    socket_with(s, origin, &[]).await
}

/// A WebSocket as [`socket`] opens it, with more `headers`, which replace
/// those of the same name.
async fn socket_with(s: &Server, origin: Option<&str>, headers: &[(&str, &str)]) -> Result<Socket, u16> {
    use base64::Engine;
    let mut req = format!("ws://{}/sql/box", s.addr).into_client_request().unwrap();
    for (name, value) in headers {
        let name: http::HeaderName = name.parse().unwrap();
        req.headers_mut().insert(name, value.parse().unwrap());
    }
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

// Behind a reverse proxy that puts its own address in `Host`, an upgrade
// from a page of the public site, named by `X-Forwarded-Host` or
// `Forwarded`, is the server's own; one from elsewhere is still refused.
#[tokio::test]
async fn sockets_behind_a_proxy() {
    let s = setup().await;
    let public = "https://files.example.org";
    for forwarded in [
        ("x-forwarded-host", "files.example.org"),
        ("x-forwarded-host", "files.example.org:443, 10.0.0.1"),
        ("forwarded", "for=192.0.2.60;proto=https;host=files.example.org"),
        ("forwarded", "host=\"files.example.org\", host=10.0.0.1"),
    ] {
        let headers = [("host", "127.0.0.1:9000"), forwarded];
        let mut ws = socket_with(&s, Some(public), &headers).await.unwrap_or_else(|e| panic!("{forwarded:?}: {e}"));
        ws.send(Message::text(json!({"type": "hello", "jwt": SECRET_KEY}).to_string())).await.unwrap();
        assert_eq!(recv(&mut ws).await, json!({"type": "hello_ok"}), "{forwarded:?}");
        for origin in ["https://evil.example", "null", "https://127.0.0.1:9001"] {
            assert_eq!(socket_with(&s, Some(origin), &headers).await.err(), Some(403), "{forwarded:?} {origin}");
        }
    }
    for headers in [
        [("host", "127.0.0.1:9000"), ("x-forwarded-host", "10.0.0.1, files.example.org")],
        [("host", "127.0.0.1:9000"), ("forwarded", "host=10.0.0.1, host=files.example.org")],
        [("host", "127.0.0.1:9000"), ("x-forwarded-host", "evil.example")],
    ] {
        assert_eq!(socket_with(&s, Some(public), &headers).await.err(), Some(403), "{headers:?}");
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

/// What a browser adds to a request that a page of another website makes it
/// send: `Sec-Fetch-Site` and `Origin` (both, or one of them in older
/// browsers), the `null` origin of a sandboxed page (the artefacts
/// endpoint's), and a page of a sibling host.
const FOREIGN: [&[(&str, &str)]; 5] = [
    &[("origin", "http://evil.example"), ("sec-fetch-site", "cross-site")],
    &[("origin", "http://evil.example")],
    &[("sec-fetch-site", "cross-site")],
    &[("origin", "null"), ("sec-fetch-site", "cross-site")],
    &[("sec-fetch-site", "same-site")],
];

fn with(mut r: reqwest::RequestBuilder, headers: &[(&str, &str)]) -> reqwest::RequestBuilder {
    for (name, value) in headers {
        r = r.header(*name, *value);
    }
    r
}

/// A server without keys, with the bucket `box` holding `keep.txt`.
async fn anonymous() -> Server {
    let s = Server::start_with(|c| c.credentials = None).await;
    assert_eq!(http().put(format!("{}/box", s.url())).send().await.unwrap().status(), StatusCode::OK);
    let r = http().put(format!("{}/box/keep.txt", s.url())).body("keep").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    s
}

/// The keys in `box`, listed over S3 without keys.
async fn keys(s: &Server) -> Vec<String> {
    let xml = http().get(format!("{}/box?list-type=2", s.url())).send().await.unwrap().text().await.unwrap();
    xml.split("<Key>").skip(1).filter_map(|k| k.split_once("</Key>")).map(|(k, _)| k.to_string()).collect()
}

/// A browser form's upload to S3 (POST Object), which needs no preflight.
fn form_upload(s: &Server, key: &str) -> reqwest::RequestBuilder {
    let form = format!(
        "--x\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\n{key}\r\n\
         --x\r\nContent-Disposition: form-data; name=\"file\"; filename=\"f\"\r\n\r\ncontent\r\n--x--\r\n"
    );
    http().post(format!("{}/box", s.url())).header("content-type", "multipart/form-data; boundary=x").body(form)
}

/// A `fetch` in `no-cors` mode of DeleteObjects: a POST of `text/plain`,
/// which needs no preflight, with the XML as its body (and no
/// `Content-MD5`, which would need one).
fn delete_keep(s: &Server) -> reqwest::RequestBuilder {
    http()
        .post(format!("{}/box?delete", s.url()))
        .header("content-type", "text/plain")
        .body("<Delete><Object><Key>keep.txt</Key></Object></Delete>")
}

// On a server without keys, a page of another website must not make its
// visitor's browser write to S3: a form's upload and a simple POST need no
// preflight, so they reach the server and are refused there.
#[tokio::test]
async fn s3_writes_from_another_website_are_refused() {
    let s = anonymous().await;
    for headers in FOREIGN {
        let r = with(form_upload(&s, "form.txt"), headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "POST Object with {headers:?}");
        let r = with(delete_keep(&s), headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "DeleteObjects with {headers:?}");
        let r = with(http().post(format!("{}/box/up.txt?uploads", s.url())), headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "CreateMultipartUpload with {headers:?}");
        // these need a preflight, which is never granted; refused anyway
        let r = with(http().put(format!("{}/box/put.txt", s.url())).body("x"), headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "PUT with {headers:?}");
        let r = with(http().delete(format!("{}/box/keep.txt", s.url())), headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "DELETE with {headers:?}");
        let r = with(http().put(format!("{}/new", s.url())), headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "CreateBucket with {headers:?}");
    }
    assert_eq!(keys(&s).await, ["keep.txt"]);
    let r = http().get(format!("{}/box?uploads", s.url())).send().await.unwrap().text().await.unwrap();
    assert!(!r.contains("<Upload>"), "{r}");
    assert_eq!(http().head(format!("{}/new", s.url())).send().await.unwrap().status(), StatusCode::NOT_FOUND);
    // reads stay open to links and downloads
    for headers in FOREIGN {
        let r = with(http().get(format!("{}/box/keep.txt", s.url())), headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::OK, "GET with {headers:?}");
    }
}

// The same requests from a program, which sends neither `Origin` nor
// `Sec-Fetch-Site`, or from a page of the server's own origin, still work.
#[tokio::test]
async fn s3_writes_from_programs_and_the_same_origin_work() {
    let s = anonymous().await;
    let own = format!("http://{}", s.addr);
    let same: &[(&str, &str)] = &[("origin", &own), ("sec-fetch-site", "same-origin")];
    for (headers, key) in [(&[][..], "form.txt"), (same, "same.txt")] {
        let r = with(form_upload(&s, key), headers).send().await.unwrap();
        assert!(r.status().is_success(), "POST Object with {headers:?}: {}", r.status());
    }
    let r = with(http().put(format!("{}/box/put.txt", s.url())).body("x"), same).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    assert_eq!(keys(&s).await, ["form.txt", "keep.txt", "put.txt", "same.txt"]);
    let r = delete_keep(&s).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    assert_eq!(keys(&s).await, ["form.txt", "put.txt", "same.txt"]);
}

// WebDAV with the login a browser saved, or on a server without keys: a
// form's POST and every method that writes are refused from another
// website, and work from programs and the server's own pages.
#[tokio::test]
async fn webdav_writes_from_another_website_are_refused() {
    for s in [setup().await, anonymous().await] {
        let login = |r: reqwest::RequestBuilder| r.basic_auth(ACCESS_KEY, Some(SECRET_KEY));
        let dav = |m: &str, path: &str| login(http().request(m.parse().unwrap(), format!("{}/dav{path}", s.url())));
        assert_eq!(dav("PUT", "/box/a.txt").body("a").send().await.unwrap().status(), StatusCode::CREATED);
        for headers in FOREIGN {
            for content_type in SIMPLE.iter().flatten() {
                let r = with(dav("POST", "/box/"), headers).header("content-type", *content_type).body("x");
                assert_eq!(r.send().await.unwrap().status(), StatusCode::FORBIDDEN, "POST with {headers:?}");
            }
            for (method, path) in [
                ("PUT", "/box/b.txt"),
                ("PUT", "/box/a.txt"),
                ("DELETE", "/box/a.txt"),
                ("MKCOL", "/box/folder/"),
                ("MKCOL", "/new/"),
                ("PROPPATCH", "/box/a.txt"),
                ("LOCK", "/box/a.txt"),
            ] {
                let r = with(dav(method, path), headers).body("x").send().await.unwrap();
                assert_eq!(r.status(), StatusCode::FORBIDDEN, "{method} {path} with {headers:?}");
            }
            let r = with(dav("MOVE", "/box/a.txt"), headers).header("destination", "/dav/box/moved.txt");
            assert_eq!(r.send().await.unwrap().status(), StatusCode::FORBIDDEN, "MOVE with {headers:?}");
            let r = with(dav("GET", "/box/a.txt"), headers).send().await.unwrap();
            assert_eq!(r.text().await.unwrap(), "a", "GET with {headers:?}");
            let r = with(dav("OPTIONS", "/box/a.txt"), headers).send().await.unwrap();
            assert!(r.status().is_success(), "OPTIONS with {headers:?}: {}", r.status());
        }
        let r = dav("PROPFIND", "/box/").header("depth", "1").send().await.unwrap().text().await.unwrap();
        assert!(r.contains("a.txt") && !r.contains("b.txt") && !r.contains("folder") && !r.contains("moved"), "{r}");
        assert_eq!(dav("GET", "/box/a.txt").send().await.unwrap().text().await.unwrap(), "a");
        assert_eq!(dav("PROPFIND", "/new/").send().await.unwrap().status(), StatusCode::NOT_FOUND);
        // the server's own page
        let own = format!("http://{}", s.addr);
        let same: &[(&str, &str)] = &[("origin", &own), ("sec-fetch-site", "same-origin")];
        let r = with(dav("PUT", "/box/a.txt"), same).body("b").send().await.unwrap();
        assert_eq!(r.status(), StatusCode::NO_CONTENT);
        assert_eq!(dav("GET", "/box/a.txt").send().await.unwrap().text().await.unwrap(), "b");
    }
}

// Behind a reverse proxy that puts its own address in `Host`, the public
// host comes in `X-Forwarded-Host` or `Forwarded`: a page of the public
// site writes, a page elsewhere still does not.
#[tokio::test]
async fn writes_behind_a_proxy() {
    let s = anonymous().await;
    let proxied = |headers: &[(&str, &str)]| {
        with(http().put(format!("{}/dav/box/p.txt", s.url())).header("host", "127.0.0.1:9000").body("p"), headers)
    };
    let public = "https://files.example.org";
    for forwarded in [
        ("x-forwarded-host", "files.example.org"),
        ("x-forwarded-host", "files.example.org, 10.0.0.1"),
        ("forwarded", "for=192.0.2.60;proto=https;host=files.example.org"),
        ("forwarded", "for=\"[2001:db8::1]:4711\";host=\"files.example.org:443\";proto=https, for=10.0.0.1"),
        ("Forwarded", "Host=FILES.example.org"),
    ] {
        let r = proxied(&[forwarded, ("origin", public)]).send().await.unwrap();
        assert!(r.status().is_success(), "{forwarded:?}: {}", r.status());
        let r = proxied(&[forwarded, ("origin", "https://evil.example")]).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "{forwarded:?}");
        let r = proxied(&[forwarded, ("origin", "null")]).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "{forwarded:?}");
    }
    // only the first value or element is the public host; a fetch from
    // the same origin still says `cross-site` when the proxy is elsewhere
    for headers in [
        [("x-forwarded-host", "10.0.0.1, files.example.org"), ("origin", public)],
        [("forwarded", "host=10.0.0.1, host=files.example.org"), ("origin", public)],
        [("forwarded", "host=\"files.example.org;x, y\""), ("origin", public)],
        [("x-forwarded-host", "files.example.org"), ("sec-fetch-site", "cross-site")],
    ] {
        let r = proxied(&headers).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::FORBIDDEN, "{headers:?}");
    }
    let r = proxied(&[("origin", public)]).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::FORBIDDEN, "without forwarded headers");
}

// SQL over HTTP keeps its own rule (a JSON body or a bearer token) and is
// not refused for an `Origin`: a page of the server's own origin runs SQL
// with the saved login, and another website's form gets 415, not 403.
#[tokio::test]
async fn sql_over_http_keeps_its_rule() {
    let s = setup().await;
    let own = format!("http://{}", s.addr);
    let r = http()
        .post(format!("{}/sql/box/v2/pipeline", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .header("origin", &own)
        .header("sec-fetch-site", "same-origin")
        .json(&json!({"requests": [{"type": "close"}]}))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    let r = with(http().post(format!("{}/sql/box/v2/pipeline", s.url())), FOREIGN[0])
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .header("content-type", "text/plain")
        .body(create_table())
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::UNSUPPORTED_MEDIA_TYPE);
    assert!(!owned(&s).await);
}
