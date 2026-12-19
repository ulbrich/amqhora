//! Artefacts over HTTP: `/artefacts/<bucket>/<path>` serves the current
//! content of the files of the buckets listed in `[artefacts]`, read-only
//! and without keys, as static pages.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;
use reqwest::StatusCode;
use reqwest::header::HeaderMap;

const CSP: &str = "sandbox allow-scripts allow-forms allow-popups allow-downloads";

/// A server whose artefacts endpoint serves `site` and the buckets named
/// `ci-…`.
async fn server() -> Server {
    Server::start_with(|c| c.artefacts = vec!["site".into(), "ci-*".into()]).await
}

/// An HTTP client without keys that does not follow redirects.
fn http() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap()
}

/// Writes `body` at `key` of `bucket` over S3, making the bucket if needed.
async fn put(s: &Server, bucket: &str, key: &str, body: &'static [u8], media_type: &str) {
    let c = s.client();
    let _ = c.create_bucket().bucket(bucket).send().await;
    c.put_object()
        .bucket(bucket)
        .key(key)
        .content_type(media_type)
        .body(ByteStream::from_static(body))
        .send()
        .await
        .unwrap();
}

struct Answer {
    status: StatusCode,
    headers: HeaderMap,
    body: Vec<u8>,
}

impl Answer {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).map(|v| v.to_str().unwrap())
    }

    fn text(&self) -> String {
        String::from_utf8(self.body.clone()).unwrap()
    }

    /// The headers every answer of the endpoint has.
    fn assert_guarded(&self) {
        assert_eq!(self.header("content-security-policy"), Some(CSP), "{}", self.status);
        assert_eq!(self.header("x-content-type-options"), Some("nosniff"), "{}", self.status);
        assert_eq!(self.header("access-control-allow-origin"), Some("*"), "{}", self.status);
        assert!(self.header("access-control-allow-credentials").is_none());
    }
}

async fn send(r: reqwest::RequestBuilder) -> Answer {
    let r = r.send().await.unwrap();
    let (status, headers) = (r.status(), r.headers().clone());
    let body = r.bytes().await.unwrap().to_vec();
    Answer { status, headers, body }
}

async fn get(s: &Server, path: &str) -> Answer {
    send(http().get(format!("{}{path}", s.url()))).await
}

/// A request sent as it is, without the normalising of a URL parser, which
/// takes `..` and `%2e%2e` out before it sends.
async fn raw(s: &Server, target: &str) -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let mut tcp = tokio::net::TcpStream::connect(s.addr).await.unwrap();
    let req = format!("GET {target} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n", s.addr);
    tcp.write_all(req.as_bytes()).await.unwrap();
    let mut out = Vec::new();
    tcp.read_to_end(&mut out).await.unwrap();
    String::from_utf8_lossy(&out).into_owned()
}

#[tokio::test]
async fn off_by_default() {
    let s = Server::start().await;
    put(&s, "site", "index.html", b"<p>home</p>", "text/html").await;
    for path in ["/artefacts", "/artefacts/", "/artefacts/site", "/artefacts/site/", "/artefacts/site/index.html"] {
        let a = get(&s, path).await;
        assert_eq!(a.status, StatusCode::NOT_FOUND, "{path}");
        a.assert_guarded();
    }
}

