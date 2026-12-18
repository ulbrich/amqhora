//! Objects: a key is a path, an object a file, a PUT a new version.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;

const MD5_HELLO: &str = "\"5d41402abc4b2a76b9719d911017c592\""; // md5("hello")

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    (s, c)
}

async fn put(c: &aws_sdk_s3::Client, key: &str, body: &[u8]) -> aws_sdk_s3::operation::put_object::PutObjectOutput {
    c.put_object().bucket("box").key(key).body(ByteStream::from(body.to_vec())).send().await.unwrap()
}

async fn get(c: &aws_sdk_s3::Client, key: &str) -> Vec<u8> {
    let out = c.get_object().bucket("box").key(key).send().await.unwrap();
    out.body.collect().await.unwrap().into_bytes().to_vec()
}

/// Opens the bucket's container next to the server, as another program would.
fn container(s: &Server) -> amqhora::Container {
    amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap()
}

#[tokio::test]
async fn put_get_head() {
    let (s, c) = setup().await;
    let out = c
        .put_object()
        .bucket("box")
        .key("notes/2026/plan.md")
        .content_type("text/markdown; charset=utf-8")
        .body(ByteStream::from_static(b"hello"))
        .send()
        .await
        .unwrap();
    assert_eq!(out.e_tag(), Some(MD5_HELLO));
    let got = c.get_object().bucket("box").key("notes/2026/plan.md").send().await.unwrap();
    assert_eq!(got.e_tag(), Some(MD5_HELLO));
    assert_eq!(got.content_type(), Some("text/markdown; charset=utf-8"));
    assert_eq!(got.content_length(), Some(5));
    assert!(got.last_modified().is_some());
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"hello");
    let head = c.head_object().bucket("box").key("notes/2026/plan.md").send().await.unwrap();
    assert_eq!((head.content_length(), head.e_tag()), (Some(5), Some(MD5_HELLO)));
    // it is a file in folders of the container
    let ct = container(&s);
    let n = ct.node_at("notes/2026/plan.md").unwrap();
    assert_eq!(ct.read(n.id).unwrap().unwrap(), b"hello");
    assert!(ct.node_at("notes/2026").unwrap().kind == amqhora::Kind::Folder);
}

#[tokio::test]
async fn put_again_writes_a_new_version() {
    let (s, c) = setup().await;
    put(&c, "a.txt", b"one").await;
    put(&c, "a.txt", b"two").await;
    assert_eq!(get(&c, "a.txt").await, b"two");
    let ct = container(&s);
    let n = ct.node_at("a.txt").unwrap();
    let labels: Vec<String> = ct.versions(n.id).unwrap().into_iter().map(|v| v.label).collect();
    assert_eq!(labels, ["1", "2"], "every version is kept");
}

#[tokio::test]
async fn content_types() {
    let (_s, c) = setup().await;
    put(&c, "none", b"x").await;
    let head = c.head_object().bucket("box").key("none").send().await.unwrap();
    assert_eq!(head.content_type(), Some("application/octet-stream"));
    // a type the format refuses is stored as the default
    c.put_object()
        .bucket("box")
        .key("odd")
        .content_type("nonsense")
        .body(ByteStream::from_static(b"x"))
        .send()
        .await
        .unwrap();
    let head = c.head_object().bucket("box").key("odd").send().await.unwrap();
    assert_eq!(head.content_type(), Some("application/octet-stream"));
}

#[tokio::test]
async fn missing_objects() {
    let (_s, c) = setup().await;
    assert_eq!(code(c.get_object().bucket("box").key("nope").send().await), "NoSuchKey");
    assert_eq!(code(c.head_object().bucket("box").key("nope").send().await), "NotFound");
    assert_eq!(code(c.get_object().bucket("nobox").key("a").send().await), "NoSuchBucket");
    put(&c, "dir/a.txt", b"x").await;
    // a folder is not an object
    assert_eq!(code(c.get_object().bucket("box").key("dir").send().await), "NoSuchKey");
}

