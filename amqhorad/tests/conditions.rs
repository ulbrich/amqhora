//! Byte ranges, conditional requests and copies.

mod common;

use aws_sdk_s3::primitives::{ByteStream, DateTime};
use common::*;

const ETAG: &str = "\"781e5e245d69b566979b86e28d23f2c7\""; // md5("0123456789")

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    c.put_object().bucket("box").key("digits").body(ByteStream::from_static(b"0123456789")).send().await.unwrap();
    (s, c)
}

async fn range(c: &aws_sdk_s3::Client, r: &str) -> (Vec<u8>, Option<String>, Option<i64>) {
    let out = c.get_object().bucket("box").key("digits").range(r).send().await.unwrap();
    let cr = out.content_range().map(String::from);
    let len = out.content_length();
    (out.body.collect().await.unwrap().into_bytes().to_vec(), cr, len)
}

#[tokio::test]
async fn ranges() {
    let (_s, c) = setup().await;
    assert_eq!(range(&c, "bytes=2-4").await, (b"234".to_vec(), Some("bytes 2-4/10".into()), Some(3)));
    assert_eq!(range(&c, "bytes=7-").await, (b"789".to_vec(), Some("bytes 7-9/10".into()), Some(3)));
    assert_eq!(range(&c, "bytes=-2").await, (b"89".to_vec(), Some("bytes 8-9/10".into()), Some(2)));
    assert_eq!(range(&c, "bytes=5-100").await.0, b"56789");
    let r = c.get_object().bucket("box").key("digits").range("bytes=10-").send().await;
    assert_eq!(code(r), "InvalidRange");
    let head = c.head_object().bucket("box").key("digits").send().await.unwrap();
    assert_eq!(head.accept_ranges(), Some("bytes"));
}

// Ranges over a chunk boundary: the library stores content in chunks.
#[tokio::test]
async fn ranges_over_chunks() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    let big: Vec<u8> = (0..5_000_000u32).map(|i| (i % 253) as u8).collect();
    c.put_object().bucket("box").key("big").body(ByteStream::from(big.clone())).send().await.unwrap();
    let out = c.get_object().bucket("box").key("big").range("bytes=1048000-3000000").send().await.unwrap();
    let got = out.body.collect().await.unwrap().into_bytes();
    assert_eq!(got.as_ref(), &big[1_048_000..=3_000_000]);
}

#[tokio::test]
async fn conditional_reads() {
    let (_s, c) = setup().await;
    let get = || c.get_object().bucket("box").key("digits");
    let head = || c.head_object().bucket("box").key("digits");
    get().if_match(ETAG).send().await.unwrap();
    get().if_match("*").send().await.unwrap();
    assert_eq!(code(get().if_match("\"other\"").send().await), "PreconditionFailed");
    assert_eq!(code(head().if_match("\"other\"").send().await), "HTTP 412");
    get().if_none_match("\"other\"").send().await.unwrap();
    assert_eq!(code(get().if_none_match(ETAG).send().await), "HTTP 304");
    assert_eq!(code(head().if_none_match(ETAG).send().await), "HTTP 304");
    let past = DateTime::from_secs(1_000_000_000);
    let future = DateTime::from_secs(4_000_000_000);
    get().if_modified_since(past).send().await.unwrap();
    assert_eq!(code(get().if_modified_since(future).send().await), "HTTP 304");
    get().if_unmodified_since(future).send().await.unwrap();
    assert_eq!(code(get().if_unmodified_since(past).send().await), "PreconditionFailed");
    // If-Match wins over If-Unmodified-Since, If-None-Match over If-Modified-Since
    get().if_match(ETAG).if_unmodified_since(past).send().await.unwrap();
    get().if_none_match("\"other\"").if_modified_since(future).send().await.unwrap();
}