#[tokio::test]
async fn files_folders_and_index_pages() {
    let s = server().await;
    put(&s, "site", "index.html", b"<p>home</p>", "text/html").await;
    put(&s, "site", "app.js", b"console.log(1)", "text/javascript").await;
    put(&s, "site", "docs/index.html", b"<p>docs</p>", "text/html").await;
    put(&s, "site", "docs/guide.html", b"<p>guide</p>", "text/html").await;
    put(&s, "site", "assets/logo.svg", b"<svg/>", "image/svg+xml").await;
    put(&s, "site", "empty/", b"", "application/octet-stream").await;

    let a = get(&s, "/artefacts/site/app.js").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "console.log(1)"));
    assert_eq!(a.header("content-type"), Some("text/javascript"));
    a.assert_guarded();
    let a = get(&s, "/artefacts/site/docs/guide.html").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "<p>guide</p>"));

    // a folder without its slash: a redirect to it with the slash, the
    // query kept
    let a = get(&s, "/artefacts/site/docs?v=2&x").await;
    assert_eq!(a.status, StatusCode::MOVED_PERMANENTLY);
    assert_eq!(a.header("location"), Some("/artefacts/site/docs/?v=2&x"));
    a.assert_guarded();
    let a = get(&s, "/artefacts/site").await;
    assert_eq!((a.status, a.header("location")), (StatusCode::MOVED_PERMANENTLY, Some("/artefacts/site/")));

    // a folder with its slash: its index.html
    let a = get(&s, "/artefacts/site/").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "<p>home</p>"));
    assert_eq!(a.header("content-type"), Some("text/html"));
    let a = get(&s, "/artefacts/site/docs/").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "<p>docs</p>"));

    // never a listing: a folder without index.html, an empty one, the top
    for path in ["/artefacts/site/assets/", "/artefacts/site/empty/", "/artefacts/", "/artefacts"] {
        let a = get(&s, path).await;
        assert_eq!(a.status, StatusCode::NOT_FOUND, "{path}");
        assert!(!a.text().contains("logo"), "{path}");
        a.assert_guarded();
    }
    // a file is no folder
    assert_eq!(get(&s, "/artefacts/site/app.js/").await.status, StatusCode::NOT_FOUND);
    assert_eq!(get(&s, "/artefacts/site/app.js/x").await.status, StatusCode::NOT_FOUND);
    assert_eq!(get(&s, "/artefacts/site/nothing.html").await.status, StatusCode::NOT_FOUND);
}

// Names are percent-decoded and compared as bytes: no normalisation.
#[tokio::test]
async fn names_are_bytes() {
    let s = server().await;
    put(&s, "site", "a b/caf\u{e9}.txt", b"nfc", "text/plain").await;
    put(&s, "site", "100%.txt", b"percent", "text/plain").await;
    let a = get(&s, "/artefacts/site/a%20b/caf%C3%A9.txt").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "nfc"));
    // the same name in NFD is another name
    assert_eq!(get(&s, "/artefacts/site/a%20b/cafe%CC%81.txt").await.status, StatusCode::NOT_FOUND);
    let a = get(&s, "/artefacts/site/100%25.txt").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "percent"));
}

// `..`, `.`, empty parts and encoded slashes are refused before anything
// is looked up, also where a URL parser would have taken them out.
#[tokio::test]
async fn paths_that_climb_are_refused() {
    let s = server().await;
    put(&s, "site", "index.html", b"home", "text/html").await;
    put(&s, "site", "docs/index.html", b"docs", "text/html").await;
    put(&s, "ci-1", "secret.txt", b"other bucket", "text/plain").await;
    for target in [
        "/artefacts/site/docs/../index.html",
        "/artefacts/site/docs/%2e%2e/index.html",
        "/artefacts/site/../ci-1/secret.txt",
        "/artefacts/site/./index.html",
        "/artefacts/site//index.html",
        "/artefacts//site/index.html",
        "/artefacts/site/docs%2Findex.html",
        "/artefacts/site/a%00b",
        "/artefacts/..",
    ] {
        let answer = raw(&s, target).await;
        assert!(answer.starts_with("HTTP/1.1 400"), "{target}: {answer}");
        assert!(answer.to_ascii_lowercase().contains(&format!("content-security-policy: {CSP}")), "{target}");
        assert!(!answer.contains("home") && !answer.contains("other bucket"), "{target}");
    }
    assert!(raw(&s, "/artefacts/site/index.html").await.starts_with("HTTP/1.1 200"));
}

