//! The empty file Finder and Windows make before they send its content:
//! when the same account's PUT of content follows soon, the empty version
//! goes to the version trash, so that the history begins with the content.

mod common;

use std::time::Duration;

use aws_sdk_s3::primitives::ByteStream;
use common::*;
use reqwest::{Method, StatusCode};

struct Dav {
    http: reqwest::Client,
    base: String,
    user: (&'static str, &'static str),
}

impl Dav {
    fn new(s: &Server) -> Dav {
        Dav::with(s, ACCESS_KEY, SECRET_KEY)
    }

    fn with(s: &Server, access: &'static str, secret: &'static str) -> Dav {
        Dav { http: reqwest::Client::new(), base: format!("{}/dav", s.url()), user: (access, secret) }
    }

    fn req(&self, method: &str, path: &str) -> reqwest::RequestBuilder {
        self.http
            .request(Method::from_bytes(method.as_bytes()).unwrap(), format!("{}{path}", self.base))
            .basic_auth(self.user.0, Some(self.user.1))
    }

    async fn put(&self, path: &str, body: &'static str) -> StatusCode {
        self.req("PUT", path).body(body).send().await.unwrap().status()
    }

    async fn get(&self, path: &str) -> String {
        let r = self.req("GET", path).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::OK, "GET {path}");
        r.text().await.unwrap()
    }
}

const LOCK: &str = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#;

/// A server with a second account, `other`, and the bucket `box`.
async fn start(change: impl FnOnce(&mut amqhorad::Config)) -> (Server, aws_sdk_s3::Client, Dav) {
    let s = Server::start_with(|c| {
        c.accounts.push(amqhorad::Account::full("other", "other-secret"));
        change(c);
    })
    .await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    let d = Dav::new(&s);
    (s, c, d)
}

/// Opens the container of `box` next to the server, as another program
/// would.
fn container(s: &Server) -> amqhora::Container {
    amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap()
}

/// The versions of `path` as (label, size, in the trash), oldest first.
fn versions(s: &Server, path: &str) -> Vec<(String, u64, bool)> {
    let c = container(s);
    let file = c.node_at(path).unwrap().id;
    c.versions(file).unwrap().into_iter().map(|v| (v.label.clone(), v.size, v.is_deleted())).collect()
}

/// The ETags of the versions S3 lists for `key`, newest first.
async fn s3_versions(c: &aws_sdk_s3::Client, key: &str) -> Vec<String> {
    let out = c.list_object_versions().bucket("box").prefix(key).send().await.unwrap();
    out.versions().iter().filter(|v| v.key() == Some(key)).map(|v| v.e_tag().unwrap().to_string()).collect()
}

fn kept(labels: &[(&str, u64)]) -> Vec<(String, u64, bool)> {
    labels.iter().map(|(l, n)| (l.to_string(), *n, false)).collect()
}

const EMPTY_ETAG: &str = "\"d41d8cd98f00b204e9800998ecf8427e\"";
/// The MD5 of `content`.
const CONTENT_ETAG: &str = "\"9a0364b9e99bb480dd25e1f0284c8555\"";

// Finder's copy: an empty PUT, a LOCK, the PUT of the content under the
// lock, UNLOCK. The file has one version to see, 2 with the content; the
// empty version 1 is in the version trash, where S3 does not list it, and
// comes back with its ETag when it is restored.
#[tokio::test]
async fn finder_copy_keeps_only_the_content() {
    let (s, c, d) = start(|_| {}).await;
    assert_eq!(d.put("/box/a.txt", "").await, StatusCode::CREATED);
    let r = d.req("LOCK", "/box/a.txt").body(LOCK).send().await.unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    let token = r.headers()["lock-token"].to_str().unwrap().to_string();
    let r = d.req("PUT", "/box/a.txt").header("If", format!("({token})")).body("content").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);
    let r = d.req("UNLOCK", "/box/a.txt").header("Lock-Token", &token).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);

    assert_eq!(d.get("/box/a.txt").await, "content");
    assert_eq!(versions(&s, "a.txt"), [("1".to_string(), 0, true), ("2".to_string(), 7, false)]);
    assert_eq!(s3_versions(&c, "a.txt").await, [CONTENT_ETAG]);
    let head = c.head_object().bucket("box").key("a.txt").send().await.unwrap();
    assert_eq!(head.e_tag(), Some(CONTENT_ETAG));

    // restored by another program, it is listed again with its ETag
    let k = container(&s);
    let file = k.node_at("a.txt").unwrap().id;
    let empty = k.versions(file).unwrap()[0].id;
    k.trash().restore_version(file, empty).unwrap();
    assert_eq!(s3_versions(&c, "a.txt").await, [CONTENT_ETAG, EMPTY_ETAG]);
}