#[tokio::test]
async fn conditional_writes() {
    let (_s, c) = setup().await;
    let put = |body: &'static [u8]| c.put_object().bucket("box").key("digits").body(ByteStream::from_static(body));
    assert_eq!(code(put(b"x").if_none_match("*").send().await), "PreconditionFailed");
    assert_eq!(code(put(b"x").if_match("\"other\"").send().await), "PreconditionFailed");
    let out = put(b"new").if_match(ETAG).send().await.unwrap();
    // the old ETag no longer matches
    assert_eq!(code(put(b"x").if_match(ETAG).send().await), "PreconditionFailed");
    put(b"newer").if_match(out.e_tag().unwrap()).send().await.unwrap();
    // create only if absent
    c.put_object()
        .bucket("box")
        .key("fresh")
        .if_none_match("*")
        .body(ByteStream::from_static(b"1"))
        .send()
        .await
        .unwrap();
    let r = c.put_object().bucket("box").key("absent").if_match("*").body(ByteStream::from_static(b"1")).send().await;
    assert_eq!(code(r), "NoSuchKey");
}

#[tokio::test]
async fn copies() {
    let (s, c) = setup().await;
    c.create_bucket().bucket("other").send().await.unwrap();
    let out = c.copy_object().bucket("box").key("dir/copy").copy_source("box/digits").send().await.unwrap();
    assert_eq!(out.copy_object_result().unwrap().e_tag(), Some(ETAG));
    // across buckets, and onto an existing object as a new version
    c.copy_object().bucket("other").key("d").copy_source("box/digits").send().await.unwrap();
    c.put_object().bucket("box").key("target").body(ByteStream::from_static(b"old")).send().await.unwrap();
    c.copy_object().bucket("box").key("target").copy_source("box/digits").send().await.unwrap();
    for (bucket, key) in [("box", "dir/copy"), ("other", "d"), ("box", "target")] {
        let got = c.get_object().bucket(bucket).key(key).send().await.unwrap();
        assert_eq!(got.e_tag(), Some(ETAG));
        assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"0123456789");
    }
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    assert_eq!(ct.versions(ct.node_at("target").unwrap().id).unwrap().len(), 2);
    // the source's media type comes along unless the request replaces it
    c.put_object()
        .bucket("box")
        .key("t.md")
        .content_type("text/markdown")
        .body(ByteStream::from_static(b"#"))
        .send()
        .await
        .unwrap();
    c.copy_object().bucket("box").key("t2.md").copy_source("box/t.md").send().await.unwrap();
    let h = c.head_object().bucket("box").key("t2.md").send().await.unwrap();
    assert_eq!(h.content_type(), Some("text/markdown"));
    c.copy_object()
        .bucket("box")
        .key("t3")
        .copy_source("box/t.md")
        .content_type("text/plain")
        .metadata_directive(aws_sdk_s3::types::MetadataDirective::Replace)
        .send()
        .await
        .unwrap();
    let h = c.head_object().bucket("box").key("t3").send().await.unwrap();
    assert_eq!(h.content_type(), Some("text/plain"));
}

#[tokio::test]
async fn copy_failures() {
    let (_s, c) = setup().await;
    let copy = || c.copy_object().bucket("box").key("dst");
    assert_eq!(code(copy().copy_source("box/missing").send().await), "NoSuchKey");
    assert_eq!(code(copy().copy_source("nobox/digits").send().await), "NoSuchBucket");
    assert_eq!(code(c.copy_object().bucket("nobox").key("x").copy_source("box/digits").send().await), "NoSuchBucket");
    assert_eq!(
        code(copy().copy_source("box/digits").copy_source_if_match("\"other\"").send().await),
        "PreconditionFailed"
    );
    assert_eq!(
        code(copy().copy_source("box/digits").copy_source_if_none_match(ETAG).send().await),
        "PreconditionFailed"
    );
    copy().copy_source("box/digits").copy_source_if_match(ETAG).send().await.unwrap();
    // onto itself with nothing changed: S3 refuses that
    assert_eq!(
        code(c.copy_object().bucket("box").key("digits").copy_source("box/digits").send().await),
        "InvalidRequest"
    );
}
