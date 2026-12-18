//! The files macOS writes next to what Finder copies to a WebDAV volume
//! (`._NAME`, `.DS_Store`, …): kept in memory for a short time per account,
//! never in the container, unless the server keeps them.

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

    async fn status(&self, method: &str, path: &str) -> StatusCode {
        self.req(method, path).send().await.unwrap().status()
    }

    async fn put(&self, path: &str, body: impl Into<reqwest::Body>) -> StatusCode {
        self.req("PUT", path).body(body).send().await.unwrap().status()
    }

    async fn get(&self, path: &str) -> (StatusCode, String) {
        let r = self.req("GET", path).send().await.unwrap();
        (r.status(), r.text().await.unwrap())
    }

    /// The names a PROPFIND of depth 1 lists, the folder itself included.
    async fn list(&self, path: &str) -> Vec<String> {
        let r = self.req("PROPFIND", path).header("Depth", "1").send().await.unwrap();
        assert_eq!(r.status(), 207, "PROPFIND {path}");
        let xml = r.text().await.unwrap();
        let mut out: Vec<String> =
            xml.split("<D:href>").skip(1).map(|s| s.split("</D:href>").next().unwrap().to_string()).collect();
        out.sort();
        out
    }

    async fn moved(&self, method: &str, from: &str, to: &str, overwrite: bool) -> StatusCode {
        self.req(method, from)
            .header("Destination", format!("{}{to}", self.base))
            .header("Overwrite", if overwrite { "T" } else { "F" })
            .send()
            .await
            .unwrap()
            .status()
    }
}

const LOCK: &str = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#;

/// The keys of an S3 listing of `box`.
async fn s3_keys(c: &aws_sdk_s3::Client) -> Vec<String> {
    let out = c.list_objects_v2().bucket("box").send().await.unwrap();
    out.contents().iter().map(|o| o.key().unwrap().to_string()).collect()
}

/// The keys S3 lists with a delete marker: what went to the trash.
async fn trashed(c: &aws_sdk_s3::Client) -> Vec<String> {
    let out = c.list_object_versions().bucket("box").send().await.unwrap();
    let mut keys: Vec<String> = out.delete_markers().iter().map(|m| m.key().unwrap().to_string()).collect();
    keys.sort();
    keys.dedup();
    keys
}

/// Whether the container of `box` holds `path`, as another program sees it.
fn stored(s: &Server, path: &str) -> bool {
    let c = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    c.node_at(path).is_ok()
}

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

fn window(seconds: u64) -> impl FnOnce(&mut amqhorad::Config) {
    move |c| c.macos_metadata.window = Duration::from_secs(seconds)
}

// What Finder does when it copies `a.pdf`: the file, then its AppleDouble
// file under a lock, read back at once; `.DS_Store` when it shows the
// folder. Both answer as files, are listed for the account that wrote them,
// and reach neither the container, S3, nor another account.
#[tokio::test]
async fn finder_files_stay_in_memory() {
    let (s, c, d) = start(window(1)).await;
    assert_eq!(d.put("/box/a.pdf", "%PDF").await, StatusCode::CREATED);
    assert_eq!(d.status("PROPFIND", "/box/._a.pdf").await, StatusCode::NOT_FOUND);
    let r = d.req("LOCK", "/box/._a.pdf").body(LOCK).send().await.unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    let token = r.headers()["lock-token"].to_str().unwrap().to_string();
    assert_eq!(d.put("/box/._a.pdf", "tags").await, StatusCode::LOCKED);
    let r = d.req("PUT", "/box/._a.pdf").header("If", format!("({token})")).body("tags").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED, "the lock made no file, as for any name");
    assert!(r.headers().contains_key("etag"));
    let r = d.req("UNLOCK", "/box/._a.pdf").header("Lock-Token", &token).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);
    assert_eq!(d.put("/box/.DS_Store", "view").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/.DS_Store", "view 2").await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/._a.pdf").await, (StatusCode::OK, "tags".into()));
    assert_eq!(d.get("/box/.DS_Store").await, (StatusCode::OK, "view 2".into()));
    let r = d.req("GET", "/box/._a.pdf").header("Range", "bytes=1-2").send().await.unwrap();
    assert_eq!((r.status(), r.text().await.unwrap()), (StatusCode::PARTIAL_CONTENT, "ag".into()));
    assert_eq!(d.status("PROPFIND", "/box/._a.pdf").await, StatusCode::MULTI_STATUS);
    assert_eq!(d.list("/box/").await, ["/dav/box/", "/dav/box/.DS_Store", "/dav/box/._a.pdf", "/dav/box/a.pdf"]);
    assert_eq!(s3_keys(&c).await, ["a.pdf"]);
    assert!(stored(&s, "a.pdf") && !stored(&s, "._a.pdf") && !stored(&s, ".DS_Store"));
    let other = Dav::with(&s, "other", "other-secret");
    assert_eq!(other.list("/box/").await, ["/dav/box/", "/dav/box/a.pdf"]);
    assert_eq!(other.get("/box/._a.pdf").await.0, StatusCode::NOT_FOUND);
    // no dead properties on them
    let patch = r#"<?xml version="1.0"?><D:propertyupdate xmlns:D="DAV:" xmlns:x="urn:x"><D:set><D:prop><x:a>1</x:a></D:prop></D:set></D:propertyupdate>"#;
    let r = d.req("PROPPATCH", "/box/._a.pdf").body(patch).send().await.unwrap();
    let st = r.status();
    let t = r.text().await.unwrap();
    assert!(t.contains("403"), "{st} {t}");
    // a DELETE removes one at once
    assert_eq!(d.status("DELETE", "/box/.DS_Store").await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/.DS_Store").await.0, StatusCode::NOT_FOUND);
    // after the window, gone
    tokio::time::sleep(Duration::from_millis(1100)).await;
    assert_eq!(d.get("/box/._a.pdf").await.0, StatusCode::NOT_FOUND);
    assert_eq!(d.list("/box/").await, ["/dav/box/", "/dav/box/a.pdf"]);
}

