//! Copies carry what the command line's `cp` carries within a container,
//! plus the server's own S3 headers, over S3 and WebDAV, within a bucket
//! and between buckets.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;
use reqwest::{Method, StatusCode};

const PNG: &[u8] = b"\x89PNG\r\n\x1a\n0000";

/// Opens a bucket's container next to the server, as another program would.
fn container(s: &Server, bucket: &str) -> amqhora::Container {
    amqhora::Container::open(s.data().join(format!("{bucket}.amqhora")), amqhora::OpenOptions::new()).unwrap()
}

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start_with(|c| {
        c.passwords.insert("vault".into(), "correct horse".into());
    })
    .await;
    let c = s.client();
    for b in ["box", "other", "vault"] {
        c.create_bucket().bucket(b).send().await.unwrap();
    }
    c.put_object()
        .bucket("box")
        .key("dir/a.txt")
        .content_type("text/markdown")
        .cache_control("no-cache")
        .metadata("owner", "ann")
        .body(ByteStream::from_static(b"# A"))
        .send()
        .await
        .unwrap();
    let ct = container(&s, "box");
    let a = ct.node_at("dir/a.txt").unwrap().id;
    ct.node_properties().set(a, "app.tag", "blue").unwrap();
    ct.node_properties().set(a, "amqhorad.dav.<x:p xmlns:x=\"urn:x\"/>", "dead").unwrap();
    ct.set_keep_copies(a, Some(3)).unwrap();
    ct.previews().set(a, PNG, 64).unwrap();
    ct.set_deletable(a, false).unwrap();
    (s, c)
}

/// What a copy carries of `dir/a.txt`, as found at `key` of `bucket`.
fn carried(s: &Server, bucket: &str, key: &str) -> (Option<String>, Option<String>, Option<u64>, usize, bool) {
    let ct = container(s, bucket);
    let n = ct.node_at(key).unwrap();
    let props = ct.node_properties();
    (
        props.get(n.id, "app.tag").unwrap(),
        props.get(n.id, "amqhorad.dav.<x:p xmlns:x=\"urn:x\"/>").unwrap(),
        n.keep_copies,
        ct.previews().all(n.id).unwrap().len(),
        n.is_deletable,
    )
}

fn dav(s: &Server, method: &str, from: &str, to: &str) -> reqwest::RequestBuilder {
    reqwest::Client::new()
        .request(Method::from_bytes(method.as_bytes()).unwrap(), format!("{}/dav{from}", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .header("Destination", format!("{}/dav{to}", s.url()))
}

async fn headers(c: &aws_sdk_s3::Client, bucket: &str, key: &str) -> (Option<String>, Option<String>, Option<String>) {
    let h = c.head_object().bucket(bucket).key(key).send().await.unwrap();
    (
        h.content_type().map(String::from),
        h.cache_control().map(String::from),
        h.metadata().and_then(|m| m.get("owner").cloned()),
    )
}

fn full() -> (Option<String>, Option<String>, Option<String>) {
    (Some("text/markdown".into()), Some("no-cache".into()), Some("ann".into()))
}

#[tokio::test]
async fn copy_object_carries_what_cp_carries() {
    let (s, c) = setup().await;
    let all = (Some("blue".into()), Some("dead".into()), Some(3), 1, false);
    c.copy_object().bucket("box").key("b.txt").copy_source("box/dir/a.txt").send().await.unwrap();
    assert_eq!(headers(&c, "box", "b.txt").await, full());
    assert_eq!(carried(&s, "box", "b.txt"), all);
    c.copy_object().bucket("other").key("deep/b.txt").copy_source("box/dir/a.txt").send().await.unwrap();
    assert_eq!(headers(&c, "other", "deep/b.txt").await, full());
    assert_eq!(carried(&s, "other", "deep/b.txt"), all);
}

#[tokio::test]
async fn webdav_copy_carries_the_same() {
    let (s, c) = setup().await;
    let all = (Some("blue".into()), Some("dead".into()), Some(3), 1, false);
    let r = dav(&s, "COPY", "/box/dir/a.txt", "/box/w.txt").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED);
    assert_eq!(headers(&c, "box", "w.txt").await, full());
    assert_eq!(carried(&s, "box", "w.txt"), all);
    let r = dav(&s, "COPY", "/box/dir/a.txt", "/other/w.txt").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED);
    assert_eq!(headers(&c, "other", "w.txt").await, full());
    assert_eq!(carried(&s, "other", "w.txt"), all);
    // a folder, whole
    let r = dav(&s, "COPY", "/box/dir/", "/other/dir/").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED);
    assert_eq!(headers(&c, "other", "dir/a.txt").await, full());
    assert_eq!(carried(&s, "other", "dir/a.txt"), all);
}

// Onto an existing file, an S3 copy is a new version of it, as the command
// line's `cp -f` onto a file: the file keeps its history and properties.
#[tokio::test]
async fn copy_object_onto_a_file_is_a_new_version() {
    let (s, c) = setup().await;
    c.put_object().bucket("box").key("t.txt").body(ByteStream::from_static(b"old")).send().await.unwrap();
    let ct = container(&s, "box");
    ct.node_properties().set(ct.node_at("t.txt").unwrap().id, "app.own", "yes").unwrap();
    c.copy_object().bucket("box").key("t.txt").copy_source("box/dir/a.txt").send().await.unwrap();
    let out = c.get_object().bucket("box").key("t.txt").send().await.unwrap();
    assert_eq!(out.content_type(), Some("text/markdown"));
    assert_eq!(out.metadata().and_then(|m| m.get("owner")).map(String::as_str), Some("ann"));
    assert_eq!(out.body.collect().await.unwrap().into_bytes().as_ref(), b"# A");
    let versions = c.list_object_versions().bucket("box").prefix("t.txt").send().await.unwrap();
    assert_eq!(versions.versions().len(), 2);
    let n = ct.node_at("t.txt").unwrap();
    assert_eq!(ct.node_properties().get(n.id, "app.own").unwrap().as_deref(), Some("yes"));
}

