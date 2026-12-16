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
    // nor can a file live next to the buckets
    assert_eq!(d.put("/top.txt", "x").await, StatusCode::CONFLICT);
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
    assert_eq!(versions.versions().len(), 2);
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
    assert_eq!(d.moved("MOVE", "/box/renamed", "/other/renamed", false).await, StatusCode::FORBIDDEN);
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

// A MOVE or COPY onto an existing file writes a new version of it, which
// keeps its history, instead of moving it to the trash first. A MOVE then
// moves its source to the trash.
#[tokio::test]
async fn move_and_copy_onto_a_file_add_a_version() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    let d = Dav::new(&s);
    assert_eq!(d.put("/box/target.txt", "first").await, StatusCode::CREATED);
    let (before, _) = history(&c, "target.txt").await;
    assert_eq!(before.len(), 1);

    assert_eq!(d.put("/box/copy-me.txt", "copied").await, StatusCode::CREATED);
    assert_eq!(d.moved("COPY", "/box/copy-me.txt", "/box/target.txt", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/target.txt").await.1, "copied");
    let (after, deleted) = history(&c, "target.txt").await;
    assert_eq!(after.len(), 2, "{after:?}");
    assert_eq!(after[1], before[0], "the old version stays");
    assert!(!deleted);
    assert_eq!(d.get("/box/copy-me.txt").await.1, "copied");

    assert_eq!(d.put("/box/temp.tmp", "saved").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/temp.tmp", "/box/target.txt", true).await, StatusCode::NO_CONTENT);
    assert_eq!(d.get("/box/target.txt").await.1, "saved");
    let (after, deleted) = history(&c, "target.txt").await;
    assert_eq!(after.len(), 3);
    assert!(!deleted, "the target never went to the trash");
    assert_eq!(d.get("/box/temp.tmp").await.0, StatusCode::NOT_FOUND);
    assert!(history(&c, "temp.tmp").await.1, "the source is in the trash");

    // Overwrite: F still refuses
    assert_eq!(d.put("/box/other.txt", "o").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/other.txt", "/box/target.txt", false).await, StatusCode::PRECONDITION_FAILED);
}

// A locked destination takes the new version only with its lock token, as
// an editor saves: write a temporary file, then MOVE it onto the document.
#[tokio::test]
async fn move_onto_a_locked_file_needs_its_token() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    let d = Dav::new(&s);
    assert_eq!(d.put("/box/doc.txt", "v1").await, StatusCode::CREATED);
    let body = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#;
    let r = d.req("LOCK", "/box/doc.txt").body(body).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    let token = r.headers()["lock-token"].to_str().unwrap().trim_matches(['<', '>']).to_string();
    assert_eq!(d.put("/box/doc.tmp", "v2").await, StatusCode::CREATED);
    assert_eq!(d.moved("MOVE", "/box/doc.tmp", "/box/doc.txt", true).await, StatusCode::LOCKED);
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
    assert_eq!(history(&c, "doc.txt").await.0.len(), 2);
    // the lock stays on the document
    assert_eq!(d.put("/box/doc.txt", "v3").await, StatusCode::LOCKED);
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