// The same without a lock, and in a folder: two PUTs in a row.
#[tokio::test]
async fn two_puts_in_a_row() {
    let (s, _c, d) = start(|_| {}).await;
    assert_eq!(d.req("MKCOL", "/box/f").send().await.unwrap().status(), StatusCode::CREATED);
    assert_eq!(d.put("/box/f/b.txt", "").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/f/b.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "f/b.txt"), [("1".to_string(), 0, true), ("2".to_string(), 7, false)]);
    // the next PUT adds a version as always
    assert_eq!(d.put("/box/f/b.txt", "more").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "f/b.txt")[1..], kept(&[("2", 7), ("3", 4)]));
}

// A file made empty on purpose keeps its empty version: alone, or emptied
// after it had content.
#[tokio::test]
async fn an_empty_file_stays_empty() {
    let (s, _c, d) = start(|_| {}).await;
    assert_eq!(d.put("/box/empty.txt", "").await, StatusCode::CREATED);
    assert_eq!(d.get("/box/empty.txt").await, "");
    assert_eq!(versions(&s, "empty.txt"), kept(&[("1", 0)]));

    assert_eq!(d.put("/box/c.txt", "x").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/c.txt", "").await, StatusCode::NO_CONTENT);
    assert_eq!(d.put("/box/c.txt", "y").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "c.txt"), kept(&[("1", 1), ("2", 0), ("3", 1)]));
    // a second empty PUT is a version too, and what follows it keeps both
    assert_eq!(d.put("/box/twice.txt", "").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/twice.txt", "").await, StatusCode::NO_CONTENT);
    assert_eq!(d.put("/box/twice.txt", "z").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "twice.txt"), kept(&[("1", 0), ("2", 0), ("3", 1)]));
}

// After the window, the empty version stays; with a window of zero, always.
#[tokio::test]
async fn a_put_after_the_window_keeps_both() {
    let (s, _c, d) = start(|c| c.placeholder_window = Duration::from_millis(300)).await;
    assert_eq!(d.put("/box/late.txt", "").await, StatusCode::CREATED);
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(d.put("/box/late.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "late.txt"), kept(&[("1", 0), ("2", 7)]));

    let (s, _c, d) = start(|c| c.placeholder_window = Duration::ZERO).await;
    assert_eq!(d.put("/box/off.txt", "").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/off.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "off.txt"), kept(&[("1", 0), ("2", 7)]));
}

// A PUT from another account keeps the empty version; so does the next PUT
// of the account that made it, since the file has more than one version
// then.
#[tokio::test]
async fn a_put_from_another_account_keeps_both() {
    let (s, _c, d) = start(|_| {}).await;
    let other = Dav::with(&s, "other", "other-secret");
    assert_eq!(d.put("/box/a.txt", "").await, StatusCode::CREATED);
    assert_eq!(other.put("/box/a.txt", "theirs").await, StatusCode::NO_CONTENT);
    assert_eq!(d.put("/box/a.txt", "mine").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "a.txt"), kept(&[("1", 0), ("2", 6), ("3", 4)]));
}

// A file with another version by then keeps all of them: written by another
// program, or by S3. An empty version that is signed stays too, and an
// empty object S3 makes is never replaced.
#[tokio::test]
async fn other_writes_keep_every_version() {
    let (s, c, d) = start(|_| {}).await;
    assert_eq!(d.put("/box/a.txt", "").await, StatusCode::CREATED);
    let k = container(&s);
    let file = k.node_at("a.txt").unwrap().id;
    k.write(file, &b"by another program"[..], amqhora::VersionOptions::new()).unwrap();
    assert_eq!(d.put("/box/a.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "a.txt"), kept(&[("1", 0), ("2", 18), ("3", 7)]));

    assert_eq!(d.put("/box/b.txt", "").await, StatusCode::CREATED);
    c.put_object().bucket("box").key("b.txt").body(ByteStream::from_static(b"s3")).send().await.unwrap();
    assert_eq!(d.put("/box/b.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "b.txt"), kept(&[("1", 0), ("2", 2), ("3", 7)]));

    assert_eq!(d.put("/box/signed.txt", "").await, StatusCode::CREATED);
    let file = k.node_at("signed.txt").unwrap().id;
    let empty = k.node(file).unwrap().head.unwrap();
    k.signatures().sign_version(file, empty, &amqhora::SigningKey::from_bytes(&[7; 32]), "Tester").unwrap();
    assert_eq!(d.put("/box/signed.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "signed.txt"), kept(&[("1", 0), ("2", 7)]));

    c.put_object().bucket("box").key("s3.txt").body(ByteStream::from_static(b"")).send().await.unwrap();
    assert_eq!(d.put("/box/s3.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(versions(&s, "s3.txt"), kept(&[("1", 0), ("2", 7)]));
}

// In an encrypted bucket the empty version goes to the trash as well.
#[tokio::test]
async fn in_an_encrypted_bucket() {
    let (_s, c, d) = start(|c| {
        c.passwords.insert("box".into(), "correct horse".into());
    })
    .await;
    assert_eq!(d.put("/box/a.txt", "").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/a.txt", "content").await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/a.txt").await, "content");
    assert_eq!(s3_versions(&c, "a.txt").await.len(), 1);
}
