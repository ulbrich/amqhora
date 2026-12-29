//! `/sync`: copies of a container on several computers, kept in step with
//! the bucket; what a client may not send; the state and its history.

mod common;

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use amqhora::{
    CheckOptions, Container, CreateOptions, FileOptions, Id, Kind, NodeOptions, OpenOptions, Sealing, SigningKey,
    VersionOptions,
};
use amqhorad::sync::{Prints, Want, build};
use common::*;
use reqwest::{Method, StatusCode};
use serde_json::{Value, json};

const PASSWORD: &str = "correct horse";

/// A client: an account and the copies it keeps in a folder.
struct Client {
    http: reqwest::Client,
    url: String,
    keys: (String, String),
    dir: tempfile::TempDir,
    password: Option<&'static str>,
}

struct Answer {
    status: StatusCode,
    etag: Option<String>,
    body: Vec<u8>,
}

impl Answer {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap_or_else(|_| panic!("{:?}", String::from_utf8_lossy(&self.body)))
    }

    /// The status and code of a refusal.
    fn refusal(&self) -> (u16, String) {
        (self.status.as_u16(), self.json()["code"].as_str().unwrap().to_string())
    }
}

fn gzip(bytes: &[u8]) -> Vec<u8> {
    use std::io::Write;
    let mut out = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    out.write_all(bytes).unwrap();
    out.finish().unwrap()
}

fn gunzip(bytes: &[u8]) -> Vec<u8> {
    use std::io::Read;
    let mut out = Vec::new();
    flate2::read::GzDecoder::new(bytes).read_to_end(&mut out).unwrap();
    out
}

impl Client {
    fn new(s: &Server, access: &str, secret: &str) -> Client {
        Client {
            http: reqwest::Client::new(),
            url: format!("{}/sync/", s.url()),
            keys: (access.into(), secret.into()),
            dir: tempfile::tempdir().unwrap(),
            password: None,
        }
    }

    fn admin(s: &Server) -> Client {
        Client::new(s, ACCESS_KEY, SECRET_KEY)
    }

    fn with_password(mut self) -> Client {
        self.password = Some(PASSWORD);
        self
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(format!("{name}.amqhora"))
    }

    fn open(&self, name: &str) -> Container {
        self.unlocked(&self.path(name))
    }

    fn unlocked(&self, path: &Path) -> Container {
        let c = Container::open(path, OpenOptions::new()).unwrap();
        if let Some(p) = self.password {
            c.encryption().unlock(p).unwrap();
        }
        c
    }

    async fn send(&self, method: Method, path: &str, body: Option<Vec<u8>>, headers: &[(&str, &str)]) -> Answer {
        let mut req = self
            .http
            .request(method, format!("{}{path}", self.url))
            .basic_auth(&self.keys.0, Some(&self.keys.1))
            .header("accept-encoding", "gzip");
        for (name, value) in headers {
            req = req.header(*name, *value);
        }
        if let Some(body) = body {
            req = req.body(body);
        }
        let res = req.send().await.unwrap();
        let text = |name: &str| res.headers().get(name).map(|v| v.to_str().unwrap().to_string());
        let (status, etag, packed) = (res.status(), text("etag"), text("content-encoding").is_some());
        let body = res.bytes().await.unwrap();
        Answer { status, etag, body: if packed { gunzip(&body) } else { body.to_vec() } }
    }

    async fn get(&self, path: &str) -> Answer {
        self.send(Method::GET, path, None, &[]).await
    }

    async fn push(&self, bucket: &str, pack: &Path) -> Answer {
        let body = gzip(&std::fs::read(pack).unwrap());
        self.send(Method::POST, bucket, Some(body), &[("content-encoding", "gzip")]).await
    }

    /// Makes the bucket from this client's copy.
    async fn put(&self, bucket: &str) -> Answer {
        let body = std::fs::read(self.path(bucket)).unwrap();
        self.send(Method::PUT, bucket, Some(body), &[]).await
    }

    /// The first sync.
    async fn clone_bucket(&self, bucket: &str) {
        let got = self.get(bucket).await;
        assert_eq!(got.status, StatusCode::OK);
        std::fs::write(self.path(bucket), &got.body).unwrap();
        assert_eq!(got.etag, Some(Prints::of(&self.open(bucket)).unwrap().etag()));
    }

    /// A pack of this copy with what `nodes` and `deleted` name.
    fn pack(&self, bucket: &str, nodes: BTreeSet<Id>, deleted: BTreeSet<Id>, contents: BTreeSet<[u8; 32]>) -> PathBuf {
        let to = self.dir.path().join(format!("pack-{}", uuid::Uuid::new_v4()));
        build(&self.path(bucket), &to, &Want::Some { nodes, deleted, contents }).unwrap();
        to
    }

    /// A pack with one node and all its contents.
    fn pack_of(&self, bucket: &str, node: Id) -> PathBuf {
        self.pack(bucket, [node].into(), BTreeSet::new(), BTreeSet::new())
    }