#[tokio::test]
async fn missing_and_the_404_page() {
    let s = server().await;
    put(&s, "site", "index.html", b"home", "text/html").await;
    let plain = get(&s, "/artefacts/site/missing.html").await;
    assert_eq!(plain.status, StatusCode::NOT_FOUND);
    plain.assert_guarded();
    assert!(!plain.text().contains("home"));

    put(&s, "site", "404.html", b"<h1>not here</h1>", "text/html").await;
    for path in ["/artefacts/site/missing.html", "/artefacts/site/a/b/c", "/artefacts/site/nofolder/"] {
        let a = get(&s, path).await;
        assert_eq!((a.status, a.text().as_str()), (StatusCode::NOT_FOUND, "<h1>not here</h1>"), "{path}");
        assert_eq!(a.header("content-type"), Some("text/html"));
        assert_eq!(a.header("content-length"), Some("17"));
        a.assert_guarded();
    }
    let a = send(http().head(format!("{}/artefacts/site/missing.html", s.url()))).await;
    assert_eq!(a.status, StatusCode::NOT_FOUND);
    assert!(a.body.is_empty());
    assert_eq!(a.header("content-length"), Some("17"));
    a.assert_guarded();
    // only the bucket's own 404.html, at its root
    put(&s, "ci-2", "docs/404.html", b"deep", "text/html").await;
    let a = get(&s, "/artefacts/ci-2/docs/missing").await;
    assert_eq!(a.status, StatusCode::NOT_FOUND);
    assert_eq!(a.body, plain.body);
    // the 404 page itself is a file like any other
    let a = get(&s, "/artefacts/site/404.html").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "<h1>not here</h1>"));
}

// What is in the trash, and a file without content, are not there.
#[tokio::test]
async fn trash_and_files_without_content() {
    let s = server().await;
    put(&s, "site", "gone.txt", b"gone", "text/plain").await;
    put(&s, "site", "old/index.html", b"old", "text/html").await;
    put(&s, "site", "empty.txt", b"", "text/plain").await;
    assert_eq!(get(&s, "/artefacts/site/gone.txt").await.status, StatusCode::OK);
    let c = s.client();
    c.delete_object().bucket("site").key("gone.txt").send().await.unwrap();
    c.delete_object().bucket("site").key("old/index.html").send().await.unwrap();
    assert_eq!(get(&s, "/artefacts/site/gone.txt").await.status, StatusCode::NOT_FOUND);
    assert_eq!(get(&s, "/artefacts/site/old/").await.status, StatusCode::NOT_FOUND);
    assert_eq!(get(&s, "/artefacts/site/old/index.html").await.status, StatusCode::NOT_FOUND);
    // a file whose content is empty is served empty
    let a = get(&s, "/artefacts/site/empty.txt").await;
    assert_eq!((a.status, a.body.len()), (StatusCode::OK, 0));
    assert_eq!(a.header("content-length"), Some("0"));
    // a file that has no content at all, made by another program
    {
        let ct = amqhora::Container::open(s.data().join("site.amqhora"), amqhora::OpenOptions::new()).unwrap();
        ct.create_file(amqhora::Id::ROOT, "none.txt", amqhora::FileOptions::new()).unwrap();
        ct.close().unwrap();
    }
    assert_eq!(get(&s, "/artefacts/site/none.txt").await.status, StatusCode::NOT_FOUND);
}

// A bucket that is not listed answers as one that does not exist, so the
// endpoint does not tell which buckets there are.
#[tokio::test]
async fn unlisted_buckets_are_like_missing_ones() {
    let s = server().await;
    put(&s, "private", "index.html", b"private", "text/html").await;
    put(&s, "cix", "index.html", b"cix", "text/html").await;
    put(&s, "ci-1", "index.html", b"ci", "text/html").await;
    let strip = |a: Answer| {
        let mut h = a.headers.clone();
        h.remove("date");
        (a.status, h, a.body)
    };
    for path in ["/index.html", "/", "", "/missing"] {
        let missing = strip(get(&s, &format!("/artefacts/ci-none{path}")).await);
        assert_eq!(missing.0, StatusCode::NOT_FOUND, "{path}");
        for bucket in ["private", "cix", "nothing", "artefacts", "dav", "sql"] {
            let a = strip(get(&s, &format!("/artefacts/{bucket}{path}")).await);
            assert_eq!(a, missing, "{bucket}{path}");
        }
    }
    // `ci-*` is a pattern: any bucket whose name begins with `ci-`
    let a = get(&s, "/artefacts/ci-1/").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "ci"));
}