#[tokio::test]
async fn keys_the_format_refuses() {
    let (_s, c) = setup().await;
    for key in ["a//b", "a/./b", "../x", "a/../b", "ctl\u{1}x", "/lead", &format!("{}/x", "n".repeat(256))] {
        let r = c.put_object().bucket("box").key(key).body(ByteStream::from_static(b"x")).send().await;
        assert_eq!(code(r), "InvalidObjectName", "{key:?}");
    }
}

// S3 allows `a` and `a/b` at once; a container cannot.
#[tokio::test]
async fn a_file_and_a_folder_of_one_name() {
    let (_s, c) = setup().await;
    put(&c, "a", b"x").await;
    let r = c.put_object().bucket("box").key("a/b").body(ByteStream::from_static(b"x")).send().await;
    assert_eq!(code(r), "ObjectConflict");
    put(&c, "d/e", b"x").await;
    let r = c.put_object().bucket("box").key("d").body(ByteStream::from_static(b"x")).send().await;
    assert_eq!(code(r), "ObjectConflict");
}

#[tokio::test]
async fn folder_markers() {
    let (s, c) = setup().await;
    put(&c, "empty/", b"").await;
    assert!(container(&s).node_at("empty").unwrap().kind == amqhora::Kind::Folder);
    assert_eq!(get(&c, "empty/").await, b"");
    let r = c.put_object().bucket("box").key("full/").body(ByteStream::from_static(b"x")).send().await;
    assert_eq!(code(r), "InvalidArgument", "a folder marker has no content");
}

// Deleting moves to the trash; folders a PUT made go when they are empty.
#[tokio::test]
async fn delete_moves_to_the_trash() {
    let (s, c) = setup().await;
    put(&c, "keep/", b"").await;
    put(&c, "keep/x/y/a.txt", b"a").await;
    put(&c, "keep/x/b.txt", b"b").await;
    c.delete_object().bucket("box").key("keep/x/y/a.txt").send().await.unwrap();
    assert_eq!(code(c.get_object().bucket("box").key("keep/x/y/a.txt").send().await), "NoSuchKey");
    let ct = container(&s);
    assert!(ct.node_at("keep/x/y").is_err(), "the empty folder a PUT made is gone");
    assert!(ct.node_at("keep/x").is_ok(), "a folder with something in it stays");
    drop(ct);
    c.delete_object().bucket("box").key("keep/x/b.txt").send().await.unwrap();
    let ct = container(&s);
    assert!(ct.node_at("keep/x").is_err());
    assert!(ct.node_at("keep").is_ok(), "a folder made on purpose stays");
    drop(ct);
    // deleting what is not there succeeds, as in S3
    c.delete_object().bucket("box").key("nope").send().await.unwrap();
    // a bucket whose objects are all in the trash may be deleted
    c.delete_object().bucket("box").key("keep/").send().await.unwrap();
    c.delete_bucket().bucket("box").send().await.unwrap();
}

#[tokio::test]
async fn delete_bucket_with_objects_fails() {
    let (_s, c) = setup().await;
    put(&c, "a.txt", b"x").await;
    assert_eq!(code(c.delete_bucket().bucket("box").send().await), "BucketNotEmpty");
}

#[tokio::test]
async fn large_objects_stream() {
    let (_s, c) = setup().await;
    let big: Vec<u8> = (0..9_000_000u32).map(|i| (i % 251) as u8).collect();
    put(&c, "big.bin", &big).await;
    assert_eq!(get(&c, "big.bin").await, big);
}