    /// One sync: fetches and merges what differs, then sends what still
    /// does. The first try claims that the server has every content.
    async fn sync(&self, bucket: &str) -> Answer {
        let state = self.get(&format!("{bucket}/state")).await.json();
        let c = self.open(bucket);
        let mine = Prints::of(&c).unwrap();
        let (nodes, deleted) = parsed(&state);
        let lacks: Vec<String> = nodes
            .iter()
            .filter(|(id, p)| mine.nodes.get(id).map(hex::encode).as_ref() != Some(p) && !mine.deleted.contains(id))
            .map(|(id, _)| id.to_string())
            .collect();
        let gone: Vec<String> = deleted.difference(&mine.deleted).map(|id| id.to_string()).collect();
        if !lacks.is_empty() || !gone.is_empty() || state["container"] != json!(hex::encode(mine.container)) {
            let have: Vec<String> = contents(&self.path(bucket)).iter().map(hex::encode).collect();
            let asked = json!({ "nodes": lacks, "deleted": gone, "contents": have }).to_string();
            let got = self.send(Method::POST, &format!("{bucket}/fetch"), Some(asked.into()), &[]).await;
            assert_eq!(got.status, StatusCode::OK);
            let to = self.dir.path().join("fetched");
            std::fs::write(&to, &got.body).unwrap();
            c.merge(&Container::open(&to, OpenOptions::new()).unwrap()).unwrap();
        }
        let mine = Prints::of(&c).unwrap();
        drop(c);
        let send: BTreeSet<Id> = mine
            .nodes
            .iter()
            .filter(|(id, p)| nodes.iter().all(|(i, q)| i != *id || *q != hex::encode(p)))
            .map(|(id, _)| *id)
            .collect();
        let gone: BTreeSet<Id> = mine.deleted.difference(&deleted).copied().collect();
        let mut have = contents(&self.path(bucket));
        let sent = self.push(bucket, &self.pack(bucket, send.clone(), gone.clone(), have.clone())).await;
        if sent.status != StatusCode::CONFLICT {
            return sent;
        }
        assert_eq!(sent.refusal().1, "MISSING_CONTENT");
        for hash in sent.json()["ids"].as_array().unwrap() {
            let hash: [u8; 32] = hex::decode(hash.as_str().unwrap()).unwrap().try_into().unwrap();
            assert!(have.remove(&hash));
        }
        self.push(bucket, &self.pack(bucket, send, gone, have)).await
    }
}

fn parsed(state: &Value) -> (Vec<(Id, String)>, BTreeSet<Id>) {
    let id = |s: &str| Id::parse(s).unwrap();
    let nodes = state["nodes"].as_object().unwrap().iter();
    (
        nodes.map(|(k, v)| (id(k), v.as_str().unwrap().to_string())).collect(),
        state["deleted"].as_array().unwrap().iter().map(|v| id(v.as_str().unwrap())).collect(),
    )
}

fn contents(path: &Path) -> BTreeSet<[u8; 32]> {
    let conn = rusqlite::Connection::open(path).unwrap();
    let mut stmt = conn.prepare("SELECT hash FROM blobs").unwrap();
    stmt.query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
}

fn written(by: &str) -> VersionOptions<'static> {
    VersionOptions::new().media_type("text/plain").author(by)
}

fn file(c: &Container, parent: Id, name: &str, text: &str) -> Id {
    c.create_file(parent, name, FileOptions::new().content(text.as_bytes()).version(written("Jane"))).unwrap()
}

/// A container with a folder and two files that keep every version, made as
/// the bucket `docs` by the admin; the files' IDs.
async fn setup(s: &Server) -> (Client, Id, Id) {
    let admin = Client::admin(s);
    let c = Container::create(admin.path("docs"), CreateOptions::new()).unwrap();
    let folder = c.create_folder(Id::ROOT, "Reports").unwrap();
    let (a, b) = (file(&c, folder, "a.txt", "alpha"), file(&c, Id::ROOT, "b.txt", "beta"));
    for f in [a, b] {
        c.set_keep_copies(f, None).unwrap();
    }
    c.close().unwrap();
    assert_eq!(admin.put("docs").await.status, StatusCode::CREATED);
    (admin, a, b)
}

fn account(access: &str) -> amqhorad::Account {
    amqhorad::Account {
        access_key: access.into(),
        secret_key: format!("{access}-secret"),
        buckets: vec!["docs".into()],
        read_only: false,
        author: None,
        may_purge: false,
    }
}

async fn start(accounts: Vec<amqhorad::Account>) -> Server {
    Server::start_with(|c| {
        c.sync = true;
        c.accounts = accounts;
    })
    .await
}

#[tokio::test]
async fn off_by_default() {
    let s = Server::start().await;
    s.client().create_bucket().bucket("docs").send().await.unwrap();
    let c = Client::admin(&s);
    for path in ["", "docs", "docs/state"] {
        assert_eq!(c.get(path).await.status, StatusCode::NOT_FOUND, "{path}");
    }
    assert_eq!(code(s.client().create_bucket().bucket("sync").send().await), "NotFound", "the prefix never reaches S3");
}