// Folders of housekeeping names (`.TemporaryItems`) are kept with what is
// in them, and the folder they are in must exist, as for any PUT.
#[tokio::test]
async fn housekeeping_folders() {
    let (s, c, d) = start(|_| {}).await;
    assert_eq!(d.status("MKCOL", "/box/.TemporaryItems").await, StatusCode::CREATED);
    assert_eq!(d.status("MKCOL", "/box/.TemporaryItems").await, StatusCode::METHOD_NOT_ALLOWED);
    assert_eq!(d.status("MKCOL", "/box/.TemporaryItems/folders.501").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/.TemporaryItems/folders.501/doc.rtf", "draft").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/.TemporaryItems/missing/doc.rtf", "x").await, StatusCode::CONFLICT);
    assert_eq!(d.put("/box/missing/._doc.rtf", "x").await, StatusCode::CONFLICT);
    assert_eq!(d.put("/box/.TemporaryItems", "x").await, StatusCode::CONFLICT, "a folder is there");
    assert_eq!(
        d.list("/box/.TemporaryItems/folders.501/").await,
        ["/dav/box/.TemporaryItems/folders.501/", "/dav/box/.TemporaryItems/folders.501/doc.rtf"]
    );
    assert_eq!(d.get("/box/.TemporaryItems/folders.501/doc.rtf").await.1, "draft");
    // an app's safe save: the new file moves out of it into place
    assert_eq!(
        d.moved("MOVE", "/box/.TemporaryItems/folders.501/doc.rtf", "/box/doc.rtf", false).await,
        StatusCode::CREATED
    );
    assert_eq!(s3_keys(&c).await, ["doc.rtf"]);
    assert!(!stored(&s, ".TemporaryItems"));
    // in a stored folder too, and they go with it
    assert_eq!(d.status("MKCOL", "/box/dir").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/dir/._f", "x").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/dir", "/box/moved", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/box/moved/._f").await.1, "x");
    assert_eq!(d.status("DELETE", "/box/moved").await, StatusCode::NO_CONTENT);
    assert_eq!(d.status("MKCOL", "/box/moved").await, StatusCode::CREATED);
    assert_eq!(d.get("/box/moved/._f").await.0, StatusCode::NOT_FOUND, "deleted with the folder");
    assert_eq!(d.status("DELETE", "/box/.TemporaryItems").await, StatusCode::NO_CONTENT);
    assert_eq!(d.status("PROPFIND", "/box/.TemporaryItems/folders.501").await, StatusCode::NOT_FOUND);
    assert!(d.list("/box/").await.iter().all(|n| !n.contains(".Temporary")));
}

