//! Who may do what: signatures, presigned URLs, anonymous servers, and
//! deleting many objects at once.

mod common;

use std::time::Duration;

use aws_sdk_s3::presigning::PresigningConfig;
use aws_sdk_s3::primitives::ByteStream;
use aws_sdk_s3::types::{Delete, ObjectIdentifier};
use common::*;

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    (s, c)
}

fn presign(secs: u64) -> PresigningConfig {
    PresigningConfig::expires_in(Duration::from_secs(secs)).unwrap()
}

#[tokio::test]
async fn presigned_urls() {
    let (_s, c) = setup().await;
    let http = reqwest::Client::new();
    let put = c.put_object().bucket("box").key("up.txt").presigned(presign(300)).await.unwrap();
    let r = http.put(put.uri()).body("uploaded").send().await.unwrap();
    assert_eq!(r.status(), 200);
    let get = c.get_object().bucket("box").key("up.txt").presigned(presign(300)).await.unwrap();
    let r = http.get(get.uri()).send().await.unwrap();
    assert_eq!(r.status(), 200);
    assert_eq!(r.text().await.unwrap(), "uploaded");
    // a changed URL fails its signature
    let tampered = get.uri().replace("up.txt", "other.txt");
    assert_eq!(http.get(tampered).send().await.unwrap().status(), 403);
}

#[tokio::test]
async fn unsigned_requests_are_refused() {
    let (s, _c) = setup().await;
    let http = reqwest::Client::new();
    let r = http.get(format!("{}/box/x", s.url())).send().await.unwrap();
    assert_eq!(r.status(), 403);
    let r = http.get(s.url()).send().await.unwrap();
    assert_eq!(r.status(), 403);
}

// Without credentials the server serves anyone: for tests and local use.
#[tokio::test]
async fn anonymous_server() {
    let dir = tempfile::tempdir().unwrap();
    let config = amqhorad::Config::new(dir.path());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, amqhorad::app(config).unwrap()).await.unwrap() });
    let http = reqwest::Client::new();
    assert_eq!(http.put(format!("http://{addr}/open")).send().await.unwrap().status(), 200);
    assert_eq!(http.put(format!("http://{addr}/open/a.txt")).body("hi").send().await.unwrap().status(), 200);
    let r = http.get(format!("http://{addr}/open/a.txt")).send().await.unwrap();
    assert_eq!(r.text().await.unwrap(), "hi");
}

#[tokio::test]
async fn delete_many() {
    let (_s, c) = setup().await;
    for key in ["a", "b", "dir/c"] {
        c.put_object().bucket("box").key(key).body(ByteStream::from_static(b"x")).send().await.unwrap();
    }
    let v = c.put_object().bucket("box").key("v").body(ByteStream::from_static(b"1")).send().await.unwrap();
    c.put_object().bucket("box").key("v").body(ByteStream::from_static(b"2")).send().await.unwrap();
    let ids = [
        ObjectIdentifier::builder().key("a").build().unwrap(),
        ObjectIdentifier::builder().key("dir/c").build().unwrap(),
        ObjectIdentifier::builder().key("missing").build().unwrap(),
        ObjectIdentifier::builder().key("v").version_id(v.version_id().unwrap()).build().unwrap(),
        ObjectIdentifier::builder().key("b").version_id("garbage").build().unwrap(),
        ObjectIdentifier::builder().key("x//y").build().unwrap(),
    ];
    let out = c
        .delete_objects()
        .bucket("box")
        .delete(Delete::builder().set_objects(Some(ids.to_vec())).build().unwrap())
        .send()
        .await
        .unwrap();
    let mut deleted: Vec<_> = out.deleted().iter().map(|d| d.key().unwrap()).collect();
    deleted.sort();
    assert_eq!(deleted, ["a", "dir/c", "missing", "v"]);
    let mut errors: Vec<_> = out.errors().iter().map(|e| (e.key().unwrap(), e.code().unwrap())).collect();
    errors.sort();
    assert_eq!(errors, [("b", "NoSuchVersion"), ("x//y", "InvalidObjectName")]);
    let left = c.list_objects_v2().bucket("box").send().await.unwrap();
    let keys: Vec<_> = left.contents().iter().map(|o| o.key().unwrap()).collect();
    assert_eq!(keys, ["b", "v"]);
    // quiet mode reports only errors
    let out = c
        .delete_objects()
        .bucket("box")
        .delete(
            Delete::builder()
                .quiet(true)
                .objects(ObjectIdentifier::builder().key("b").build().unwrap())
                .build()
                .unwrap(),
        )
        .send()
        .await
        .unwrap();
    assert!(out.deleted().is_empty() && out.errors().is_empty());
    assert_eq!(
        code(
            c.delete_objects()
                .bucket("nobox")
                .delete(Delete::builder().objects(ids[0].clone()).build().unwrap())
                .send()
                .await
        ),
        "NoSuchBucket"
    );
}

// Many clients at once on one bucket.
#[tokio::test]
async fn parallel_clients() {
    let (_s, c) = setup().await;
    let mut tasks = Vec::new();
    for n in 0..16 {
        let c = c.clone();
        tasks.push(tokio::spawn(async move {
            let key = format!("p/{}", n % 4);
            let body = vec![n as u8; 100_000 + n * 1000];
            c.put_object().bucket("box").key(&key).body(ByteStream::from(body)).send().await.unwrap();
            let got = c.get_object().bucket("box").key(&key).send().await.unwrap();
            got.body.collect().await.unwrap().into_bytes().len()
        }));
    }
    for t in tasks {
        assert!(t.await.unwrap() >= 100_000);
    }
    let out = c.list_object_versions().bucket("box").send().await.unwrap();
    assert_eq!(out.versions().len(), 16);
}

// Small responses go out at once: with Nagle's algorithm on the server, each
// waited for the client's delayed acknowledgement (about 40 ms on Linux).
#[tokio::test]
async fn small_responses_do_not_wait() {
    let (_s, c) = setup().await;
    c.put_object().bucket("box").key("k").body(ByteStream::from_static(b"tiny")).send().await.unwrap();
    let started = std::time::Instant::now();
    for _ in 0..20 {
        let o = c.get_object().bucket("box").key("k").send().await.unwrap();
        assert_eq!(&o.body.collect().await.unwrap().into_bytes()[..], b"tiny");
    }
    assert!(started.elapsed() < Duration::from_millis(400), "{:?} for 20 GETs", started.elapsed());
}