#[tokio::test]
async fn two_computers() {
    let s = start(vec![]).await;
    let (one, a, b) = setup(&s).await;
    let two = Client::admin(&s);
    two.clone_bucket("docs").await;
    // each changes something else, and both the same file
    let c = one.open("docs");
    c.write(a, &b"alpha, one"[..], written("One")).unwrap();
    c.rename(b, "renamed.txt").unwrap();
    drop(c);
    let c = two.open("docs");
    c.write(a, &b"alpha, two"[..], written("Two")).unwrap();
    let new = file(&c, Id::ROOT, "new.txt", "gamma");
    drop(c);
    let sent = one.sync("docs").await.json();
    assert_eq!(sent["conflicts"], json!([]));
    let sent = two.sync("docs").await;
    assert_eq!(sent.status, StatusCode::OK);
    // the merge cannot see that two knows the server's version already
    assert_eq!(sent.json()["conflicts"], json!([{ "kind": "branch", "id": a.to_string() }]));
    one.sync("docs").await;
    let (x, y) = (one.open("docs"), two.open("docs"));
    let etag = Prints::of(&x).unwrap().etag();
    assert_eq!(etag, Prints::of(&y).unwrap().etag());
    assert_eq!(one.get("docs/state").await.etag, Some(etag));
    assert_eq!(x.read(new).unwrap().as_deref(), Some(&b"gamma"[..]));
    assert_eq!(y.path_of(b).unwrap(), "renamed.txt");
    let authors: BTreeSet<_> = x.versions(a).unwrap().into_iter().filter_map(|v| v.created_by).collect();
    assert_eq!(authors, ["Jane", "One", "Two"].map(String::from).into(), "both changes stay");
    // and the other endpoints serve what was synced
    let got = s.client().get_object().bucket("docs").key("new.txt").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"gamma");
}

fn sealed(by: &str) -> VersionOptions<'static> {
    written(by).sealing(Sealing::Sealed)
}

fn sealed_file(c: &Container, name: &str, text: &str) -> Id {
    let options = FileOptions::new().sealed_name(true).content(text.as_bytes()).version(sealed("Jane"));
    c.create_file(Id::ROOT, name, options).unwrap()
}

#[tokio::test]
async fn an_encrypted_bucket() {
    let s = Server::start_with(|c| {
        c.sync = true;
        c.passwords.insert("docs".into(), PASSWORD.into());
        c.accounts = vec![amqhorad::Account { author: Some("Jane".into()), ..account("jane") }];
    })
    .await;
    let one = Client::admin(&s).with_password();
    let c = Container::create(one.path("docs"), CreateOptions::new()).unwrap();
    c.encryption().add_password(PASSWORD, "").unwrap();
    let a = sealed_file(&c, "secret.txt", "hidden words");
    drop(c);
    std::fs::copy(one.path("docs"), one.path("other")).unwrap();
    assert_eq!(one.put("other").await.refusal(), (422, "LOCKED".into()), "the server has no password for it");
    assert_eq!(one.put("docs").await.status, StatusCode::CREATED);
    assert_eq!(one.get("").await.json()["buckets"][0]["encrypted"], json!(true));

    let two = Client::new(&s, "jane", "jane-secret").with_password();
    two.clone_bucket("docs").await;
    let c = two.open("docs");
    c.write(a, &b"more hidden words"[..], sealed("Jane")).unwrap();
    sealed_file(&c, "another.txt", "also hidden");
    drop(c);
    assert_eq!(two.sync("docs").await.status, StatusCode::OK);
    one.sync("docs").await;
    assert_eq!(one.open("docs").read(a).unwrap().as_deref(), Some(&b"more hidden words"[..]));

    // someone else's name is found in a sealed author too
    let c = two.open("docs");
    let v = c.write(a, &b"x"[..], sealed("John")).unwrap();
    drop(c);
    let sent = two.push("docs", &two.pack_of("docs", a)).await;
    assert_eq!((sent.refusal(), &sent.json()["ids"]), ((403, "AUTHOR".into()), &json!([v.to_string()])));

    // nothing comes in plain: a name, a content, an author
    one.sync("docs").await;
    let c = one.open("docs");
    let plain = file(&c, Id::ROOT, "plain.txt", "open words");
    let renamed = c.create_folder_with(Id::ROOT, "Folder", NodeOptions::new().sealed_name(true)).unwrap();
    drop(c);
    let sent = one.push("docs", &one.pack_of("docs", plain)).await;
    assert_eq!(sent.refusal(), (403, "PLAIN".into()));
    assert_eq!(one.push("docs", &one.pack_of("docs", renamed)).await.status, StatusCode::OK);
    // nor does another key
    let c = one.open("docs");
    let key = c.encryption().add_password("another", "").unwrap();
    drop(c);
    let sent = one.push("docs", &one.pack_of("docs", renamed)).await;
    assert_eq!((sent.refusal(), &sent.json()["ids"]), ((403, "KEYS".into()), &json!([key.to_string()])));
}

