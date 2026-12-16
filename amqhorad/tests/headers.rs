//! User metadata (`x-amz-meta-*`) and the headers S3 keeps with an object
//! (`Cache-Control`, `Content-Disposition`, `Content-Encoding`,
//! `Content-Language`, `Expires`): stored per version, returned by GET and
//! HEAD, copied or replaced by CopyObject, set when a multipart upload begins.

mod common;

use aws_sdk_s3::primitives::{ByteStream, DateTime};
use aws_sdk_s3::types::{CompletedMultipartUpload, CompletedPart, MetadataDirective};
use common::*;

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    (s, c)
}

fn expires() -> DateTime {
    DateTime::from_secs(1_800_000_000)
}

/// What a HEAD of `key` (at `version`) shows: user metadata sorted, then the
/// headers.
async fn shown(
    c: &aws_sdk_s3::Client,
    key: &str,
    version: Option<&str>,
) -> (Vec<(String, String)>, [Option<String>; 5]) {
    let h = c.head_object().bucket("box").key(key).set_version_id(version.map(String::from)).send().await.unwrap();
    let g = c.get_object().bucket("box").key(key).set_version_id(version.map(String::from)).send().await.unwrap();
    assert_eq!(h.metadata(), g.metadata(), "GET and HEAD agree");
    assert_eq!(h.cache_control(), g.cache_control());
    let mut meta: Vec<_> = h.metadata().into_iter().flatten().map(|(k, v)| (k.clone(), v.clone())).collect();
    meta.sort();
    let headers = [
        h.cache_control().map(String::from),
        h.content_disposition().map(String::from),
        h.content_encoding().map(String::from),
        h.content_language().map(String::from),
        h.expires_string().map(String::from),
    ];
    (meta, headers)
}

fn pairs(p: &[(&str, &str)]) -> Vec<(String, String)> {
    p.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
}

#[tokio::test]
async fn put_keeps_metadata_and_headers_per_version() {
    let (_s, c) = setup().await;
    let first = c
        .put_object()
        .bucket("box")
        .key("doc.txt")
        .body(ByteStream::from_static(b"one"))
        .metadata("author", "Jane")
        .metadata("project", "Apollo")
        .cache_control("max-age=60")
        .content_disposition("attachment; filename=\"doc.txt\"")
        .content_encoding("identity")
        .content_language("de-CH")
        .expires(expires())
        .send()
        .await
        .unwrap();
    let (meta, headers) = shown(&c, "doc.txt", None).await;
    assert_eq!(meta, pairs(&[("author", "Jane"), ("project", "Apollo")]));
    assert_eq!(headers[0].as_deref(), Some("max-age=60"));
    assert_eq!(headers[1].as_deref(), Some("attachment; filename=\"doc.txt\""));
    assert_eq!(headers[2].as_deref(), Some("identity"));
    assert_eq!(headers[3].as_deref(), Some("de-CH"));
    assert_eq!(headers[4].as_deref(), Some("Fri, 15 Jan 2027 08:00:00 GMT"));

    // a new version without them has none; the old one keeps its own
    c.put_object().bucket("box").key("doc.txt").body(ByteStream::from_static(b"two")).send().await.unwrap();
    let (meta, headers) = shown(&c, "doc.txt", None).await;
    assert!(meta.is_empty());
    assert_eq!(headers, [None, None, None, None, None]);
    let (meta, _) = shown(&c, "doc.txt", first.version_id()).await;
    assert_eq!(meta.len(), 2);
}

#[tokio::test]
async fn copy_copies_or_replaces_metadata() {
    let (_s, c) = setup().await;
    c.put_object()
        .bucket("box")
        .key("a")
        .body(ByteStream::from_static(b"x"))
        .metadata("k", "v")
        .cache_control("no-cache")
        .send()
        .await
        .unwrap();
    c.copy_object().bucket("box").key("b").copy_source("box/a").send().await.unwrap();
    let (meta, headers) = shown(&c, "b", None).await;
    assert_eq!(meta, pairs(&[("k", "v")]));
    assert_eq!(headers[0].as_deref(), Some("no-cache"));

    c.copy_object()
        .bucket("box")
        .key("c")
        .copy_source("box/a")
        .metadata_directive(MetadataDirective::Replace)
        .metadata("other", "w")
        .send()
        .await
        .unwrap();
    let (meta, headers) = shown(&c, "c", None).await;
    assert_eq!(meta, pairs(&[("other", "w")]));
    assert_eq!(headers[0], None);
}

#[tokio::test]
async fn multipart_upload_takes_metadata_when_it_begins() {
    let (_s, c) = setup().await;
    let up = c
        .create_multipart_upload()
        .bucket("box")
        .key("big")
        .metadata("part", "of it")
        .content_language("en")
        .send()
        .await
        .unwrap();
    let id = up.upload_id().unwrap();
    let p = c
        .upload_part()
        .bucket("box")
        .key("big")
        .upload_id(id)
        .part_number(1)
        .body(ByteStream::from_static(b"data"))
        .send()
        .await
        .unwrap();
    let done = CompletedMultipartUpload::builder()
        .parts(CompletedPart::builder().part_number(1).e_tag(p.e_tag().unwrap()).build())
        .build();
    c.complete_multipart_upload().bucket("box").key("big").upload_id(id).multipart_upload(done).send().await.unwrap();
    let (meta, headers) = shown(&c, "big", None).await;
    assert_eq!(meta, pairs(&[("part", "of it")]));
    assert_eq!(headers[3].as_deref(), Some("en"));
}

// The table is the server's own (rule R12), registered, and its rows go with
// their versions.
#[tokio::test]
async fn headers_live_in_a_registered_table() {
    let (s, c) = setup().await;
    c.put_object().bucket("box").key("a").body(ByteStream::from_static(b"x")).metadata("k", "v").send().await.unwrap();
    let container = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    assert!(container.extensions().get("x_amqhorad_headers").unwrap().is_some());
    let problems = container.maintenance().check(amqhora::CheckOptions::new()).unwrap();
    assert!(problems.is_empty(), "{problems:?}");
}

// User metadata is limited to 2 KiB, as in S3.
#[tokio::test]
async fn metadata_over_two_kib_is_refused() {
    let (_s, c) = setup().await;
    let put = |value: String| {
        c.put_object().bucket("box").key("a").body(ByteStream::from_static(b"x")).metadata("k", value).send()
    };
    put("v".repeat(2047)).await.unwrap();
    assert_eq!(code(put("v".repeat(2048)).await), "MetadataTooLarge");
}