// An encrypted bucket is never served, whatever the path: neither one with a
// password in the configuration, which the server unlocks, nor a container
// with a key, plain files in it included.
#[tokio::test]
async fn encrypted_buckets_are_refused() {
    let dir = tempfile::tempdir().unwrap();
    {
        let ct =
            amqhora::Container::create(dir.path().join("ci-locked.amqhora"), amqhora::CreateOptions::new()).unwrap();
        ct.encryption().add_password("pw", "").unwrap();
        let sealed = || amqhora::VersionOptions::new().media_type("text/html").sealing(amqhora::Sealing::Sealed);
        let f = ct.create_file(amqhora::Id::ROOT, "index.html", amqhora::FileOptions::new()).unwrap();
        ct.write(f, b"<p>sealed content</p>", sealed()).unwrap();
        let f =
            ct.create_file(amqhora::Id::ROOT, "secret.html", amqhora::FileOptions::new().sealed_name(true)).unwrap();
        ct.write(f, b"<p>sealed name</p>", sealed()).unwrap();
        let f = ct.create_file(amqhora::Id::ROOT, "plain.html", amqhora::FileOptions::new()).unwrap();
        ct.write(f, b"<p>plain</p>", amqhora::VersionOptions::new().media_type("text/html")).unwrap();
        ct.close().unwrap();
    }
    let s = start_in_with(dir, |c| {
        c.artefacts = vec!["site".into(), "ci-*".into()];
        c.passwords.insert("site".into(), "site password".into());
    })
    .await;
    put(&s, "site", "index.html", b"<p>encrypted</p>", "text/html").await;
    put(&s, "site", "404.html", b"<p>encrypted 404</p>", "text/html").await;
    for path in [
        "/artefacts/site/",
        "/artefacts/site",
        "/artefacts/site/index.html",
        "/artefacts/site/missing",
        "/artefacts/ci-locked/",
        "/artefacts/ci-locked",
        "/artefacts/ci-locked/index.html",
        "/artefacts/ci-locked/secret.html",
        "/artefacts/ci-locked/plain.html",
        "/artefacts/ci-locked/missing",
    ] {
        let a = get(&s, path).await;
        assert_eq!(a.status, StatusCode::FORBIDDEN, "{path}");
        a.assert_guarded();
        let text = a.text();
        assert!(!text.contains("<p>"), "{path}: {text}");
        let a = send(http().head(format!("{}{path}", s.url()))).await;
        assert_eq!(a.status, StatusCode::FORBIDDEN, "HEAD {path}");
    }
    // the keys still read it
    let got = s.client().get_object().bucket("site").key("index.html").send().await.unwrap();
    assert_eq!(&got.body.collect().await.unwrap().into_bytes()[..], b"<p>encrypted</p>");
}

#[tokio::test]
async fn headers() {
    let s = server().await;
    put(&s, "site", "page.html", b"<p>hello</p>", "text/html; charset=utf-8").await;
    let a = get(&s, "/artefacts/site/page.html").await;
    assert_eq!(a.status, StatusCode::OK);
    a.assert_guarded();
    assert_eq!(a.header("content-type"), Some("text/html; charset=utf-8"));
    assert_eq!(a.header("content-length"), Some("12"));
    assert_eq!(a.header("accept-ranges"), Some("bytes"));
    assert_eq!(a.header("cache-control"), Some("no-cache"));
    let etag = a.header("etag").unwrap();
    assert!(etag.starts_with('"') && etag.ends_with('"') && etag.len() > 2, "a strong tag: {etag}");
    let modified = a.header("last-modified").unwrap();
    assert!(modified.ends_with(" GMT"), "{modified}");
    assert!(a.header("www-authenticate").is_none());

    // the keys of a request change nothing: the endpoint serves anyone
    let a = send(http().get(format!("{}/artefacts/site/page.html", s.url())).basic_auth("x", Some("wrong"))).await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "<p>hello</p>"));

    let a = send(http().head(format!("{}/artefacts/site/page.html", s.url()))).await;
    assert_eq!(a.status, StatusCode::OK);
    assert!(a.body.is_empty());
    assert_eq!(a.header("content-length"), Some("12"));
    assert_eq!(a.header("etag"), Some(etag));
    a.assert_guarded();
}