#[tokio::test]
async fn rights() {
    let s = start(vec![
        amqhorad::Account { author: Some("Jane".into()), ..account("jane") },
        amqhorad::Account { read_only: true, ..account("viewer") },
        amqhorad::Account { buckets: vec!["other".into()], ..account("stranger") },
    ])
    .await;
    let (_, a, _) = setup(&s).await;
    let list = Client::new(&s, "jane", "jane-secret").get("").await.json();
    assert_eq!((&list["protocol"], &list["author"]), (&json!(1), &json!("Jane")));
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
    assert!(list["time"].as_u64().unwrap().abs_diff(now) < 60_000);
    let b = &list["buckets"][0];
    assert_eq!((&b["name"], &b["write"], &b["purge"]), (&json!("docs"), &json!(true), &json!(false)));
    assert_eq!(Client::admin(&s).get("").await.json()["buckets"][0]["purge"], json!(true));

    let nobody = Client::new(&s, "jane", "wrong").get("docs/state").await;
    assert_eq!(nobody.refusal(), (401, "UNAUTHORIZED".into()));
    let stranger = Client::new(&s, "stranger", "stranger-secret");
    assert_eq!(stranger.get("").await.json()["buckets"], json!([]));
    for path in ["docs", "docs/state", "missing"] {
        assert_eq!(stranger.get(path).await.refusal(), (404, "NO_SUCH_BUCKET".into()), "{path}");
    }
    let viewer = Client::new(&s, "viewer", "viewer-secret");
    viewer.clone_bucket("docs").await;
    let asked = json!({ "nodes": [a.to_string()] }).to_string();
    let got = viewer.send(Method::POST, "docs/fetch", Some(asked.into()), &[]).await;
    assert_eq!(got.status, StatusCode::OK, "asking for a pack only reads");
    assert_eq!(viewer.push("docs", &viewer.pack_of("docs", a)).await.refusal(), (403, "READ_ONLY".into()));
    assert_eq!(viewer.put("docs").await.refusal(), (403, "READ_ONLY".into()));

    // Jane may write her own name only, and pass on what the server has
    let jane = Client::new(&s, "jane", "jane-secret");
    jane.clone_bucket("docs").await;
    let c = jane.open("docs");
    c.write(a, &b"mine"[..], written("Jane")).unwrap();
    drop(c);
    assert_eq!(jane.sync("docs").await.status, StatusCode::OK);
    let before = jane.get("docs/state").await.etag;
    let c = jane.open("docs");
    let v = c.write(a, &b"forged"[..], written("John")).unwrap();
    drop(c);
    let sent = jane.push("docs", &jane.pack_of("docs", a)).await;
    assert_eq!((sent.refusal(), &sent.json()["ids"]), ((403, "AUTHOR".into()), &json!([v.to_string()])));
    assert_eq!(jane.get("docs/state").await.etag, before, "a refused pack changes nothing");
}

#[tokio::test]
async fn nothing_is_deleted_for_good_without_the_right() {
    let s = start(vec![account("jane")]).await;
    let (admin, a, b) = setup(&s).await;
    let jane = Client::new(&s, "jane", "jane-secret");
    jane.clone_bucket("docs").await;
    let c = jane.open("docs");
    let first = c.versions(a).unwrap()[0].id;
    c.write(a, &b"second"[..], written("Jane")).unwrap();
    drop(c);
    jane.sync("docs").await;
    // the trash is no deletion for good, for files and for versions
    let c = jane.open("docs");
    c.trash().delete_version(a, first).unwrap();
    c.trash().delete(b).unwrap();
    drop(c);
    assert_eq!(jane.sync("docs").await.status, StatusCode::OK);
    std::fs::copy(jane.path("docs"), jane.path("before")).unwrap();
    // purging the file, and keeping fewer versions
    jane.open("docs").trash().purge(b).unwrap();
    let sent = jane.sync("docs").await;
    assert_eq!((sent.refusal(), &sent.json()["ids"]), ((403, "PURGE".into()), &json!([b.to_string()])));
    std::fs::copy(jane.path("before"), jane.path("docs")).unwrap();
    jane.open("docs").set_keep_copies(a, Some(0)).unwrap();
    assert_eq!(jane.push("docs", &jane.pack_of("docs", a)).await.refusal(), (403, "PURGE".into()));
    // the admin may
    admin.sync("docs").await;
    admin.open("docs").trash().purge(b).unwrap();
    assert_eq!(admin.sync("docs").await.status, StatusCode::OK);
    let (_, deleted) = parsed(&admin.get("docs/state").await.json());
    assert_eq!(deleted, [b].into());
    // a copy that still has it loses it
    std::fs::copy(jane.path("before"), jane.path("docs")).unwrap();
    assert_eq!(jane.sync("docs").await.status, StatusCode::OK);
    assert!(jane.open("docs").node(b).is_err());
}

#[tokio::test]
async fn a_limited_file_drops_old_versions() {
    let s = start(vec![amqhorad::Account { author: Some("Jane".into()), ..account("jane") }]).await;
    let (admin, _, _) = setup(&s).await;
    let c = admin.open("docs");
    let f = file(&c, Id::ROOT, "log.txt", "1");
    c.set_keep_copies(f, Some(1)).unwrap();
    drop(c);
    admin.sync("docs").await;
    let jane = Client::new(&s, "jane", "jane-secret");
    jane.clone_bucket("docs").await;
    let c = jane.open("docs");
    for n in 2..6 {
        c.write(f, format!("{n}").as_bytes(), written("Jane")).unwrap();
    }
    drop(c);
    assert_eq!(jane.sync("docs").await.status, StatusCode::OK, "pruning is no deletion for good");
    admin.sync("docs").await;
    let c = admin.open("docs");
    assert_eq!((c.versions(f).unwrap().len(), c.read(f).unwrap()), (2, Some(b"5".to_vec())));
}