// An encrypted bucket keeps no headers and no dead properties: a copy into
// it drops them, over S3 and WebDAV alike; headers given for the copy are
// refused, as for a PUT.
#[tokio::test]
async fn copies_into_an_encrypted_bucket_drop_the_headers() {
    let (s, c) = setup().await;
    c.copy_object().bucket("vault").key("a.txt").copy_source("box/dir/a.txt").send().await.unwrap();
    assert_eq!(headers(&c, "vault", "a.txt").await, (Some("text/markdown".into()), None, None));
    let r = dav(&s, "COPY", "/box/dir/a.txt", "/vault/w.txt").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED);
    assert_eq!(headers(&c, "vault", "w.txt").await, (Some("text/markdown".into()), None, None));
    let r = c
        .copy_object()
        .bucket("vault")
        .key("b.txt")
        .copy_source("box/dir/a.txt")
        .metadata_directive(aws_sdk_s3::types::MetadataDirective::Replace)
        .metadata("owner", "bob")
        .send()
        .await;
    assert_eq!(code(r), "NotImplemented");
    let got = c.get_object().bucket("vault").key("w.txt").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"# A");
}

// A MOVE of a folder to another bucket copies it whole, then the source
// goes to the trash; if the source cannot go, the copy goes again.
#[tokio::test]
async fn webdav_move_of_a_folder_across_buckets() {
    let (s, c) = setup().await;
    // dir/a.txt may not be deleted: the source stays, and so no copy
    let r = dav(&s, "MOVE", "/box/dir/", "/other/dir/").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::FORBIDDEN);
    assert!(container(&s, "other").node_at("dir").is_err(), "a failed move leaves no copy");
    assert_eq!(headers(&c, "box", "dir/a.txt").await, full());

    let ct = container(&s, "box");
    ct.set_deletable(ct.node_at("dir/a.txt").unwrap().id, true).unwrap();
    let r = dav(&s, "MOVE", "/box/dir/", "/other/moved/").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED);
    assert_eq!(headers(&c, "other", "moved/a.txt").await, full());
    let moved = carried(&s, "other", "moved/a.txt");
    assert_eq!(moved, (Some("blue".into()), Some("dead".into()), Some(3), 1, true));
    assert!(ct.node_at("dir").is_err());
}

// Two MOVEs between the same two files in opposite directions at once:
// each takes both keys in the same order, so neither waits for the other.
#[tokio::test]
async fn crossing_moves_do_not_wait_for_each_other() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    for round in 0..20 {
        for k in ["a", "b"] {
            c.put_object().bucket("box").key(k).body(ByteStream::from_static(b"x")).send().await.unwrap();
        }
        let there = dav(&s, "MOVE", "/box/a", "/box/b").header("Overwrite", "T").send();
        let back = dav(&s, "MOVE", "/box/b", "/box/a").header("Overwrite", "T").send();
        let both = tokio::time::timeout(std::time::Duration::from_secs(10), futures::future::join(there, back));
        let (x, y) = both.await.unwrap_or_else(|_| panic!("round {round}: the moves wait for each other"));
        assert!(x.unwrap().status().as_u16() < 500);
        assert!(y.unwrap().status().as_u16() < 500);
    }
}

// A copy has the ETag of the version it copies, also one that is not the
// MD5 of its content (a multipart upload's): within a bucket, into another
// bucket and onto an existing file alike.
#[tokio::test]
async fn copies_carry_the_version_etag() {
    use aws_sdk_s3::types::{CompletedMultipartUpload, CompletedPart};
    let (_s, c) = setup().await;
    let up = c.create_multipart_upload().bucket("box").key("mp").send().await.unwrap();
    let id = up.upload_id().unwrap();
    let body = ByteStream::from_static(b"in one part");
    let part = c.upload_part().bucket("box").key("mp").upload_id(id).part_number(1).body(body).send().await.unwrap();
    let parts = CompletedMultipartUpload::builder()
        .parts(CompletedPart::builder().part_number(1).e_tag(part.e_tag().unwrap()).build())
        .build();
    let done = c.complete_multipart_upload().bucket("box").key("mp").upload_id(id).multipart_upload(parts);
    let etag = done.send().await.unwrap().e_tag().unwrap().to_string();
    assert!(etag.ends_with("-1\""), "{etag}");
    c.put_object().bucket("other").key("there").body(ByteStream::from_static(b"old")).send().await.unwrap();
    for (bucket, key) in [("box", "new"), ("other", "new"), ("other", "there")] {
        let copied = c.copy_object().bucket(bucket).key(key).copy_source("box/mp").send().await.unwrap();
        assert_eq!(copied.copy_object_result().unwrap().e_tag(), Some(etag.as_str()), "{bucket}/{key}");
        let head = c.head_object().bucket(bucket).key(key).send().await.unwrap();
        assert_eq!(head.e_tag(), Some(etag.as_str()), "{bucket}/{key}");
    }
}