#[tokio::test]
async fn conditional_requests() {
    let s = server().await;
    put(&s, "site", "app.js", b"let a = 1", "text/javascript").await;
    let url = format!("{}/artefacts/site/app.js", s.url());
    let first = get(&s, "/artefacts/site/app.js").await;
    let etag = first.header("etag").unwrap().to_string();
    let modified = first.header("last-modified").unwrap().to_string();

    for value in [etag.clone(), format!("\"other\", {etag}"), format!("W/{etag}"), "*".into()] {
        let a = send(http().get(&url).header("if-none-match", &value)).await;
        assert_eq!(a.status, StatusCode::NOT_MODIFIED, "{value}");
        assert!(a.body.is_empty());
        assert_eq!(a.header("etag"), Some(etag.as_str()));
        a.assert_guarded();
    }
    let a = send(http().get(&url).header("if-none-match", "\"other\"")).await;
    assert_eq!(a.status, StatusCode::OK);
    let a = send(http().head(&url).header("if-none-match", &etag)).await;
    assert_eq!(a.status, StatusCode::NOT_MODIFIED);

    let a = send(http().get(&url).header("if-modified-since", &modified)).await;
    assert_eq!(a.status, StatusCode::NOT_MODIFIED);
    a.assert_guarded();
    let a = send(http().get(&url).header("if-modified-since", "Mon, 01 Jan 2001 00:00:00 GMT")).await;
    assert_eq!(a.status, StatusCode::OK);
    // If-None-Match decides when both are given
    let a = send(http().get(&url).header("if-none-match", "\"other\"").header("if-modified-since", &modified)).await;
    assert_eq!(a.status, StatusCode::OK);

    // a version written later: new content, a new tag
    put(&s, "site", "app.js", b"let a = 2", "text/javascript").await;
    let a = send(http().get(&url).header("if-none-match", &etag)).await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "let a = 2"));
    assert_ne!(a.header("etag"), Some(etag.as_str()));
}

#[tokio::test]
async fn ranges() {
    let s = server().await;
    put(&s, "site", "data.txt", b"0123456789", "text/plain").await;
    let url = format!("{}/artefacts/site/data.txt", s.url());
    for (range, body, content_range) in [
        ("bytes=0-4", "01234", "bytes 0-4/10"),
        ("bytes=5-", "56789", "bytes 5-9/10"),
        ("bytes=-3", "789", "bytes 7-9/10"),
        ("bytes=8-100", "89", "bytes 8-9/10"),
    ] {
        let a = send(http().get(&url).header("range", range)).await;
        assert_eq!((a.status, a.text().as_str()), (StatusCode::PARTIAL_CONTENT, body), "{range}");
        assert_eq!(a.header("content-range"), Some(content_range), "{range}");
        assert_eq!(a.header("content-length"), Some(body.len().to_string().as_str()), "{range}");
        a.assert_guarded();
    }
    for range in ["bytes=10-", "bytes=20-30", "bytes=-0"] {
        let a = send(http().get(&url).header("range", range)).await;
        assert_eq!(a.status, StatusCode::RANGE_NOT_SATISFIABLE, "{range}");
        assert_eq!(a.header("content-range"), Some("bytes */10"), "{range}");
        a.assert_guarded();
    }
    // several ranges, or what is no byte range: the whole content
    for range in ["bytes=0-1,4-5", "lines=1-2", "bytes=x-y", "bytes=5-2"] {
        let a = send(http().get(&url).header("range", range)).await;
        assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "0123456789"), "{range}");
    }
    // If-Range with another tag: the whole content
    let a = send(http().get(&url).header("range", "bytes=0-1").header("if-range", "\"old\"")).await;
    assert_eq!(a.status, StatusCode::OK);
    let etag = get(&s, "/artefacts/site/data.txt").await.header("etag").unwrap().to_string();
    let a = send(http().get(&url).header("range", "bytes=0-1").header("if-range", &etag)).await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::PARTIAL_CONTENT, "01"));
}

