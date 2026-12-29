//! WebDAV under `/dav/`: each bucket a folder, the same containers as S3.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;
use reqwest::{Method, StatusCode};

struct Dav {
    http: reqwest::Client,
    base: String,
}

impl Dav {
    fn new(s: &Server) -> Dav {
        Dav { http: reqwest::Client::new(), base: format!("{}/dav", s.url()) }
    }

    fn req(&self, method: &str, path: &str) -> reqwest::RequestBuilder {
        self.http
            .request(Method::from_bytes(method.as_bytes()).unwrap(), format!("{}{path}", self.base))
            .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
    }

    async fn status(&self, method: &str, path: &str) -> StatusCode {
        self.req(method, path).send().await.unwrap().status()
    }

    async fn put(&self, path: &str, body: &'static str) -> StatusCode {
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
        let r = self
            .req(method, from)
            .header("Destination", format!("{}{to}", self.base))
            .header("Overwrite", if overwrite { "T" } else { "F" })
            .send()
            .await
            .unwrap();
        r.status()
    }
}

async fn setup() -> (Server, aws_sdk_s3::Client, Dav) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    let d = Dav::new(&s);
    (s, c, d)
}

#[tokio::test]
async fn buckets_are_folders() {
    let (_s, _c, d) = setup().await;
    assert_eq!(d.list("/").await, ["/dav/", "/dav/box/"]);
    assert_eq!(d.status("MKCOL", "/made").await, StatusCode::CREATED);
    assert_eq!(d.list("/").await, ["/dav/", "/dav/box/", "/dav/made/"]);
    assert_eq!(d.status("MKCOL", "/Bad_Name").await, StatusCode::FORBIDDEN);
    assert_eq!(d.status("PROPFIND", "/nothing/").await, StatusCode::NOT_FOUND);
    // a bucket cannot go by WebDAV
    assert_eq!(d.status("DELETE", "/made/").await, StatusCode::FORBIDDEN);
    // nor can a file live next to the buckets, or be one
    assert_eq!(d.put("/top.txt", "x").await, StatusCode::CONFLICT);
    assert_eq!(d.put("/made/", "x").await, StatusCode::FORBIDDEN);
    // nor does a bucket move into another
    assert_eq!(d.moved("MOVE", "/made/", "/box/made", false).await, StatusCode::FORBIDDEN);
    assert_eq!(d.list("/box/").await, ["/dav/box/"]);
}

#[tokio::test]
async fn files_and_folders() {
    let (_s, c, d) = setup().await;
    assert_eq!(d.status("MKCOL", "/box/docs").await, StatusCode::CREATED);
    assert_eq!(d.status("MKCOL", "/box/docs").await, StatusCode::METHOD_NOT_ALLOWED);
    assert_eq!(d.status("MKCOL", "/box/no/parent").await, StatusCode::CONFLICT);
    assert_eq!(d.put("/box/docs/a.txt", "hello").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/docs/a.txt", "hello again").await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/docs/a.txt").await, (StatusCode::OK, "hello again".into()));
    assert_eq!(d.list("/box/docs/").await, ["/dav/box/docs/", "/dav/box/docs/a.txt"]);
    // the same file over S3, with its versions and a type from its name
    let head = c.head_object().bucket("box").key("docs/a.txt").send().await.unwrap();
    assert_eq!(head.content_type(), Some("text/plain"));
    let versions = c.list_object_versions().bucket("box").send().await.unwrap();
    let keys: Vec<_> = versions.versions().iter().map(|v| (v.key().unwrap(), v.version_id().unwrap())).collect();
    assert_eq!(keys.len(), 3, "{keys:?}");
    assert_eq!(keys[0], ("docs/", "null"), "the folder's marker, as ListObjects lists it");
    // a folder made by WebDAV stays when it is empty
    assert_eq!(d.status("DELETE", "/box/docs/a.txt").await, StatusCode::NO_CONTENT);
    assert_eq!(d.list("/box/docs/").await, ["/dav/box/docs/"]);
    assert_eq!(d.status("DELETE", "/box/docs/").await, StatusCode::NO_CONTENT);
    assert_eq!(d.status("PROPFIND", "/box/docs/").await, StatusCode::NOT_FOUND);
    assert_eq!(d.get("/box/missing").await.0, StatusCode::NOT_FOUND);
    assert_eq!(d.put("/box/missing-folder/x", "x").await, StatusCode::CONFLICT);
}

#[tokio::test]
async fn what_s3_wrote() {
    let (_s, c, d) = setup().await;
    c.put_object()
        .bucket("box")
        .key("dir/sub/f.bin")
        .body(ByteStream::from_static(b"0123456789"))
        .send()
        .await
        .unwrap();
    assert_eq!(d.list("/box/").await, ["/dav/box/", "/dav/box/dir/"]);
    assert_eq!(d.get("/box/dir/sub/f.bin").await.1, "0123456789");
    let r = d.req("GET", "/box/dir/sub/f.bin").header("Range", "bytes=3-5").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(r.text().await.unwrap(), "345");
    let etag =
        d.req("HEAD", "/box/dir/sub/f.bin").send().await.unwrap().headers()["etag"].to_str().unwrap().to_string();
    let r = d.req("GET", "/box/dir/sub/f.bin").header("If-None-Match", &etag).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NOT_MODIFIED);
}