#[tokio::test]
async fn damaged_and_foreign_packs() {
    let s = start(vec![]).await;
    let (one, a, _) = setup(&s).await;
    let before = one.get("docs/state").await.etag;
    let c = one.open("docs");
    c.write(a, &b"new words"[..], written("Jane")).unwrap();
    drop(c);
    // a content that is not what its hash says
    let pack = one.pack_of("docs", a);
    let conn = rusqlite::Connection::open(&pack).unwrap();
    let hash: Vec<u8> = conn
        .query_row("SELECT blob_hash FROM blob_chunks WHERE data = CAST('new words' AS BLOB)", [], |r| r.get(0))
        .unwrap();
    conn.execute("UPDATE blob_chunks SET data = CAST('bad words' AS BLOB) WHERE blob_hash = ?", [&hash]).unwrap();
    drop(conn);
    let sent = one.push("docs", &pack).await;
    assert_eq!((sent.refusal(), &sent.json()["ids"]), ((422, "CORRUPT".into()), &json!([hex::encode(&hash)])));
    // one that is missing here and there
    let sent = one.push("docs", &one.pack("docs", [a].into(), BTreeSet::new(), contents(&one.path("docs")))).await;
    assert_eq!((sent.refusal(), &sent.json()["ids"]), ((409, "MISSING_CONTENT".into()), &json!([hex::encode(&hash)])));
    // another container, no container, a schema with something in it
    let other = Container::create(one.path("other"), CreateOptions::new()).unwrap();
    let x = file(&other, Id::ROOT, "x.txt", "x");
    drop(other);
    assert_eq!(one.push("docs", &one.pack_of("other", x)).await.refusal(), (422, "OTHER_CONTAINER".into()));
    let junk = one.dir.path().join("junk");
    std::fs::write(&junk, b"no container at all").unwrap();
    assert_eq!(one.push("docs", &junk).await.refusal(), (422, "NOT_A_CONTAINER".into()));
    let pack = one.pack_of("docs", a);
    rusqlite::Connection::open(&pack)
        .unwrap()
        .execute_batch("CREATE TRIGGER evil AFTER DELETE ON blobs BEGIN DELETE FROM nodes; END")
        .unwrap();
    assert_eq!(one.push("docs", &pack).await.refusal(), (422, "NOT_A_CONTAINER".into()));
    let sent = one.send(Method::POST, "docs", Some(b"not gzip".to_vec()), &[("content-encoding", "gzip")]).await;
    assert_eq!(sent.refusal(), (400, "BAD_REQUEST".into()));
    let sent = one.send(Method::POST, "docs", Some(Vec::new()), &[("content-encoding", "br")]).await;
    assert_eq!(sent.refusal(), (415, "ENCODING".into()));
    let sent = one.send(Method::POST, "docs/fetch", Some(b"{\"nodes\": [\"x\"]}".to_vec()), &[]).await;
    assert_eq!(sent.refusal(), (400, "BAD_REQUEST".into()));
    assert_eq!(one.get("docs/state").await.etag, before, "nothing of all that came in");
    // the same pack twice
    let pack = one.pack_of("docs", a);
    let first = one.push("docs", &pack).await.json();
    assert_ne!(first["state"].as_str(), before.as_deref());
    assert_eq!(one.push("docs", &pack).await.json(), first);
}

#[tokio::test]
async fn limits_and_other_websites() {
    let s = Server::start_with(|c| {
        c.sync = true;
        c.sync_limits.max_pack = 300 << 10;
    })
    .await;
    let (one, a, _) = setup(&s).await;
    let c = one.open("docs");
    c.write(a, &vec![0u8; 1 << 20][..], written("Jane")).unwrap();
    drop(c);
    let pack = std::fs::read(one.pack_of("docs", a)).unwrap();
    assert!(gzip(&pack).len() < 300 << 10, "small only while it is compressed");
    let sent = one.send(Method::POST, "docs", Some(gzip(&pack)), &[("content-encoding", "gzip")]).await;
    assert_eq!(sent.refusal(), (413, "TOO_LARGE".into()));
    let page = [("origin", "https://elsewhere.example")];
    assert_eq!(one.send(Method::POST, "docs", Some(Vec::new()), &page).await.status, StatusCode::FORBIDDEN);
    assert_eq!(one.send(Method::DELETE, "docs", None, &[]).await.refusal(), (405, "METHOD".into()));
    assert_eq!(one.get("docs/else").await.refusal(), (404, "NOT_FOUND".into()));
}