// A file the library wrote without the server has an ETag from its hash.
#[tokio::test]
async fn files_written_by_others() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("box.amqhora");
    let ct = amqhora::Container::create(&path, amqhora::CreateOptions::new()).unwrap();
    let f = ct.create_file(amqhora::Id::ROOT, "empty.txt", amqhora::FileOptions::new()).unwrap();
    ct.create_file(
        amqhora::Id::ROOT,
        "x.txt",
        amqhora::FileOptions::new().content(b"hello").version(amqhora::VersionOptions::new().media_type("text/plain")),
    )
    .unwrap();
    let hash = ct.version(ct.node(ct.node_at("x.txt").unwrap().id).unwrap().head.unwrap()).unwrap().hash;
    let _ = f;
    ct.close().unwrap();
    let s = Server::start_in(dir).await;
    let c = s.client();
    let head = c.head_object().bucket("box").key("x.txt").send().await.unwrap();
    assert_eq!(head.e_tag(), Some(format!("\"{}\"", &hash.to_string()[..32]).as_str()));
    let empty = c.get_object().bucket("box").key("empty.txt").send().await.unwrap();
    assert_eq!(empty.content_length(), Some(0));
    assert_eq!(empty.e_tag(), Some("\"d41d8cd98f00b204e9800998ecf8427e\""));
}

/// Damages the first chunk of every blob, as a broken disk might, with the
/// same length so that only the hash notices.
fn damage(s: &Server) {
    let conn = amqhora::rusqlite::Connection::open(s.data().join("box.amqhora")).unwrap();
    conn.execute("UPDATE blob_chunks SET data = zeroblob(length(data)) WHERE seq = 0", []).unwrap();
}

#[tokio::test]
async fn damaged_content_fails_the_download() {
    let (s, c) = setup().await;
    let small = vec![7u8; 1000];
    let large = vec![9u8; 3 << 20]; // hashed on a task of its own
    put(&c, "small", &small).await;
    put(&c, "large", &large).await;
    assert_eq!(get(&c, "large").await, large);
    damage(&s);
    for key in ["small", "large"] {
        let out = c.get_object().bucket("box").key(key).send().await.unwrap();
        let body = out.body.collect().await;
        assert!(body.is_err(), "{key}: a damaged object downloads in full");
    }
    // a range is not checked against the hash
    let out = c.get_object().bucket("box").key("small").range("bytes=0-3").send().await.unwrap();
    assert_eq!(out.body.collect().await.unwrap().into_bytes().as_ref(), [0, 0, 0, 0]);
}

// A body shorter than its Content-Length is the client's fault, 400
// IncompleteBody, and writes nothing; the server's own I/O errors are 500
// (or 507 for a full disk).
#[tokio::test]
async fn a_short_body_is_the_clients_fault() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let s = Server::start_with(|c| c.credentials = None).await;
    let http = reqwest::Client::new();
    assert!(http.put(format!("{}/box", s.url())).send().await.unwrap().status().is_success());
    let mut tcp = tokio::net::TcpStream::connect(s.url().trim_start_matches("http://")).await.unwrap();
    let head = format!("PUT /box/short HTTP/1.1\r\nHost: {}\r\nContent-Length: 100\r\n\r\n", s.url());
    tcp.write_all(head.as_bytes()).await.unwrap();
    tcp.write_all(b"only ten b").await.unwrap();
    tcp.shutdown().await.unwrap();
    let mut answer = String::new();
    let _ = tokio::time::timeout(std::time::Duration::from_secs(10), tcp.read_to_string(&mut answer)).await;
    assert!(answer.starts_with("HTTP/1.1 400"), "{answer}");
    assert!(answer.contains("IncompleteBody"), "{answer}");
    let r = http.head(format!("{}/box/short", s.url())).send().await.unwrap();
    assert_eq!(r.status(), reqwest::StatusCode::NOT_FOUND);
}

// An I/O error of the server's own is no fault of the client's: a spool
// file that cannot be made is 500 InternalError.
#[cfg(unix)]
#[tokio::test]
async fn the_servers_io_errors_are_500() {
    use std::os::unix::fs::PermissionsExt;
    let (s, c) = setup().await;
    c.create_bucket().bucket("other").send().await.unwrap();
    put(&c, "a", b"hello").await;
    let mode = |m| std::fs::set_permissions(s.data(), std::fs::Permissions::from_mode(m)).unwrap();
    mode(0o555);
    let r = c.copy_object().bucket("other").key("a").copy_source("box/a").send().await;
    mode(0o755);
    assert_eq!(code(r), "InternalError");
}