#[tokio::test]
async fn move_and_copy() {
    let (_s, c, d) = setup().await;
    c.create_bucket().bucket("other").send().await.unwrap();
    d.put("/box/a.txt", "A").await;
    d.status("MKCOL", "/box/dir").await;
    assert_eq!(d.moved("MOVE", "/box/a.txt", "/box/dir/b.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/box/a.txt").await.0, StatusCode::NOT_FOUND);
    assert_eq!(d.get("/box/dir/b.txt").await.1, "A");
    assert_eq!(d.moved("COPY", "/box/dir/b.txt", "/box/c.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/box/c.txt").await.1, "A");
    // onto an existing file only with Overwrite
    d.put("/box/d.txt", "D").await;
    assert_eq!(d.moved("COPY", "/box/c.txt", "/box/d.txt", false).await, StatusCode::PRECONDITION_FAILED);
    assert_eq!(d.moved("COPY", "/box/c.txt", "/box/d.txt", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/d.txt").await.1, "A");
    // folders move with what is inside
    assert_eq!(d.moved("MOVE", "/box/dir", "/box/renamed", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/box/renamed/b.txt").await.1, "A");
    // across buckets
    assert_eq!(d.moved("MOVE", "/box/c.txt", "/other/c.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/other/c.txt").await.1, "A");
    assert_eq!(d.get("/box/c.txt").await.0, StatusCode::NOT_FOUND);
    // a folder across buckets: copied whole, then the source to the trash
    assert_eq!(d.moved("MOVE", "/box/renamed", "/other/renamed", false).await, StatusCode::CREATED);
    assert_eq!(d.get("/other/renamed/b.txt").await.1, "A");
    assert_eq!(d.status("PROPFIND", "/box/renamed").await, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn partial_writes() {
    let (_s, _c, d) = setup().await;
    d.put("/box/f", "0123456789").await;
    let r = d.req("PUT", "/box/f").header("Content-Range", "bytes 2-4/*").body("abc").send().await.unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    assert_eq!(d.get("/box/f").await.1, "01abc56789");
}

#[tokio::test]
async fn locks() {
    let (_s, _c, d) = setup().await;
    d.put("/box/f", "x").await;
    let body = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#;
    let r = d.req("LOCK", "/box/f").body(body).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    let token = r.headers()["lock-token"].to_str().unwrap().to_string();
    assert_eq!(d.put("/box/f", "y").await, StatusCode::LOCKED);
    let r = d.req("PUT", "/box/f").header("If", format!("({token})")).body("y").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);
    let r = d.req("UNLOCK", "/box/f").header("Lock-Token", &token).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);
    assert_eq!(d.put("/box/f", "z").await, StatusCode::NO_CONTENT);
}

#[tokio::test]
async fn basic_auth() {
    let (s, _c, _d) = setup().await;
    let http = reqwest::Client::new();
    let url = format!("{}/dav/box/", s.url());
    let r = http.request(Method::from_bytes(b"PROPFIND").unwrap(), &url).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::UNAUTHORIZED);
    assert!(r.headers()["www-authenticate"].to_str().unwrap().starts_with("Basic"));
    let r = http.get(&url).basic_auth(ACCESS_KEY, Some("wrong")).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::UNAUTHORIZED);
    let r = http
        .request(Method::from_bytes(b"PROPFIND").unwrap(), format!("{}/dav", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::MULTI_STATUS);
}

// `dav` is the WebDAV prefix, so no bucket may have that name: the request
// goes to WebDAV, and a container of that name is no bucket.
#[tokio::test]
async fn no_bucket_called_dav() {
    let (s, c, d) = setup().await;
    assert!(c.create_bucket().bucket("dav").send().await.is_err());
    assert!(!s.data().join("dav.amqhora").exists());
    amqhora::Container::create(s.data().join("dav.amqhora"), amqhora::CreateOptions::new()).unwrap().close().unwrap();
    assert_eq!(d.list("/").await, ["/dav/", "/dav/box/"]);
}

#[tokio::test]
async fn reads_across_chunks() {
    let s = Server::start().await;
    let dav = Dav::new(&s);
    assert_eq!(dav.status("MKCOL", "/box").await, StatusCode::CREATED);
    // three chunks of the default 4 MiB, the last one short
    let body: Vec<u8> = (0..(9u32 << 20) + 123).map(|i| (i % 251) as u8).collect();
    let r = dav.req("PUT", "/box/big").body(body.clone()).send().await.unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    let r = dav.req("GET", "/box/big").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    assert!(r.bytes().await.unwrap() == body, "the whole file");
    // ranges inside one chunk, and across the end of one
    for (start, end) in [(10u64, 20u64), ((4 << 20) - 5, (4 << 20) + 5), ((8 << 20) - 1, (9 << 20) + 122)] {
        let r = dav.req("GET", "/box/big").header("Range", format!("bytes={start}-{end}")).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::PARTIAL_CONTENT);
        assert!(r.bytes().await.unwrap() == body[start as usize..=end as usize], "{start}-{end}");
    }
}

/// The version IDs S3 lists for `key`, newest first, and whether the key's
/// latest entry is a delete marker.
async fn history(c: &aws_sdk_s3::Client, key: &str) -> (Vec<String>, bool) {
    let out = c.list_object_versions().bucket("box").prefix(key).send().await.unwrap();
    let versions =
        out.versions().iter().filter(|v| v.key() == Some(key)).map(|v| v.version_id().unwrap().to_string()).collect();
    // any marker: the file, or an earlier one at its key, went to the trash
    let deleted = out.delete_markers().iter().any(|m| m.key() == Some(key));
    (versions, deleted)
}

// A MOVE or COPY onto an existing file replaces it as WebDAV has it: the
// destination goes to the trash first, and the source's node takes its
// place. Overwrite: F refuses.
#[tokio::test]
async fn move_and_copy_onto_a_file_replace_it() {
    let (_s, c, d) = setup().await;
    assert_eq!(d.put("/box/target.txt", "first").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/copy-me.txt", "copied").await, StatusCode::CREATED);
    assert_eq!(d.moved("COPY", "/box/copy-me.txt", "/box/target.txt", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/target.txt").await.1, "copied");
    assert_eq!(d.get("/box/copy-me.txt").await.1, "copied");
    let (versions, deleted) = history(&c, "target.txt").await;
    assert_eq!(versions.len(), 2, "the old file in the trash and the copy: {versions:?}");
    assert!(deleted, "the old target went to the trash");

    assert_eq!(d.put("/box/temp.tmp", "saved").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/temp.tmp", "/box/target.txt", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/target.txt").await.1, "saved");
    assert_eq!(d.get("/box/temp.tmp").await.0, StatusCode::NOT_FOUND);

    assert_eq!(d.put("/box/other.txt", "o").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/other.txt", "/box/target.txt", false).await, StatusCode::PRECONDITION_FAILED);
    assert_eq!(d.moved("COPY", "/box/other.txt", "/box/target.txt", false).await, StatusCode::PRECONDITION_FAILED);
}

// A locked destination is replaced only with its lock token, as an editor
// saves: write a temporary file, then MOVE it onto the document.
#[tokio::test]
async fn move_onto_a_locked_file_needs_its_token() {
    let (_s, _c, d) = setup().await;
    assert_eq!(d.put("/box/doc.txt", "v1").await, StatusCode::CREATED);
    let token = d.lock("/box/doc.txt", "0", None).await;
    assert_eq!(d.put("/box/doc.tmp", "v2").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/doc.tmp", "/box/doc.txt", true).await, StatusCode::LOCKED);
    assert_eq!(d.moved("COPY", "/box/doc.tmp", "/box/doc.txt", true).await, StatusCode::LOCKED);
    assert_eq!(d.get("/box/doc.txt").await.1, "v1");
    let r = d
        .req("MOVE", "/box/doc.tmp")
        .header("Destination", format!("{}/box/doc.txt", d.base))
        .header("Overwrite", "T")
        .header("If", format!("(<{token}>)"))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/doc.txt").await.1, "v2");
    assert_eq!(d.get("/box/doc.tmp").await.0, StatusCode::NOT_FOUND);
}

const LOCK_BODY: &str = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype><D:owner><D:href>mailto:editor@example.org</D:href></D:owner></D:lockinfo>"#;

impl Dav {
    /// Locks `path` (depth 0 for a file, infinity for a folder) and gives
    /// its token without the angle brackets.
    async fn lock(&self, path: &str, depth: &str, timeout: Option<&str>) -> String {
        let mut r = self.req("LOCK", path).header("Depth", depth).body(LOCK_BODY);
        if let Some(t) = timeout {
            r = r.header("Timeout", t);
        }
        let r = r.send().await.unwrap();
        assert!(r.status().is_success(), "LOCK {path}: {}", r.status());
        r.headers()["lock-token"].to_str().unwrap().trim_matches(['<', '>']).to_string()
    }
}

// A lock is kept in the data folder: after a restart it still refuses a
// write without its token, takes one with it, and can be unlocked.
#[tokio::test]
async fn locks_survive_a_restart() {
    let (s, _c, d) = setup().await;
    assert_eq!(d.put("/box/doc.txt", "v1").await, StatusCode::CREATED);
    let token = d.lock("/box/doc.txt", "0", None).await;

    let s2 = s.another().await;
    let d2 = Dav::new(&s2);
    assert_eq!(d2.put("/box/doc.txt", "v2").await, StatusCode::LOCKED);
    let r = d2.req("PROPFIND", "/box/doc.txt").header("Depth", "0").send().await.unwrap();
    let xml = r.text().await.unwrap();
    assert!(xml.contains(&token), "lockdiscovery lists the lock: {xml}");
    assert!(xml.contains("mailto:editor@example.org"), "and its owner: {xml}");
    let r = d2.req("PUT", "/box/doc.txt").header("If", format!("(<{token}>)")).body("v2").send().await.unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    let r = d2.req("UNLOCK", "/box/doc.txt").header("Lock-Token", format!("<{token}>")).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);

    let d3 = Dav::new(&s.another().await);
    assert_eq!(d3.put("/box/doc.txt", "v3").await, StatusCode::NO_CONTENT);
}

// S3 has no lock tokens, so a WebDAV lock refuses every S3 write to what it
// covers with 423 Locked: puts, deletes, copies onto it, multipart uploads
// completing onto it, and each key of DeleteObjects. Reads still work.
#[tokio::test]
async fn s3_writes_respect_locks() {
    let (_s, c, d) = setup().await;
    assert_eq!(d.put("/box/doc.txt", "v1").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/free.txt", "f").await, StatusCode::CREATED);
    assert_eq!(d.req("MKCOL", "/box/dir/").send().await.unwrap().status(), StatusCode::CREATED);
    let token = d.lock("/box/doc.txt", "0", None).await;
    d.lock("/box/dir/", "infinity", None).await;

    let put = |key: &'static str| c.put_object().bucket("box").key(key).body(ByteStream::from_static(b"s3")).send();
    assert_eq!(code(put("doc.txt").await), "Locked");
    assert_eq!(code(put("dir/new.txt").await), "Locked", "a deep lock covers what is below");
    assert_eq!(code(c.delete_object().bucket("box").key("doc.txt").send().await), "Locked");
    let copy = c.copy_object().bucket("box").key("doc.txt").copy_source("box/free.txt").send().await;
    assert_eq!(code(copy), "Locked");
    let up = c.create_multipart_upload().bucket("box").key("doc.txt").send().await.unwrap();
    let part = c
        .upload_part()
        .bucket("box")
        .key("doc.txt")
        .upload_id(up.upload_id().unwrap())
        .part_number(1)
        .body(ByteStream::from_static(b"m"))
        .send()
        .await
        .unwrap();
    let done = aws_sdk_s3::types::CompletedMultipartUpload::builder()
        .parts(aws_sdk_s3::types::CompletedPart::builder().part_number(1).e_tag(part.e_tag().unwrap()).build())
        .build();
    let complete = || {
        c.complete_multipart_upload()
            .bucket("box")
            .key("doc.txt")
            .upload_id(up.upload_id().unwrap())
            .multipart_upload(done.clone())
            .send()
    };
    assert_eq!(code(complete().await), "Locked");
    let ids = ["doc.txt", "free.txt"]
        .map(|k| aws_sdk_s3::types::ObjectIdentifier::builder().key(k).build().unwrap())
        .to_vec();
    let out = c
        .delete_objects()
        .bucket("box")
        .delete(aws_sdk_s3::types::Delete::builder().set_objects(Some(ids)).build().unwrap())
        .send()
        .await
        .unwrap();
    let errors: Vec<_> = out.errors().iter().map(|e| (e.key().unwrap(), e.code().unwrap())).collect();
    assert_eq!(errors, [("doc.txt", "Locked")]);
    assert_eq!(out.deleted().len(), 1, "the free key is deleted");

    // reads are not writes
    let got = c.get_object().bucket("box").key("doc.txt").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"v1");

    let r = d.req("UNLOCK", "/box/doc.txt").header("Lock-Token", format!("<{token}>")).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::NO_CONTENT);
    complete().await.unwrap();
    put("doc.txt").await.unwrap();
}

// A lock with a timeout stops counting once it has run out.
#[tokio::test]
async fn locks_time_out() {
    let (_s, c, d) = setup().await;
    assert_eq!(d.put("/box/doc.txt", "v1").await, StatusCode::CREATED);
    d.lock("/box/doc.txt", "0", Some("Second-1")).await;
    assert_eq!(d.put("/box/doc.txt", "v2").await, StatusCode::LOCKED);
    tokio::time::sleep(std::time::Duration::from_millis(1100)).await;
    assert_eq!(d.put("/box/doc.txt", "v2").await, StatusCode::NO_CONTENT);
    c.put_object().bucket("box").key("doc.txt").body(ByteStream::from_static(b"v3")).send().await.unwrap();
}

const SHARED_BODY: &str = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:shared/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#;

impl Dav {
    /// The status of a LOCK of `path`, shared or not, and the timeout it
    /// answers with (`Second-…`).
    async fn lock_timeout(&self, path: &str, shared: bool, timeout: Option<&str>) -> (StatusCode, String) {
        let mut r = self.req("LOCK", path).header("Depth", "0").body(if shared { SHARED_BODY } else { LOCK_BODY });
        if let Some(t) = timeout {
            r = r.header("Timeout", t);
        }
        let r = r.send().await.unwrap();
        let status = r.status();
        (status, timeout_of(&r.text().await.unwrap()))
    }

    /// The timeout a refresh of the lock `token` on `path` answers with.
    async fn refresh(&self, path: &str, token: &str, timeout: &str) -> String {
        let r = self
            .req("LOCK", path)
            .header("If", format!("(<{token}>)"))
            .header("Timeout", timeout)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), StatusCode::OK, "refresh of {path}");
        timeout_of(&r.text().await.unwrap())
    }
}

fn timeout_of(xml: &str) -> String {
    xml.split("<D:timeout>").nth(1).and_then(|s| s.split("</D:timeout>").next()).unwrap_or_default().to_string()
}

// Every lock runs out after at most two hours, whatever the client asks
// for: none, infinite, or longer; exclusive and shared alike. A refresh is
// capped the same way.
#[tokio::test]
async fn locks_last_at_most_two_hours() {
    let (_s, _c, d) = setup().await;
    for f in ["a", "b", "c", "d", "e", "f", "g", "h", "i"] {
        assert_eq!(d.put(&format!("/box/{f}"), "x").await, StatusCode::CREATED);
    }
    assert_eq!(d.lock_timeout("/box/a", false, None).await, (StatusCode::OK, "Second-7200".into()));
    assert_eq!(d.lock_timeout("/box/b", true, Some("Infinite")).await, (StatusCode::OK, "Second-7200".into()));
    assert_eq!(d.lock_timeout("/box/c", true, Some("Second-99999")).await, (StatusCode::OK, "Second-7200".into()));
    assert_eq!(d.lock_timeout("/box/d", false, Some("Second-30")).await, (StatusCode::OK, "Second-30".into()));
    let token = d.lock("/box/e", "0", Some("Second-30")).await;
    assert_eq!(d.refresh("/box/e", &token, "Infinite").await, "Second-7200");
    assert_eq!(d.refresh("/box/e", &token, "Second-3600").await, "Second-3600");
    // exclusive locks: dav-server alone would cut these to 600 seconds
    assert_eq!(d.lock_timeout("/box/f", false, Some("Second-3600")).await, (StatusCode::OK, "Second-3600".into()));
    assert_eq!(d.lock_timeout("/box/g", false, Some("Infinite")).await, (StatusCode::OK, "Second-7200".into()));
    assert_eq!(d.lock_timeout("/box/h", false, Some("Second-99999")).await, (StatusCode::OK, "Second-7200".into()));
    // the first of several timeouts counts (RFC 4918, 10.7)
    let got = d.lock_timeout("/box/i", false, Some("Second-3600, Infinite")).await;
    assert_eq!(got, (StatusCode::OK, "Second-3600".into()));
}

// A bucket's container may lower the maximum through its property
// `amqhorad.max_lock_seconds`, never raise it. A value that is not a
// positive integer is ignored.
#[tokio::test]
async fn a_container_lowers_the_lock_maximum() {
    let dir = tempfile::tempdir().unwrap();
    for (bucket, value) in [("short", "60"), ("long", "99999"), ("zero", "0"), ("text", "an hour"), ("minus", "-5")] {
        let c = amqhora::Container::create(dir.path().join(format!("{bucket}.amqhora")), amqhora::CreateOptions::new())
            .unwrap();
        c.properties().set("amqhorad.max_lock_seconds", value).unwrap();
        c.close().unwrap();
    }
    let s = Server::start_in(dir).await;
    let d = Dav::new(&s);
    assert_eq!(d.put("/short/f", "x").await, StatusCode::CREATED);
    assert_eq!(d.lock_timeout("/short/f", false, None).await, (StatusCode::OK, "Second-60".into()));
    assert_eq!(d.put("/short/g", "x").await, StatusCode::CREATED);
    assert_eq!(d.lock_timeout("/short/g", true, Some("Second-600")).await, (StatusCode::OK, "Second-60".into()));
    assert_eq!(d.put("/short/x", "x").await, StatusCode::CREATED);
    assert_eq!(d.lock_timeout("/short/x", false, Some("Second-3600")).await, (StatusCode::OK, "Second-60".into()));
    assert_eq!(d.put("/short/h", "x").await, StatusCode::CREATED);
    let token = d.lock("/short/h", "0", Some("Second-10")).await;
    assert_eq!(d.refresh("/short/h", &token, "Infinite").await, "Second-60");
    for bucket in ["long", "zero", "text", "minus"] {
        assert_eq!(d.put(&format!("/{bucket}/f"), "x").await, StatusCode::CREATED);
        let got = d.lock_timeout(&format!("/{bucket}/f"), false, None).await;
        assert_eq!(got, (StatusCode::OK, "Second-7200".into()), "{bucket}");
    }
}

// The root lists the buckets and is no bucket's: a lock on it would cover
// every bucket. Nor is a lock taken outside a bucket the account may use.
#[tokio::test]
async fn no_locks_on_the_root_or_outside_usable_buckets() {
    let s = Server::start_with(|c| {
        c.accounts = vec![amqhorad::Account {
            access_key: "team".into(),
            secret_key: "team-secret".into(),
            buckets: vec!["team-*".into()],
            read_only: false,
            author: None,
            may_purge: false,
        }];
    })
    .await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    let d = Dav::new(&s);
    assert_eq!(d.put("/box/doc.txt", "v1").await, StatusCode::CREATED);
    for path in ["/", ""] {
        let (status, _) = d.lock_timeout(path, false, None).await;
        assert_eq!(status, StatusCode::FORBIDDEN, "LOCK /dav{path}");
    }
    assert_eq!(d.lock_timeout("/nothing/x", false, None).await.0, StatusCode::NOT_FOUND);
    let team = reqwest::Client::new()
        .request(Method::from_bytes(b"LOCK").unwrap(), format!("{}/box/doc.txt", d.base))
        .basic_auth("team", Some("team-secret"))
        .header("Depth", "0")
        .body(LOCK_BODY)
        .send()
        .await
        .unwrap();
    assert_eq!(team.status(), StatusCode::NOT_FOUND, "the team may not use box");
    // nothing was locked, not even for a moment
    let kept = std::fs::read_to_string(s.data().join(".amqhorad/locks.json")).unwrap_or_default();
    assert!(!kept.contains("\"token\""), "{kept}");
    assert_eq!(d.put("/box/doc.txt", "v2").await, StatusCode::NO_CONTENT);
    c.put_object().bucket("box").key("doc.txt").body(ByteStream::from_static(b"v3")).send().await.unwrap();
}

// Dead properties: what a client sets with PROPPATCH, kept as node
// properties under `amqhorad.dav.{namespace}name`.

const NS: &str = "urn:example:props";

impl Dav {
    /// A PROPPATCH with the given `set` and `remove` children of `prop`.
    async fn proppatch(&self, path: &str, set: &str, remove: &str) -> (StatusCode, String) {
        let mut body = format!(r#"<?xml version="1.0"?><D:propertyupdate xmlns:D="DAV:" xmlns:x="{NS}">"#);
        if !set.is_empty() {
            body += &format!("<D:set><D:prop>{set}</D:prop></D:set>");
        }
        if !remove.is_empty() {
            body += &format!("<D:remove><D:prop>{remove}</D:prop></D:remove>");
        }
        body += "</D:propertyupdate>";
        let r = self.req("PROPPATCH", path).body(body).send().await.unwrap();
        (r.status(), r.text().await.unwrap())
    }

    /// The answer of a PROPFIND of depth 0 with `body` (allprop if empty).
    async fn propfind(&self, path: &str, body: &str) -> String {
        let body = if body.is_empty() {
            r#"<?xml version="1.0"?><D:propfind xmlns:D="DAV:"><D:allprop/></D:propfind>"#.to_string()
        } else {
            format!(r#"<?xml version="1.0"?><D:propfind xmlns:D="DAV:" xmlns:x="{NS}">{body}</D:propfind>"#)
        };
        let r = self.req("PROPFIND", path).header("Depth", "0").body(body).send().await.unwrap();
        assert_eq!(r.status(), StatusCode::MULTI_STATUS, "PROPFIND {path}");
        r.text().await.unwrap()
    }

    /// The value of the property `name` in [`NS`], if it is set.
    async fn prop(&self, path: &str, name: &str) -> Option<String> {
        let xml = self.propfind(path, &format!("<D:prop><x:{name}/></D:prop>")).await;
        let doc = xmltree::Element::parse(xml.as_bytes()).unwrap();
        let propstat = doc.get_child("response").unwrap().children.iter().filter_map(|n| n.as_element());
        for ps in propstat.filter(|e| e.name == "propstat") {
            let status = ps.get_child("status").unwrap().get_text().unwrap().to_string();
            let Some(p) = ps.get_child("prop").and_then(|p| p.get_child(name)) else { continue };
            assert_eq!(p.namespace.as_deref(), Some(NS));
            if status.contains(" 200") {
                let mut out = Vec::new();
                for child in &p.children {
                    match child {
                        xmltree::XMLNode::Text(t) => out.extend(t.as_bytes()),
                        xmltree::XMLNode::Element(e) => {
                            let config = xmltree::EmitterConfig::new().write_document_declaration(false);
                            e.write_with_config(&mut out, config).unwrap();
                        }
                        _ => {}
                    }
                }
                return Some(String::from_utf8(out).unwrap());
            }
            assert!(status.contains(" 404"), "{xml}");
        }
        None
    }
}

/// The status of each property in a PROPPATCH answer, as `name status`.
fn statuses(xml: &str) -> Vec<String> {
    let doc = xmltree::Element::parse(xml.as_bytes()).unwrap();
    let mut out = Vec::new();
    for ps in doc.get_child("response").unwrap().children.iter().filter_map(|n| n.as_element()) {
        if ps.name != "propstat" {
            continue;
        }
        let status = ps.get_child("status").unwrap().get_text().unwrap();
        let code = status.split(' ').nth(1).unwrap().to_string();
        for p in ps.get_child("prop").unwrap().children.iter().filter_map(|n| n.as_element()) {
            out.push(format!("{} {code}", p.name));
        }
    }
    out.sort();
    out
}

/// The node properties of the node at `path` (`/`-separated, from the
/// root) in a bucket's file.
fn node_properties(s: &Server, bucket: &str, path: &str) -> Vec<(String, String)> {
    let conn = rusqlite::Connection::open(s.data().join(format!("{bucket}.amqhora"))).unwrap();
    let mut node: Vec<u8> = conn.query_row("SELECT id FROM nodes WHERE parent_id IS NULL", [], |r| r.get(0)).unwrap();
    for name in path.split('/').filter(|n| !n.is_empty()) {
        node = conn
            .query_row(
                "SELECT id FROM nodes WHERE parent_id = ? AND name = ? AND deleted_at IS NULL",
                (&node, name),
                |r| r.get(0),
            )
            .unwrap();
    }
    let mut stmt = conn.prepare("SELECT key, value FROM node_properties WHERE node_id = ? ORDER BY key").unwrap();
    stmt.query_map([&node], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(Result::unwrap).collect()
}

#[tokio::test]
async fn dead_properties_are_node_properties() {
    let (s, c, d) = setup().await;
    d.put("/box/a.txt", "A").await;
    let (status, xml) =
        d.proppatch("/box/a.txt", r#"<x:author>Ada &amp; Bob</x:author><x:tree><y:leaf xmlns:y="urn:y">1</y:leaf></x:tree><plain xmlns="">p</plain>"#, "").await;
    assert_eq!(status, StatusCode::MULTI_STATUS);
    assert_eq!(statuses(&xml), ["author 200", "plain 200", "tree 200"]);
    assert_eq!(d.prop("/box/a.txt", "author").await.as_deref(), Some("Ada & Bob"));
    let tree = d.prop("/box/a.txt", "tree").await.unwrap();
    assert!(
        tree.starts_with("<y:leaf") && tree.contains(r#"xmlns:y="urn:y""#) && tree.ends_with(">1</y:leaf>"),
        "{tree}"
    );
    // in the file: one node property each, the value the XML content
    let stored = node_properties(&s, "box", "a.txt");
    let keys: Vec<&str> = stored.iter().map(|(k, _)| k.as_str()).collect();
    assert_eq!(
        keys,
        ["amqhorad.dav.{urn:example:props}author", "amqhorad.dav.{urn:example:props}tree", "amqhorad.dav.{}plain"]
    );
    assert_eq!(stored[0].1, "Ada &amp; Bob");
    // allprop lists them with the live properties
    let all = d.propfind("/box/a.txt", "").await;
    assert!(all.contains("Ada &amp; Bob") && all.contains("getcontentlength") && all.contains(">p</plain>"), "{all}");
    // a new version keeps them; setting again replaces; removing removes
    d.put("/box/a.txt", "A2").await;
    assert_eq!(d.proppatch("/box/a.txt", "<x:author>Cy</x:author>", "<x:tree/>").await.0, StatusCode::MULTI_STATUS);
    assert_eq!(d.prop("/box/a.txt", "author").await.as_deref(), Some("Cy"));
    assert_eq!(d.prop("/box/a.txt", "tree").await, None);
    // DAV:displayname is a dead property too
    let (_, xml) = d.proppatch("/box/a.txt", "<D:displayname>Shown</D:displayname>", "").await;
    assert_eq!(statuses(&xml), ["displayname 200"]);
    assert!(d.propfind("/box/a.txt", "<D:prop><D:displayname/></D:prop>").await.contains(">Shown</"));
    assert!(
        node_properties(&s, "box", "a.txt").iter().any(|(k, v)| k == "amqhorad.dav.{DAV:}displayname" && v == "Shown")
    );
    // CDATA stays CDATA, comments go, elements keep their namespaces at
    // every level
    let mixed = "1 &lt; 2<![CDATA[<raw>]]><!-- dropped --><x:outer><x:inner>deep</x:inner></x:outer>";
    assert_eq!(statuses(&d.proppatch("/box/a.txt", &format!("<x:mixed>{mixed}</x:mixed>"), "").await.1), ["mixed 200"]);
    let stored = node_properties(&s, "box", "a.txt");
    let value = &stored.iter().find(|(k, _)| k.ends_with("}mixed")).unwrap().1;
    assert_eq!(
        value,
        r#"1 &lt; 2<![CDATA[<raw>]]><x:outer xmlns:x="urn:example:props"><x:inner>deep</x:inner></x:outer>"#
    );
    let xml = d.propfind("/box/a.txt", "<D:prop><x:mixed/></D:prop>").await;
    assert!(xml.contains("<![CDATA[<raw>]]>") && xml.contains(">deep</x:inner>"), "{xml}");
    d.proppatch("/box/a.txt", "", "<x:mixed/>").await;
    // removing a property that is not set is no error
    assert_eq!(statuses(&d.proppatch("/box/a.txt", "", "<x:never/>").await.1), ["never 200"]);
    // other node properties stay out of WebDAV: the mark of a folder that
    // S3 made on the way is not shown
    c.put_object().bucket("box").key("dir/f").body(ByteStream::from_static(b"f")).send().await.unwrap();
    assert!(node_properties(&s, "box", "dir").iter().any(|(k, _)| k == "amqhorad.implicit"));
    assert!(!d.propfind("/box/dir/", "").await.contains("implicit"));
    // folders and the bucket's root take them too
    for path in ["/box/dir/", "/box/"] {
        assert_eq!(statuses(&d.proppatch(path, "<x:author>F</x:author>", "").await.1), ["author 200"]);
        assert_eq!(d.prop(path, "author").await.as_deref(), Some("F"));
    }
    // a missing resource
    assert_eq!(d.proppatch("/box/missing", "<x:author>F</x:author>", "").await.0, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn proppatch_is_all_or_nothing() {
    let (s, _c, d) = setup().await;
    d.put("/box/a.txt", "A").await;
    // the largest value and the longest key fit; the value is the content
    // as XML, so each `>` of the text takes 4 bytes (`&gt;`), and a value
    // can outgrow the 64 KiB that dav-server reads of a request
    let key_room = 255 - "amqhorad.dav.{urn:example:props}".len();
    let (long, longest) = (">".repeat(16 << 10), "n".repeat(key_room));
    let set = format!("<x:big>{long}</x:big><x:{longest}>k</x:{longest}>");
    assert_eq!(
        statuses(&d.proppatch("/box/a.txt", &set, "").await.1),
        ["big 200".to_string(), format!("{longest} 200")]
    );
    // one byte more refuses that property and keeps the others back
    let set = format!("<x:ok>1</x:ok><x:big>{long}v</x:big>");
    assert_eq!(statuses(&d.proppatch("/box/a.txt", &set, "<x:big/>").await.1), ["big 424", "big 507", "ok 424"]);
    let set = format!("<x:ok>1</x:ok><x:{longest}n>k</x:{longest}n>");
    assert_eq!(statuses(&d.proppatch("/box/a.txt", &set, "").await.1), [format!("{longest}n 507"), "ok 424".into()]);
    assert_eq!(d.prop("/box/a.txt", "ok").await, None);
    assert_eq!(d.prop("/box/a.txt", "big").await, Some(long.clone()));
    // a live property that cannot be set keeps the dead ones back too
    let (_, xml) = d.proppatch("/box/a.txt", "<x:ok>1</x:ok><D:getetag>x</D:getetag>", "").await;
    assert_eq!(statuses(&xml), ["getetag 403", "ok 424"]);
    assert_eq!(node_properties(&s, "box", "a.txt").len(), 2);
    // set, then remove in one request: the order counts
    assert_eq!(d.proppatch("/box/a.txt", "<x:gone>1</x:gone>", "<x:gone/>").await.0, StatusCode::MULTI_STATUS);
    assert_eq!(d.prop("/box/a.txt", "gone").await, None);
}

#[tokio::test]
async fn encrypted_buckets_keep_no_dead_properties() {
    let s = Server::start_with(|c| {
        c.passwords.insert("vault".into(), "correct horse".into());
    })
    .await;
    s.client().create_bucket().bucket("vault").send().await.unwrap();
    let d = Dav::new(&s);
    d.put("/vault/a.txt", "secret").await;
    let (status, xml) = d.proppatch("/vault/a.txt", "<x:author>Ada</x:author><x:more>1</x:more>", "").await;
    assert_eq!(status, StatusCode::MULTI_STATUS);
    assert_eq!(statuses(&xml), ["author 403", "more 403"]);
    assert_eq!(statuses(&d.proppatch("/vault/a.txt", "", "<x:author/>").await.1), ["author 403"]);
    // DAV:displayname, a dead property elsewhere, too
    let (_, xml) = d.proppatch("/vault/a.txt", "<D:displayname>A</D:displayname>", "").await;
    assert_eq!(statuses(&xml), ["displayname 403"]);
    assert_eq!(d.prop("/vault/a.txt", "author").await, None);
    assert!(!d.propfind("/vault/a.txt", "").await.contains(NS));
    assert!(node_properties(&s, "vault", "").iter().all(|(k, _)| !k.starts_with("amqhorad.dav.")));
}

#[tokio::test]
async fn proppatch_respects_locks_and_accounts() {
    let s = Server::start_with(|c| {
        c.accounts = vec![amqhorad::Account {
            access_key: "viewer".into(),
            secret_key: "viewer-secret".into(),
            buckets: vec!["box".into()],
            read_only: true,
            author: None,
            may_purge: false,
        }];
    })
    .await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let d = Dav::new(&s);
    d.put("/box/f", "x").await;
    let r = d.req("LOCK", "/box/f").body(LOCK_BODY).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    let token = r.headers()["lock-token"].to_str().unwrap().to_string();
    assert_eq!(d.proppatch("/box/f", "<x:author>Ada</x:author>", "").await.0, StatusCode::LOCKED);
    let body = format!(
        r#"<?xml version="1.0"?><D:propertyupdate xmlns:D="DAV:" xmlns:x="{NS}"><D:set><D:prop><x:author>Ada</x:author></D:prop></D:set></D:propertyupdate>"#
    );
    let r = d.req("PROPPATCH", "/box/f").header("If", format!("({token})")).body(body.clone()).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::MULTI_STATUS);
    assert_eq!(d.prop("/box/f", "author").await.as_deref(), Some("Ada"));
    // an account that may only read may read them, not change them
    let viewer = |method: &str| {
        reqwest::Client::new()
            .request(Method::from_bytes(method.as_bytes()).unwrap(), format!("{}/box/f", d.base))
            .basic_auth("viewer", Some("viewer-secret"))
    };
    assert_eq!(viewer("PROPPATCH").body(body).send().await.unwrap().status(), StatusCode::FORBIDDEN);
    let r = viewer("PROPFIND").header("Depth", "0").send().await.unwrap();
    assert!(r.text().await.unwrap().contains(">Ada<"));
}

#[tokio::test]
async fn dead_properties_travel_with_copy_and_move() {
    let (_s, c, d) = setup().await;
    c.create_bucket().bucket("other").send().await.unwrap();
    d.status("MKCOL", "/box/dir").await;
    d.status("MKCOL", "/box/dir/sub").await;
    d.put("/box/dir/sub/a.txt", "A").await;
    for (path, value) in [("/box/dir/", "dir"), ("/box/dir/sub/", "sub"), ("/box/dir/sub/a.txt", "a")] {
        assert_eq!(statuses(&d.proppatch(path, &format!("<x:p>{value}</x:p>"), "").await.1), ["p 200"]);
    }
    // a COPY copies them, folders included, also into another bucket
    for to in ["/box/copy", "/other/copy"] {
        assert_eq!(d.moved("COPY", "/box/dir/", to, false).await, StatusCode::CREATED);
        assert_eq!(d.prop(&format!("{to}/"), "p").await.as_deref(), Some("dir"));
        assert_eq!(d.prop(&format!("{to}/sub/"), "p").await.as_deref(), Some("sub"));
        assert_eq!(d.prop(&format!("{to}/sub/a.txt"), "p").await.as_deref(), Some("a"));
    }
    // a copy onto a file replaces its properties with the source's
    d.put("/box/b.txt", "B").await;
    d.proppatch("/box/b.txt", "<x:q>b</x:q>", "").await;
    assert_eq!(d.moved("COPY", "/box/dir/sub/a.txt", "/box/b.txt", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.prop("/box/b.txt", "p").await.as_deref(), Some("a"));
    assert_eq!(d.prop("/box/b.txt", "q").await, None);
    // the copy is its own: changing it leaves the source alone
    d.proppatch("/box/copy/sub/a.txt", "<x:p>changed</x:p>", "").await;
    assert_eq!(d.prop("/box/dir/sub/a.txt", "p").await.as_deref(), Some("a"));
    // a MOVE takes them along, in the bucket and across buckets
    assert_eq!(d.moved("MOVE", "/box/dir/sub/a.txt", "/box/moved.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.prop("/box/moved.txt", "p").await.as_deref(), Some("a"));
    assert_eq!(d.moved("MOVE", "/box/moved.txt", "/other/moved.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.prop("/other/moved.txt", "p").await.as_deref(), Some("a"));
    assert_eq!(d.moved("MOVE", "/box/dir/", "/box/renamed", false).await, StatusCode::CREATED);
    assert_eq!(d.prop("/box/renamed/sub/", "p").await.as_deref(), Some("sub"));
    // a DELETE takes them: a new file at the same place has none
    assert_eq!(d.status("DELETE", "/box/b.txt").await, StatusCode::NO_CONTENT);
    d.put("/box/b.txt", "new").await;
    assert_eq!(d.prop("/box/b.txt", "p").await, None);
    assert_eq!(d.status("DELETE", "/box/renamed/").await, StatusCode::NO_CONTENT);
    d.status("MKCOL", "/box/renamed").await;
    assert_eq!(d.prop("/box/renamed/", "p").await, None);
}

/// The keys of an S3 listing of `box`.
async fn s3_keys(c: &aws_sdk_s3::Client) -> Vec<String> {
    let out = c.list_objects_v2().bucket("box").send().await.unwrap();
    out.contents().iter().map(|o| o.key().unwrap().to_string()).collect()
}

// A folder that an S3 write made on the way goes when an S3 delete leaves
// it empty, unless a lock covers it. A WebDAV DELETE or MOVE that leaves it
// empty keeps it, as WebDAV clients expect; a folder that stays becomes an
// ordinary one, which S3 lists as `dir/`, so both show the same.
#[tokio::test]
async fn folders_made_on_the_way() {
    let (_s, c, d) = setup().await;
    let put = |key: &'static str| c.put_object().bucket("box").key(key).body(ByteStream::from_static(b"x")).send();
    put("gone/a.txt").await.unwrap();
    c.delete_object().bucket("box").key("gone/a.txt").send().await.unwrap();
    assert_eq!(d.status("PROPFIND", "/box/gone/").await, StatusCode::NOT_FOUND, "S3 leaves no empty prefix");

    put("deleted/a.txt").await.unwrap();
    assert_eq!(d.status("DELETE", "/box/deleted/a.txt").await, StatusCode::NO_CONTENT);
    assert_eq!(d.status("PROPFIND", "/box/deleted/").await, StatusCode::MULTI_STATUS);

    put("moved/b.txt").await.unwrap();
    assert_eq!(d.moved("MOVE", "/box/moved/b.txt", "/box/b.txt", false).await, StatusCode::CREATED);
    assert_eq!(d.status("PROPFIND", "/box/moved/").await, StatusCode::MULTI_STATUS);

    put("locked/c.txt").await.unwrap();
    let token = d.lock("/box/locked/", "0", None).await;
    c.delete_object().bucket("box").key("locked/c.txt").send().await.unwrap();
    assert_eq!(d.status("PROPFIND", "/box/locked/").await, StatusCode::MULTI_STATUS, "a locked folder stays");

    assert_eq!(s3_keys(&c).await, ["b.txt", "deleted/", "locked/", "moved/"]);
    // ordinary folders now: an S3 write and delete in them leaves them
    put("deleted/d.txt").await.unwrap();
    c.delete_object().bucket("box").key("deleted/d.txt").send().await.unwrap();
    assert_eq!(d.status("PROPFIND", "/box/deleted/").await, StatusCode::MULTI_STATUS);
    let _ = token;
}

// The media type of a version, by S3 and by WebDAV, as the command line
// chooses it: the client's Content-Type, else the current version's, else
// one guessed from the name.
#[tokio::test]
async fn media_types_as_the_command_line_chooses() {
    let (_s, c, d) = setup().await;
    let head = |key: &'static str| c.head_object().bucket("box").key(key).send();
    let r = d.req("PUT", "/box/a.txt").header("Content-Type", "text/markdown").body("#").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED);
    assert_eq!(head("a.txt").await.unwrap().content_type(), Some("text/markdown"));
    assert_eq!(d.put("/box/a.txt", "# again").await, StatusCode::NO_CONTENT);
    assert_eq!(head("a.txt").await.unwrap().content_type(), Some("text/markdown"), "the current version's");
    assert_eq!(d.put("/box/b.pdf", "%PDF").await, StatusCode::CREATED);
    assert_eq!(head("b.pdf").await.unwrap().content_type(), Some("application/pdf"), "from the name");
    // S3 the same way
    c.put_object().bucket("box").key("a.txt").body(ByteStream::from_static(b"s3")).send().await.unwrap();
    assert_eq!(head("a.txt").await.unwrap().content_type(), Some("text/markdown"));
    c.put_object().bucket("box").key("c.json").body(ByteStream::from_static(b"{}")).send().await.unwrap();
    assert_eq!(head("c.json").await.unwrap().content_type(), Some("application/json"));
    c.put_object()
        .bucket("box")
        .key("a.txt")
        .content_type("text/plain")
        .body(ByteStream::from_static(b"plain"))
        .send()
        .await
        .unwrap();
    assert_eq!(head("a.txt").await.unwrap().content_type(), Some("text/plain"));
}

// If-Match and If-None-Match of a PUT hold for the write itself: of many
// PUTs with `If-None-Match: *` to one new path at once, one makes the file
// and the others get 412.
#[tokio::test]
async fn conditional_puts_hold_for_the_write() {
    let (_s, _c, d) = setup().await;
    let body = vec![b'x'; 2 << 20];
    let tries = (0..12).map(|_| d.req("PUT", "/box/once.txt").header("If-None-Match", "*").body(body.clone()).send());
    let statuses: Vec<StatusCode> =
        futures::future::join_all(tries).await.into_iter().map(|r| r.unwrap().status()).collect();
    let made = statuses.iter().filter(|s| **s == StatusCode::CREATED).count();
    assert_eq!(made, 1, "{statuses:?}");
    assert!(statuses.iter().all(|s| *s == StatusCode::CREATED || *s == StatusCode::PRECONDITION_FAILED));
    // If-Match with another ETag
    let r = d.req("PUT", "/box/once.txt").header("If-Match", "\"other\"").body("y").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::PRECONDITION_FAILED);
}

// A WebDAV GET of a whole file checks the content against its hash, as an
// S3 GET does, over every chunk: damaged content ends the download short.
#[tokio::test]
async fn damaged_content_fails_a_webdav_download() {
    let (s, c, d) = setup().await;
    let large = vec![9u8; 9 << 20]; // three chunks
    c.put_object().bucket("box").key("large").body(ByteStream::from(large.clone())).send().await.unwrap();
    let r = d.req("GET", "/box/large").send().await.unwrap();
    assert_eq!(r.bytes().await.unwrap().len(), large.len());
    let conn = amqhora::rusqlite::Connection::open(s.data().join("box.amqhora")).unwrap();
    conn.execute("UPDATE blob_chunks SET data = zeroblob(length(data)) WHERE seq = 1", []).unwrap();
    let r = d.req("GET", "/box/large").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    let body = r.bytes().await;
    assert!(body.as_ref().map_or(true, |b| b.len() < large.len()), "a damaged file downloads in full");
}

// A file where a folder must be, and a folder where a file must be: 409, as
// S3 answers ObjectConflict.
#[tokio::test]
async fn files_and_folders_in_each_others_way() {
    let (_s, _c, d) = setup().await;
    assert_eq!(d.put("/box/f", "x").await, StatusCode::CREATED);
    assert_eq!(d.status("MKCOL", "/box/f/sub").await, StatusCode::CONFLICT);
    assert_eq!(d.put("/box/f/g", "x").await, StatusCode::CONFLICT);
    assert_eq!(d.status("MKCOL", "/box/dir").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/dir", "x").await, StatusCode::CONFLICT);
}

// A bucket that lowers its lock maximum cuts the locks taken before, counted
// from when each was taken.
#[tokio::test]
async fn a_lowered_maximum_cuts_locks_taken_before() {
    let (s, c, d) = setup().await;
    assert_eq!(d.put("/box/f", "x").await, StatusCode::CREATED);
    d.lock("/box/f", "0", Some("Second-3600")).await;
    let put = || c.put_object().bucket("box").key("f").body(ByteStream::from_static(b"y")).send();
    assert_eq!(code(put().await), "Locked");
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    ct.properties().set("amqhorad.max_lock_seconds", "1").unwrap();
    drop(ct);
    tokio::time::sleep(std::time::Duration::from_millis(1100)).await;
    put().await.unwrap();
    assert_eq!(d.put("/box/f", "z").await, StatusCode::NO_CONTENT);
}

/// Opens a bucket's container next to the server, as another program would.
fn container(s: &Server, bucket: &str) -> amqhora::Container {
    amqhora::Container::open(s.data().join(format!("{bucket}.amqhora")), amqhora::OpenOptions::new()).unwrap()
}

// A PUT with an empty body onto a file writes an empty version, as S3's
// PutObject does.
#[tokio::test]
async fn an_empty_put_writes_an_empty_version() {
    let (_s, c, d) = setup().await;
    assert_eq!(d.put("/box/a.txt", "hello").await, StatusCode::CREATED);
    assert_eq!(d.put("/box/a.txt", "").await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/a.txt").await, (StatusCode::OK, String::new()));
    let (versions, _) = history(&c, "a.txt").await;
    assert_eq!(versions.len(), 2);
    let head = c.head_object().bucket("box").key("a.txt").send().await.unwrap();
    assert_eq!(head.content_length(), Some(0));
}

// A DELETE of a folder moves it to the trash as one item with all inside,
// as `amqhora rm -r` does: restoring the folder brings back its files. So
// does a COPY or MOVE with `Overwrite: T` onto a folder. A DELETE of a
// folder with something protected inside, or of a bucket, changes nothing.
#[tokio::test]
async fn a_folder_goes_to_the_trash_whole() {
    let (s, c, d) = setup().await;
    for key in ["f/a.txt", "f/sub/b.txt", "g/c.txt", "h/x.txt"] {
        c.put_object().bucket("box").key(key).body(ByteStream::from_static(b"x")).send().await.unwrap();
    }
    let ct = container(&s, "box");
    let ids = |paths: &[&str]| paths.iter().map(|p| ct.node_at(p).unwrap().id).collect::<Vec<_>>();
    let f = ids(&["f", "f/a.txt", "f/sub", "f/sub/b.txt"]);
    assert_eq!(d.status("DELETE", "/box/f/").await, StatusCode::NO_CONTENT);
    let trashed =
        |ids: &[amqhora::Id]| ids.iter().map(|&id| ct.node(id).unwrap().deleted_at.is_some()).collect::<Vec<_>>();
    assert_eq!(trashed(&f), vec![true, false, false, false], "only the folder itself is soft-deleted");
    ct.trash().restore(f[0]).unwrap();
    assert_eq!(d.get("/box/f/sub/b.txt").await, (StatusCode::OK, "x".into()));

    let g = ids(&["g", "g/c.txt"]);
    assert_eq!(d.moved("COPY", "/box/h/", "/box/g/", true).await, StatusCode::NO_CONTENT);
    assert_eq!(trashed(&g), vec![true, false]);
    let g = ids(&["g", "g/x.txt"]);
    assert_eq!(d.moved("MOVE", "/box/f/", "/box/g/", true).await, StatusCode::NO_CONTENT);
    assert_eq!(trashed(&g), vec![true, false]);
    assert_eq!(d.get("/box/g/sub/b.txt").await.1, "x");

    // something protected inside keeps the folder, all of it
    ct.set_deletable(ct.node_at("h/x.txt").unwrap().id, false).unwrap();
    c.put_object().bucket("box").key("h/y.txt").body(ByteStream::from_static(b"y")).send().await.unwrap();
    assert_eq!(d.status("DELETE", "/box/h/").await, StatusCode::FORBIDDEN);
    assert_eq!(d.get("/box/h/y.txt").await, (StatusCode::OK, "y".into()));
    assert_eq!(d.status("DELETE", "/box/").await, StatusCode::FORBIDDEN);
    assert_eq!(d.get("/box/h/x.txt").await, (StatusCode::OK, "x".into()));
}

// A COPY or MOVE with `Overwrite: T` that would fail once its destination
// went to the trash is refused before: the destination stays where it is.
#[tokio::test]
async fn a_refused_copy_or_move_leaves_the_destination() {
    let (s, c, d) = setup().await;
    c.create_bucket().bucket("other").send().await.unwrap();
    // a deep folder whose copy or move would nest too deep
    let deep = "d/".repeat(249);
    let mut keys = vec!["a/b/x.txt".to_string(), "s/1/2/3/4/5/6/x.txt".into(), format!("{deep}t/x.txt")];
    keys.extend(["dest.txt".into(), "p.txt".into()]);
    for key in &keys {
        c.put_object().bucket("box").key(key).body(ByteStream::from_static(b"kept")).send().await.unwrap();
    }
    c.put_object().bucket("other").key("p.txt").body(ByteStream::from_static(b"p")).send().await.unwrap();
    let theirs = container(&s, "other");
    theirs.set_deletable(theirs.node_at("p.txt").unwrap().id, false).unwrap();
    let forbidden = StatusCode::FORBIDDEN;
    // a protected source cannot leave its bucket
    assert_eq!(d.moved("MOVE", "/other/p.txt", "/box/dest.txt", true).await, forbidden);
    // a folder cannot move into itself, onto a folder in it or to a new one
    assert_eq!(d.moved("MOVE", "/box/a/", "/box/a/b/", true).await, forbidden);
    assert_eq!(d.moved("MOVE", "/box/a/", "/box/a/b/new/", false).await, forbidden);
    // the destination holds the source
    assert_eq!(d.moved("MOVE", "/box/a/b/x.txt", "/box/a/", true).await, forbidden);
    assert_eq!(d.moved("COPY", "/box/a/b/x.txt", "/box/a/", true).await, forbidden);
    // more than 255 levels deep
    assert_eq!(d.moved("MOVE", "/box/s/", &format!("/box/{deep}t/"), true).await, forbidden);
    assert_eq!(d.moved("COPY", "/box/s/", &format!("/box/{deep}t/"), true).await, forbidden);
    for key in &keys {
        assert_eq!(d.get(&format!("/box/{key}")).await, (StatusCode::OK, "kept".into()), "{key}");
    }
    let versions = c.list_object_versions().bucket("box").send().await.unwrap();
    assert!(versions.delete_markers().is_empty(), "{:?}", versions.delete_markers());
    assert_eq!(d.get("/other/p.txt").await.1, "p");
}

// The top, `/dav/`, lists the buckets and is no folder: a COPY or MOVE from
// it or onto it is refused and changes nothing.
#[tokio::test]
async fn copy_and_move_leave_the_top_alone() {
    let (_s, _c, d) = setup().await;
    d.put("/box/f", "F").await;
    for (method, from, to) in [("COPY", "/", "/box/all"), ("MOVE", "/", "/box/all"), ("COPY", "/box/f", "/")] {
        for overwrite in [false, true] {
            assert_eq!(d.moved(method, from, to, overwrite).await, StatusCode::FORBIDDEN, "{method} {from} {to}");
        }
    }
    assert_eq!(d.moved("MOVE", "/box/f", "/", true).await, StatusCode::FORBIDDEN);
    assert_eq!(d.moved("COPY", "/box/f", "", true).await, StatusCode::FORBIDDEN);
    assert_eq!(d.list("/").await, ["/dav/", "/dav/box/"]);
    assert_eq!(d.list("/box/").await, ["/dav/box/", "/dav/box/f"]);
    assert_eq!(d.get("/box/f").await.1, "F");
}

impl Dav {
    /// A COPY with `Depth: 0`.
    async fn copy_flat(&self, from: &str, to: &str, overwrite: bool) -> StatusCode {
        let r = self
            .req("COPY", from)
            .header("Destination", format!("{}{to}", self.base))
            .header("Overwrite", if overwrite { "T" } else { "F" })
            .header("Depth", "0")
            .send()
            .await
            .unwrap();
        r.status()
    }
}

// A COPY of a folder onto a bucket that does not exist makes the bucket:
// with what is inside (`Depth: infinity`) or empty (`Depth: 0`), and with
// the folder's dead properties on its root folder. No COPY replaces a
// bucket that exists.
#[tokio::test]
async fn a_copy_onto_a_new_bucket_makes_it() {
    let (_s, c, d) = setup().await;
    c.create_bucket().bucket("other").send().await.unwrap();
    d.put("/other/kept.txt", "K").await;
    d.status("MKCOL", "/box/dir").await;
    d.status("MKCOL", "/box/dir/sub").await;
    d.put("/box/dir/a.txt", "A").await;
    d.put("/box/dir/sub/b.txt", "B").await;
    d.proppatch("/box/dir/", "<x:p>dir</x:p>", "").await;
    d.proppatch("/box/dir/a.txt", "<x:p>a</x:p>", "").await;

    assert_eq!(d.moved("COPY", "/box/dir/", "/whole/", false).await, StatusCode::CREATED);
    assert_eq!(d.list("/whole/").await, ["/dav/whole/", "/dav/whole/a.txt", "/dav/whole/sub/"]);
    assert_eq!(d.get("/whole/sub/b.txt").await.1, "B");
    assert_eq!(d.prop("/whole/", "p").await.as_deref(), Some("dir"));
    assert_eq!(d.prop("/whole/a.txt", "p").await.as_deref(), Some("a"));
    let listed = c.list_objects_v2().bucket("whole").send().await.unwrap();
    let keys: Vec<_> = listed.contents().iter().map(|o| o.key().unwrap()).collect();
    assert_eq!(keys, ["a.txt", "sub/", "sub/b.txt"]);

    assert_eq!(d.copy_flat("/box/dir/", "/bare/", false).await, StatusCode::CREATED);
    assert_eq!(d.list("/bare/").await, ["/dav/bare/"]);
    assert_eq!(d.prop("/bare/", "p").await.as_deref(), Some("dir"));

    // a bucket that exists stays as it is
    assert_eq!(d.moved("COPY", "/box/dir/", "/other/", false).await, StatusCode::PRECONDITION_FAILED);
    let r = d
        .req("COPY", "/box/dir/")
        .header("Destination", format!("{}/other/", d.base))
        .header("Overwrite", "T")
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::MULTI_STATUS);
    assert!(r.text().await.unwrap().contains("403 Forbidden"));
    assert_eq!(d.list("/other/").await, ["/dav/other/", "/dav/other/kept.txt"]);
    assert_eq!(d.prop("/other/", "p").await, None);
}

// A COPY with `Depth: 0` copies a folder without what is inside: a new
// folder with the source's dead properties, or, onto a folder that exists,
// the dead properties alone, which replace the destination's. An encrypted
// bucket keeps none, so a copy from it takes the destination's away.
#[tokio::test]
async fn a_copy_of_depth_0_copies_a_folder_alone() {
    let s = Server::start_with(|c| {
        c.passwords.insert("vault".into(), "correct horse".into());
    })
    .await;
    let c = s.client();
    let d = Dav::new(&s);
    for b in ["box", "vault"] {
        c.create_bucket().bucket(b).send().await.unwrap();
        d.status("MKCOL", &format!("/{b}/dir")).await;
        d.put(&format!("/{b}/dir/a.txt"), "A").await;
    }
    d.proppatch("/box/dir/", "<x:p>dir</x:p>", "").await;

    assert_eq!(d.copy_flat("/box/dir/", "/box/flat", false).await, StatusCode::CREATED);
    assert_eq!(d.list("/box/flat/").await, ["/dav/box/flat/"]);
    assert_eq!(d.prop("/box/flat/", "p").await.as_deref(), Some("dir"));

    // onto a folder that exists: its dead properties become the source's,
    // what it holds stays
    d.status("MKCOL", "/box/dst").await;
    d.put("/box/dst/mine.txt", "M").await;
    d.proppatch("/box/dst/", "<x:old>o</x:old>", "").await;
    assert_eq!(d.copy_flat("/box/dir/", "/box/dst/", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.prop("/box/dst/", "p").await.as_deref(), Some("dir"));
    assert_eq!(d.prop("/box/dst/", "old").await, None);
    assert_eq!(d.get("/box/dst/mine.txt").await.1, "M");

    // into an encrypted bucket nothing arrives; from one, nothing does
    // either, and the destination's go
    d.status("MKCOL", "/vault/dst").await;
    assert_eq!(d.copy_flat("/box/dir/", "/vault/dst/", true).await, StatusCode::NO_CONTENT);
    assert!(node_properties(&s, "vault", "").iter().all(|(k, _)| !k.starts_with("amqhorad.dav.")));
    assert_eq!(d.copy_flat("/vault/dir/", "/box/dst/", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.prop("/box/dst/", "p").await, None);
    assert_eq!(d.get("/box/dst/mine.txt").await.1, "M");
}

// A GET of several ranges reads the first from the start, then seeks to
// the others: each part holds its own bytes.
#[tokio::test]
async fn several_ranges_in_one_get() {
    let (_s, _c, d) = setup().await;
    d.put("/box/f", "0123456789").await;
    let r = d.req("GET", "/box/f").header("Range", "bytes=0-1,5-6,8-9").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::PARTIAL_CONTENT);
    let kind = r.headers()["content-type"].to_str().unwrap().to_string();
    assert!(kind.starts_with("multipart/byteranges"), "{kind}");
    let body = r.text().await.unwrap().replace("\r\n", "\n");
    let mut at = 0;
    for (range, bytes) in [("0-1", "01"), ("5-6", "56"), ("8-9", "89")] {
        let part = format!("Content-Range: bytes {range}/10\nContent-Type: application/octet-stream\n\n{bytes}\n");
        let found = body[at..].find(&part).unwrap_or_else(|| panic!("{range} in {body}"));
        at += found + part.len();
    }
}

// The server keeps no quota: a PROPFIND for the quota properties finds
// none.
#[tokio::test]
async fn no_quota() {
    let (_s, _c, d) = setup().await;
    let xml = d.propfind("/box/", "<D:prop><D:quota-available-bytes/><D:quota-used-bytes/></D:prop>").await;
    let doc = xmltree::Element::parse(xml.as_bytes()).unwrap();
    let response = doc.get_child("response").unwrap();
    let propstats: Vec<_> =
        response.children.iter().filter_map(|n| n.as_element()).filter(|e| e.name == "propstat").collect();
    assert_eq!(propstats.len(), 1, "{xml}");
    assert!(propstats[0].get_child("status").unwrap().get_text().unwrap().contains(" 404"), "{xml}");
    let names: Vec<_> = propstats[0]
        .get_child("prop")
        .unwrap()
        .children
        .iter()
        .filter_map(|n| n.as_element())
        .map(|e| e.name.as_str())
        .collect();
    assert_eq!(names, ["quota-available-bytes", "quota-used-bytes"]);
}