#[tokio::test]
async fn making_a_bucket() {
    let s =
        start(vec![amqhorad::Account { author: Some("Jo".into()), buckets: vec!["*".into()], ..account("jo") }]).await;
    let (one, a, _) = setup(&s).await;
    assert_eq!(one.put("docs").await.refusal(), (409, "EXISTS".into()));
    std::fs::copy(one.path("docs"), one.path("again")).unwrap();
    assert_eq!(one.put("again").await.refusal(), (409, "EXISTS".into()), "the same container under another name");
    let fresh = |name: &str| {
        let c = Container::create(one.path(name), CreateOptions::new()).unwrap();
        c.open_app_connection()
            .unwrap()
            .execute_batch("CREATE TABLE x_own (secret TEXT); INSERT INTO x_own VALUES ('app words')")
            .unwrap();
        file(&c, Id::ROOT, "x.txt", "x");
    };
    fresh("Bad_Name");
    assert_eq!(one.put("Bad_Name").await.refusal(), (400, "INVALID_NAME".into()));
    let jo = Client::new(&s, "jo", "jo-secret");
    fresh("new-one");
    std::fs::copy(one.path("new-one"), jo.path("new-one")).unwrap();
    assert_eq!(jo.put("new-one").await.refusal(), (403, "AUTHOR".into()));
    assert_eq!(one.put("new-one").await.status, StatusCode::CREATED);
    let got = one.get("new-one").await.body;
    assert!(!got.windows(9).any(|w| w == b"app words"), "no trace of the app's tables");
    // nor of the server's own, once it has some
    s.client().put_object().bucket("docs").key("deep/er/c.txt").body(b"c".to_vec().into()).send().await.unwrap();
    let copy = one.get("docs").await;
    std::fs::write(one.path("docs"), &copy.body).unwrap();
    let conn = rusqlite::Connection::open(one.path("docs")).unwrap();
    let own = "SELECT (SELECT count(*) FROM sqlite_schema WHERE name LIKE 'x\\_%' ESCAPE '\\') \
               + (SELECT count(*) FROM extension_tables) \
               + (SELECT count(*) FROM node_properties WHERE key = 'amqhorad.implicit')";
    assert_eq!(conn.query_row(own, [], |r| r.get::<_, i64>(0)).unwrap(), 0);
    let c = one.open("docs");
    assert_eq!(c.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
    assert_eq!(c.read(a).unwrap().as_deref(), Some(&b"alpha"[..]));
    assert_eq!(std::fs::read_dir(s.data().join(".amqhorad/sync")).unwrap().count(), 0, "no temporary files stay");
}

#[tokio::test]
async fn the_state_and_what_changed_since() {
    let s = start(vec![]).await;
    let (one, a, b) = setup(&s).await;
    let first = one.get("docs/state").await;
    let etag = first.etag.clone().unwrap();
    assert!(first.json().get("since").is_none());
    let same = [("if-none-match", etag.as_str())];
    assert_eq!(one.send(Method::GET, "docs/state", None, &same).await.status, StatusCode::NOT_MODIFIED);
    // with a wait the 304 comes when it is over
    let started = Instant::now();
    assert_eq!(one.send(Method::GET, "docs/state?wait=1", None, &same).await.status, StatusCode::NOT_MODIFIED);
    assert!(started.elapsed() >= Duration::from_secs(1));
    assert_eq!(one.get("docs/state?wait=soon").await.refusal(), (400, "BAD_REQUEST".into()));
    // or the state, once anyone changes something: S3 here
    let started = Instant::now();
    let since = format!("docs/state?wait=30&since={}", etag.trim_matches('"'));
    let (changed, _) = tokio::join!(one.send(Method::GET, &since, None, &same), async {
        tokio::time::sleep(Duration::from_millis(300)).await;
        s.client().put_object().bucket("docs").key("b.txt").body(b"by S3".to_vec().into()).send().await.unwrap();
    });
    assert!(started.elapsed() < Duration::from_secs(10));
    let state = changed.json();
    assert_eq!(state["since"], json!(etag));
    assert_eq!(parsed(&state).0.iter().map(|(id, _)| *id).collect::<Vec<_>>(), [b]);
    // a deletion for good, told as such
    one.sync("docs").await;
    let before = one.get("docs/state").await.etag.unwrap();
    one.open("docs").trash().purge(a).unwrap();
    one.sync("docs").await;
    let state = one.get(&format!("docs/state?since={}", before.trim_matches('"'))).await.json();
    assert_eq!(parsed(&state), (vec![], [a].into()));
    // unknown after a restart: the whole state
    let restarted = s.another_with(|c| c.sync = true).await;
    let again = Client::admin(&restarted);
    let state = again.get(&format!("docs/state?since={}", before.trim_matches('"'))).await;
    assert!(state.json().get("since").is_none());
    assert_eq!(state.etag, one.get("docs/state").await.etag, "the ETag is the same after a restart");
}

#[tokio::test]
async fn a_waiting_request_does_not_hold_up_the_stop() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = amqhorad::Config::new(dir.path());
    config.sync = true;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
    let served = tokio::spawn(amqhorad::serve(listener, amqhorad::app(config).unwrap(), async {
        let _ = stopped.await;
    }));
    let c = Container::create(dir.path().join("docs.amqhora"), CreateOptions::new()).unwrap();
    drop(c);
    let http = reqwest::Client::new();
    let etag = http.get(format!("{url}/sync/docs/state")).send().await.unwrap().headers()["etag"].clone();
    let waiting = tokio::spawn(http.get(format!("{url}/sync/docs/state?wait=40")).header("if-none-match", etag).send());
    tokio::time::sleep(Duration::from_millis(400)).await;
    stop.send(()).unwrap();
    let res = tokio::time::timeout(Duration::from_secs(10), waiting).await.unwrap().unwrap().unwrap();
    assert_eq!(res.status(), StatusCode::NOT_MODIFIED);
    drop((res, http));
    tokio::time::timeout(Duration::from_secs(10), served).await.unwrap().unwrap().unwrap();
}