// A file crosses between memory and the container: a kept one moved or
// copied to a normal name is stored as a new file, a stored one moved or
// copied to a housekeeping name goes into memory (a MOVE then moves it to
// the trash, as a DELETE does). A folder crosses neither way (403).
#[tokio::test]
async fn copies_and_moves_across() {
    let (s, c, d) = start(|_| {}).await;
    assert_eq!(d.put("/box/._x", "kept").await, StatusCode::CREATED);
    assert_eq!(d.moved("COPY", "/box/._x", "/box/._y", false).await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/._y", "/box/._z", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/box/._y").await.0, StatusCode::NOT_FOUND);
    assert_eq!(d.moved("COPY", "/box/._z", "/box/z.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/._x", "/box/x.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/box/._x").await.0, StatusCode::NOT_FOUND);
    assert_eq!(d.get("/box/._z").await.1, "kept");
    assert_eq!(s3_keys(&c).await, ["x.txt", "z.txt"]);
    let head = c.head_object().bucket("box").key("x.txt").send().await.unwrap();
    assert_eq!(head.content_type(), Some("text/plain"), "the type from the name, as for a PUT");
    // onto a stored file: it goes to the trash first, as for any MOVE
    assert_eq!(d.moved("MOVE", "/box/._z", "/box/x.txt", false).await, StatusCode::PRECONDITION_FAILED);
    assert_eq!(d.moved("MOVE", "/box/._z", "/box/x.txt", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/x.txt").await.1, "kept");
    // a stored file onto a housekeeping name
    d.put("/box/b.txt", "stored").await;
    assert_eq!(d.moved("COPY", "/box/b.txt", "/box/._b", false).await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/b.txt", "/box/.DS_Store", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/box/.DS_Store").await.1, "stored");
    assert_eq!(d.get("/box/._b").await.1, "stored");
    assert!(!stored(&s, "b.txt") && !stored(&s, ".DS_Store"));
    // onto one kept: replaced
    d.put("/box/c.txt", "third").await;
    assert_eq!(d.moved("COPY", "/box/c.txt", "/box/._b", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/._b").await.1, "third");
    // a source protected against deletion stays, and nothing is kept
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    ct.set_deletable(ct.node_at("c.txt").unwrap().id, false).unwrap();
    drop(ct);
    assert_eq!(d.moved("MOVE", "/box/c.txt", "/box/._c", false).await, StatusCode::FORBIDDEN);
    assert_eq!(d.get("/box/._c").await.0, StatusCode::NOT_FOUND);
    assert_eq!(d.get("/box/c.txt").await.1, "third");
    assert_eq!(trashed(&c).await, ["b.txt", "x.txt"], "b.txt, and the x.txt replaced");
    // folders stay where they are
    assert_eq!(d.status("MKCOL", "/box/.TemporaryItems").await, StatusCode::CREATED);
    assert_eq!(d.status("MKCOL", "/box/dir").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/.TemporaryItems", "/box/tmp", false).await, StatusCode::FORBIDDEN);
    assert_eq!(d.moved("COPY", "/box/.TemporaryItems", "/box/tmp", false).await, StatusCode::FORBIDDEN);
    assert_eq!(d.moved("MOVE", "/box/dir", "/box/.Trashes", false).await, StatusCode::FORBIDDEN);
    assert_eq!(d.moved("COPY", "/box/.TemporaryItems", "/newbucket/", false).await, StatusCode::FORBIDDEN);
    assert_eq!(d.moved("MOVE", "/box/.TemporaryItems", "/box/.Trashes", false).await, StatusCode::CREATED);
    assert_eq!(d.status("PROPFIND", "/box/.Trashes").await, StatusCode::MULTI_STATUS);
    assert_eq!(s3_keys(&c).await, ["c.txt", "dir/", "x.txt", "z.txt"]);
}

// With `keep`, they are files like any other.
#[tokio::test]
async fn keep_stores_them() {
    let (s, c, d) = start(|c| c.macos_metadata.keep = true).await;
    assert_eq!(d.put("/box/._a.pdf", "tags").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/.DS_Store", "view").await, StatusCode::CREATED);
    assert_eq!(s3_keys(&c).await, [".DS_Store", "._a.pdf"]);
    assert!(stored(&s, "._a.pdf"));
    // a name the format refuses stays refused
    assert_eq!(d.put("/box/Icon%0D", "").await, StatusCode::FORBIDDEN);
    let other = Dav::with(&s, "other", "other-secret");
    assert_eq!(other.get("/box/._a.pdf").await.1, "tags");
}

// One stored before, by `keep` or another program, stays a normal file:
// listed to everyone, written as a new version, deleted to the trash. So
// does one that S3 writes while a kept one has the name.
#[tokio::test]
async fn stored_ones_stay_files() {
    let (first, _, d) = start(|c| c.macos_metadata.keep = true).await;
    d.put("/box/._old", "from before").await;
    let s = first.another_with(|c| c.accounts.push(amqhorad::Account::full("other", "other-secret"))).await;
    let (c, d2) = (s.client(), Dav::new(&s));
    assert_eq!(d2.get("/box/._old").await.1, "from before");
    assert_eq!(d2.put("/box/._old", "again").await, StatusCode::NO_CONTENT);
    let versions = c.list_object_versions().bucket("box").send().await.unwrap();
    assert_eq!(versions.versions().len(), 2);
    let other = Dav::with(&s, "other", "other-secret");
    assert_eq!(other.list("/box/").await, ["/dav/box/", "/dav/box/._old"]);
    assert_eq!(d2.put("/box/._new", "kept").await, StatusCode::CREATED);
    c.put_object().bucket("box").key("._new").body(ByteStream::from_static(b"s3")).send().await.unwrap();
    assert_eq!(d2.get("/box/._new").await.1, "s3");
    assert_eq!(d2.list("/box/").await, ["/dav/box/", "/dav/box/._new", "/dav/box/._old"]);
    assert_eq!(d2.status("DELETE", "/box/._old").await, StatusCode::NO_CONTENT);
    assert_eq!(trashed(&c).await, ["._old"]);
    // `Icon\r`, which the format refuses, is kept like the others
    assert_eq!(d2.put("/box/Icon%0D", "").await, StatusCode::CREATED);
    assert_eq!(d2.status("PROPFIND", "/box/Icon%0D").await, StatusCode::MULTI_STATUS);
}

// An account holds a bounded number of files and bytes: past them the file
// written longest ago goes, and a file larger than all it may hold is
// refused (507), also when it grows past it by a partial write.
#[tokio::test]
async fn limits() {
    let (_s, _c, d) = start(|c| {
        c.macos_metadata.max_files = 2;
        c.macos_metadata.max_bytes = 10;
    })
    .await;
    for name in ["._1", "._2", "._3"] {
        assert_eq!(d.put(&format!("/box/{name}"), "abc").await, StatusCode::CREATED);
    }
    assert_eq!(d.get("/box/._1").await.0, StatusCode::NOT_FOUND);
    assert_eq!(d.get("/box/._3").await.1, "abc");
    assert_eq!(d.put("/box/._big", "0123456789x").await, StatusCode::INSUFFICIENT_STORAGE);
    assert_eq!(d.get("/box/._big").await.0, StatusCode::NOT_FOUND);
    let r = d.req("PUT", "/box/._3").header("Content-Range", "bytes 8-9/*").body("xy").send().await.unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    assert_eq!(d.get("/box/._3").await.1, "abc\0\0\0\0\0xy");
    let r = d.req("PUT", "/box/._3").header("Content-Range", "bytes 9-10/*").body("xy").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::INSUFFICIENT_STORAGE);
    assert_eq!(d.get("/box/._3").await.1.len(), 10, "unchanged");
    // writing a file holds its folder
    assert_eq!(d.status("MKCOL", "/box/.Trashes").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/.Trashes/._f", "").await, StatusCode::CREATED);
    assert_eq!(d.status("PROPFIND", "/box/.Trashes/._f").await, StatusCode::MULTI_STATUS);
}

// An account that may only read writes none of them.
#[tokio::test]
async fn read_only_accounts_write_none() {
    let (s, _c, _d) = start(|c| {
        let mut a = amqhorad::Account::full("viewer", "viewer-secret");
        a.read_only = true;
        c.accounts.push(a);
    })
    .await;
    let v = Dav::with(&s, "viewer", "viewer-secret");
    assert_eq!(v.put("/box/._a", "x").await, StatusCode::FORBIDDEN);
    assert_eq!(v.status("MKCOL", "/box/.TemporaryItems").await, StatusCode::FORBIDDEN);
}

// Without keys, everyone is one account: what one client keeps, another
// sees.
#[tokio::test]
async fn anonymous_servers_share_them() {
    let s = Server::start_with(|c| c.credentials = None).await;
    let d = Dav::new(&s);
    assert_eq!(d.status("MKCOL", "/box").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/._a", "x").await, StatusCode::CREATED);
    let http = reqwest::Client::new();
    let r = http.get(format!("{}/dav/box/._a", s.url())).send().await.unwrap();
    assert_eq!((r.status(), r.text().await.unwrap()), (StatusCode::OK, "x".into()));
}