#[tokio::test]
async fn only_get_and_head() {
    let s = server().await;
    put(&s, "site", "index.html", b"home", "text/html").await;
    for method in ["POST", "PUT", "DELETE", "PATCH", "OPTIONS", "PROPFIND", "MKCOL"] {
        for path in ["/artefacts/site/index.html", "/artefacts/site/new.html", "/artefacts/private/x", "/artefacts"] {
            let m = reqwest::Method::from_bytes(method.as_bytes()).unwrap();
            let a = send(http().request(m, format!("{}{path}", s.url())).body("changed")).await;
            assert_eq!(a.status, StatusCode::METHOD_NOT_ALLOWED, "{method} {path}");
            assert_eq!(a.header("allow"), Some("GET, HEAD"), "{method} {path}");
            a.assert_guarded();
        }
    }
    let a = get(&s, "/artefacts/site/index.html").await;
    assert_eq!(a.text(), "home");
    assert_eq!(get(&s, "/artefacts/site/new.html").await.status, StatusCode::NOT_FOUND);
}

// `artefacts` is no bucket name: a container of that name is no bucket, as
// one named `dav` or `sql` is not; S3 and WebDAV go on as before.
#[tokio::test]
async fn s3_and_webdav_are_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    for name in ["artefacts", "dav"] {
        let path = dir.path().join(format!("{name}.amqhora"));
        let ct = amqhora::Container::create(&path, amqhora::CreateOptions::new()).unwrap();
        let f = ct.create_file(amqhora::Id::ROOT, "index.html", amqhora::FileOptions::new()).unwrap();
        ct.write(f, b"reserved", amqhora::VersionOptions::new().media_type("text/html")).unwrap();
        ct.close().unwrap();
    }
    let s = start_in_with(dir, |c| c.artefacts = vec!["*".into()]).await;
    let c = s.client();
    let names: Vec<String> =
        c.list_buckets().send().await.unwrap().buckets().iter().map(|b| b.name().unwrap().to_string()).collect();
    assert!(names.is_empty(), "{names:?}");
    assert!(c.create_bucket().bucket("artefacts").send().await.is_err());
    assert!(c.get_object().bucket("artefacts").key("index.html").send().await.is_err());
    assert!(c.put_object().bucket("artefacts").key("x").body(ByteStream::from_static(b"x")).send().await.is_err());
    let a = get(&s, "/artefacts/artefacts/index.html").await;
    assert_eq!(a.status, StatusCode::NOT_FOUND);
    assert!(!a.text().contains("reserved"));
    let dav = |path: &str| http().get(format!("{}/dav{path}", s.url())).basic_auth(ACCESS_KEY, Some(SECRET_KEY));
    assert_eq!(send(dav("/artefacts/index.html")).await.status, StatusCode::NOT_FOUND);

    // signed S3 and WebDAV with keys work as before, and without keys not
    put(&s, "site", "index.html", b"home", "text/html").await;
    let got = c.get_object().bucket("site").key("index.html").send().await.unwrap();
    assert_eq!(&got.body.collect().await.unwrap().into_bytes()[..], b"home");
    let a = send(dav("/site/index.html")).await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "home"));
    assert!(a.header("content-security-policy").is_none(), "only the artefacts endpoint sandboxes");
    assert_eq!(get(&s, "/dav/site/index.html").await.status, StatusCode::UNAUTHORIZED);
    assert_eq!(get(&s, "/site/index.html").await.status, StatusCode::FORBIDDEN);
    // and the endpoint serves the same file
    let a = get(&s, "/artefacts/site/").await;
    assert_eq!((a.status, a.text().as_str()), (StatusCode::OK, "home"));
}