#[tokio::test]
async fn webdav_locks() {
    let s = start(vec![]).await;
    let (one, a, b) = setup(&s).await;
    let lock = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#;
    let locked = one
        .http
        .request(Method::from_bytes(b"LOCK").unwrap(), format!("{}/dav/docs/Reports/a.txt", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .body(lock)
        .send()
        .await
        .unwrap();
    assert_eq!(locked.status(), StatusCode::OK);
    let c = one.open("docs");
    c.write(a, &b"new"[..], written("Jane")).unwrap();
    c.write(b, &b"new"[..], written("Jane")).unwrap();
    let folder = c.node(a).unwrap().parent.unwrap();
    drop(c);
    let sent = one.push("docs", &one.pack_of("docs", a)).await;
    assert_eq!((sent.refusal(), &sent.json()["ids"]), ((423, "LOCKED_BY_WEBDAV".into()), &json!([a.to_string()])));
    assert_eq!(one.push("docs", &one.pack_of("docs", b)).await.status, StatusCode::OK);
    // the folder above it cannot move away either
    one.open("docs").rename(folder, "Elsewhere").unwrap();
    assert_eq!(one.push("docs", &one.pack_of("docs", folder)).await.refusal(), (423, "LOCKED_BY_WEBDAV".into()));
}

/// The arrays of the README, "Fingerprints", written out by hand.
#[test]
fn fingerprints_as_documented() {
    use sha2::{Digest, Sha256};
    let print = |v: &Value| hex::encode(&Sha256::digest(v.to_string().as_bytes())[..16]);
    let dir = tempfile::tempdir().unwrap();
    let c = Container::create(dir.path().join("c.amqhora"), CreateOptions::new()).unwrap();
    let f = file(&c, Id::ROOT, "ä \"b\".txt", "text");
    c.node_properties().set(f, "note", "line\none").unwrap();
    c.properties().set("k", "v").unwrap();
    let (n, v) = (c.node(f).unwrap(), c.versions(f).unwrap().remove(0));
    let sig = c.signatures().sign_version(f, v.id, &SigningKey::from_bytes(&[7; 32]), "Jane").unwrap();
    c.previews().set(f, b"\x89PNG\r\n\x1a\nimage", 64).unwrap();
    let conn = c.open_app_connection().unwrap();
    let at: i64 = conn.query_row("SELECT created_at FROM previews", [], |r| r.get(0)).unwrap();
    let (keep, changes, changed): (i64, i64, i64) = conn
        .query_row("SELECT keep_copies, change_count, changed_at FROM nodes WHERE type = 'file'", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .unwrap();
    let hash = hex::encode(Sha256::digest(b"text"));
    let node = json!([
        [
            f.hex(),
            Id::ROOT.hex(),
            "file",
            "ä \"b\".txt",
            null,
            v.id.hex(),
            keep,
            1,
            1,
            changes,
            n.created_at,
            n.updated_at,
            changed,
            null
        ],
        [[v.id.hex(), null, "1", hash, null]],
        [],
        [["note", "line\none"]],
        [sig.hex()],
        [[64, "image/png", null, 13, at]],
    ]);
    let prints = Prints::of(&c).unwrap();
    assert_eq!(hex::encode(prints.nodes[&f]), print(&node));
    assert_eq!(hex::encode(prints.container), print(&json!([[["k", "v"]], [], []])));
}

struct Rng(u64);

impl Rng {
    fn n(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
}

/// `n` random changes; refused ones (a taken name, a cycle) are part of it.
fn edit(c: &Container, r: &mut Rng, n: usize, encrypted: bool) {
    for _ in 0..n {
        let (mut folders, mut files, mut i) = (vec![Id::ROOT], vec![], 0);
        while i < folders.len() {
            for k in c.children(folders[i]).unwrap() {
                if k.kind == Kind::File { files.push(k.id) } else { folders.push(k.id) }
            }
            i += 1;
        }
        let folder = folders[r.n(folders.len())];
        let (name, text) = (format!("n{}", r.n(12)), format!("text {}", r.n(40)));
        let version = || if encrypted { sealed("Jane") } else { written("Jane").sealing(Sealing::Plain) };
        let any = (!files.is_empty()).then(|| files[r.n(files.len().max(1))]);
        match (r.n(15), any) {
            (0, _) => drop(c.create_folder_with(folder, &name, NodeOptions::new().sealed_name(encrypted))),
            (1 | 2, _) | (_, None) => {
                let keep = [None, Some(0), Some(2)][r.n(3)];
                let options = FileOptions::new().sealed_name(encrypted).content(text.as_bytes()).version(version());
                if let Ok(id) = c.create_file(folder, &name, options) {
                    c.set_keep_copies(id, keep).unwrap();
                }
            }
            (3..=5, Some(f)) => drop(c.write(f, text.as_bytes(), version())),
            (6, Some(f)) => drop(c.rename(f, &name)),
            (7, Some(f)) => drop(c.move_node(f, folder)),
            (8, Some(f)) => drop(c.node_properties().set(f, &format!("k{}", r.n(3)), &text)),
            (9, Some(f)) => drop(c.trash().delete(f)),
            (10, _) if folder != Id::ROOT => drop(if r.n(2) == 0 {
                c.trash().delete(folder)
            } else {
                c.move_node(folder, folders[r.n(folders.len())])
            }),
            (11, Some(f)) if r.n(3) == 0 => drop(c.trash().purge(f)),
            (12, Some(f)) => {
                if let Some(head) = c.node(f).unwrap().head {
                    drop(c.signatures().sign_version(f, head, &SigningKey::from_bytes(&[r.n(3) as u8; 32]), "Jane"));
                }
            }
            (13, Some(f)) => {
                let image = [&b"\x89PNG\r\n\x1a\n"[..], text.as_bytes()].concat();
                drop(c.previews().set(f, &image, [64, 256][r.n(2)]));
            }
            (14, _) => drop(c.properties().set(&format!("k{}", r.n(3)), &text)),
            _ => {}
        }
    }
}

/// Random histories on three computers and, beside them, in the bucket's
/// own file: in the end all four are the same. `AMQHORAD_SYNC_RUNS` sets how
/// many, `AMQHORAD_SYNC_SEED` where they begin.
#[tokio::test(flavor = "multi_thread")]
async fn random_histories_converge() {
    let number = |name: &str, or: u64| std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(or);
    let first = number("AMQHORAD_SYNC_SEED", 0);
    let runs = (first..first + number("AMQHORAD_SYNC_RUNS", 8)).map(|seed| tokio::spawn(history(seed)));
    let mut conflicts = 0;
    for run in futures::future::join_all(runs).await {
        conflicts += run.unwrap();
    }
    assert!(conflicts > 0, "no history had a conflict");
}

async fn history(seed: u64) -> usize {
    let mut r = Rng((seed + 1).wrapping_mul(0x9E37_79B9_7F4A_7C15));
    let encrypted = seed.is_multiple_of(4);
    let s = Server::start_with(|c| {
        c.sync = true;
        if encrypted {
            c.passwords.insert("docs".into(), PASSWORD.into());
        }
    })
    .await;
    let client = || if encrypted { Client::admin(&s).with_password() } else { Client::admin(&s) };
    let clients = [client(), client(), client()];
    let c = Container::create(clients[0].path("docs"), CreateOptions::new()).unwrap();
    if encrypted {
        c.encryption().add_password(PASSWORD, "").unwrap();
    }
    edit(&c, &mut r, 40, encrypted);
    drop(c);
    let made = clients[0].put("docs").await;
    assert_eq!(made.status, StatusCode::CREATED, "seed {seed}: {}", String::from_utf8_lossy(&made.body));
    for c in &clients[1..] {
        c.clone_bucket("docs").await;
    }
    let mut conflicts = 0;
    for _ in 0..4 {
        for c in &clients {
            edit(&c.open("docs"), &mut r, 8, encrypted);
        }
        edit(&clients[0].unlocked(&s.data().join("docs.amqhora")), &mut r, 4, encrypted);
        // not everyone syncs every time
        for c in &clients {
            if r.n(3) > 0 {
                let sent = c.sync("docs").await;
                assert_eq!(sent.status, StatusCode::OK, "seed {seed}: {}", sent.json());
                conflicts += sent.json()["conflicts"].as_array().unwrap().len();
            }
        }
    }
    for _ in 0..3 {
        for c in &clients {
            assert_eq!(c.sync("docs").await.status, StatusCode::OK, "seed {seed}");
        }
    }
    let etag = clients[0].get("docs/state").await.etag.unwrap();
    let texts = |c: &Container| -> Vec<Option<Vec<u8>>> {
        let ids: Vec<Id> = Prints::of(c).unwrap().nodes.into_keys().collect();
        ids.into_iter().filter(|id| c.node(*id).unwrap().kind == Kind::File).map(|f| c.read(f).unwrap()).collect()
    };
    let there = texts(&clients[0].unlocked(&s.data().join("docs.amqhora")));
    for c in &clients {
        let c = c.open("docs");
        assert_eq!(Prints::of(&c).unwrap().etag(), etag, "seed {seed}");
        assert_eq!(c.maintenance().check(CheckOptions::new().content(true)).unwrap(), [], "seed {seed}");
        assert_eq!(texts(&c), there, "seed {seed}");
    }
    conflicts
}
