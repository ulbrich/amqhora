//! Multipart uploads: parts wait in the data folder until the upload is
//! complete, then become one version.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use aws_sdk_s3::types::{CompletedMultipartUpload, CompletedPart};
use common::*;
use md5::{Digest, Md5};

const MIB: usize = 1 << 20;

fn part_data(n: u8, len: usize) -> Vec<u8> {
    (0..len).map(|i| (i as u8).wrapping_mul(31).wrapping_add(n)).collect()
}

fn completed(parts: &[(i32, &str)]) -> CompletedMultipartUpload {
    CompletedMultipartUpload::builder()
        .set_parts(Some(
            parts.iter().map(|(n, e)| CompletedPart::builder().part_number(*n).e_tag(*e).build()).collect(),
        ))
        .build()
}

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    (s, c)
}

async fn start(c: &aws_sdk_s3::Client, key: &str) -> String {
    let out = c.create_multipart_upload().bucket("box").key(key).content_type("video/mp4").send().await.unwrap();
    out.upload_id().unwrap().to_string()
}

async fn part(c: &aws_sdk_s3::Client, key: &str, id: &str, n: i32, data: &[u8]) -> String {
    let out = c
        .upload_part()
        .bucket("box")
        .key(key)
        .upload_id(id)
        .part_number(n)
        .body(ByteStream::from(data.to_vec()))
        .send()
        .await
        .unwrap();
    out.e_tag().unwrap().to_string()
}

#[tokio::test]
async fn upload_in_parts() {
    let (s, c) = setup().await;
    let id = start(&c, "movies/big.mp4").await;
    let (p1, p2, p3) = (part_data(1, 5 * MIB), part_data(2, 5 * MIB), part_data(3, 1000));
    // parts may come in any order
    let e2 = part(&c, "movies/big.mp4", &id, 2, &p2).await;
    let e1 = part(&c, "movies/big.mp4", &id, 1, &p1).await;
    let e3 = part(&c, "movies/big.mp4", &id, 3, &p3).await;
    assert_eq!(e1, format!("\"{}\"", hex::encode(Md5::digest(&p1))));
    let out = c
        .complete_multipart_upload()
        .bucket("box")
        .key("movies/big.mp4")
        .upload_id(&id)
        .multipart_upload(completed(&[(1, &e1), (2, &e2), (3, &e3)]))
        .send()
        .await
        .unwrap();
    let mut all = Md5::new();
    for p in [&p1, &p2, &p3] {
        all.update(Md5::digest(p));
    }
    let etag = format!("\"{}-3\"", hex::encode(all.finalize()));
    assert_eq!(out.e_tag(), Some(etag.as_str()));
    let got = c.get_object().bucket("box").key("movies/big.mp4").send().await.unwrap();
    assert_eq!(got.e_tag(), Some(etag.as_str()));
    assert_eq!(got.content_type(), Some("video/mp4"));
    let body = got.body.collect().await.unwrap().into_bytes();
    assert_eq!(body.len(), p1.len() + p2.len() + p3.len());
    assert!(body.starts_with(&p1) && body.ends_with(&p3));
    // nothing is left behind
    let staged = std::fs::read_dir(s.data().join(".amqhorad").join("uploads")).unwrap().count();
    assert_eq!(staged, 0);
    assert_eq!(code(c.list_parts().bucket("box").key("movies/big.mp4").upload_id(&id).send().await), "NoSuchUpload");
}

#[tokio::test]
async fn a_part_again_replaces_it() {
    let (_s, c) = setup().await;
    let id = start(&c, "k").await;
    part(&c, "k", &id, 1, b"first").await;
    let e = part(&c, "k", &id, 1, b"second").await;
    let out = c.list_parts().bucket("box").key("k").upload_id(&id).send().await.unwrap();
    assert_eq!(out.parts().len(), 1);
    assert_eq!(out.parts()[0].size(), Some(6));
    c.complete_multipart_upload()
        .bucket("box")
        .key("k")
        .upload_id(&id)
        .multipart_upload(completed(&[(1, &e)]))
        .send()
        .await
        .unwrap();
    let got = c.get_object().bucket("box").key("k").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"second");
}

#[tokio::test]
async fn completions_that_fail() {
    let (_s, c) = setup().await;
    let id = start(&c, "k").await;
    let e1 = part(&c, "k", &id, 1, b"too small").await;
    let e2 = part(&c, "k", &id, 2, b"last").await;
    let complete = |parts: CompletedMultipartUpload| {
        c.complete_multipart_upload().bucket("box").key("k").upload_id(&id).multipart_upload(parts).send()
    };
    assert_eq!(code(complete(completed(&[(1, &e1), (2, &e2)])).await), "EntityTooSmall");
    assert_eq!(code(complete(completed(&[(2, &e2), (1, &e1)])).await), "InvalidPartOrder");
    assert_eq!(code(complete(completed(&[(1, "\"0000\"")])).await), "InvalidPart");
    assert_eq!(code(complete(completed(&[(7, &e1)])).await), "InvalidPart");
    assert_eq!(code(complete(completed(&[])).await), "MalformedXML");
    // a failed completion keeps the upload
    complete(completed(&[(2, &e2)])).await.unwrap();
    let got = c.get_object().bucket("box").key("k").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"last");
}

#[tokio::test]
async fn unknown_uploads() {
    let (_s, c) = setup().await;
    let r = c
        .upload_part()
        .bucket("box")
        .key("k")
        .upload_id("nope")
        .part_number(1)
        .body(ByteStream::from_static(b"x"))
        .send()
        .await;
    assert_eq!(code(r), "NoSuchUpload");
    let id = start(&c, "k").await;
    // the ID belongs to another key
    let r = c
        .upload_part()
        .bucket("box")
        .key("other")
        .upload_id(&id)
        .part_number(1)
        .body(ByteStream::from_static(b"x"))
        .send()
        .await;
    assert_eq!(code(r), "NoSuchUpload");
    for n in [0, 10_001] {
        let r = c
            .upload_part()
            .bucket("box")
            .key("k")
            .upload_id(&id)
            .part_number(n)
            .body(ByteStream::from_static(b"x"))
            .send()
            .await;
        assert_eq!(code(r), "InvalidArgument", "part {n}");
    }
    assert_eq!(
        code(c.abort_multipart_upload().bucket("box").key("k").upload_id("../../x").send().await),
        "NoSuchUpload"
    );
    assert_eq!(code(c.create_multipart_upload().bucket("box").key("a//b").send().await), "InvalidObjectName");
    assert_eq!(code(c.create_multipart_upload().bucket("nobox").key("k").send().await), "NoSuchBucket");
}

#[tokio::test]
async fn abort() {
    let (_s, c) = setup().await;
    let id = start(&c, "k").await;
    part(&c, "k", &id, 1, b"x").await;
    c.abort_multipart_upload().bucket("box").key("k").upload_id(&id).send().await.unwrap();
    let r = c
        .upload_part()
        .bucket("box")
        .key("k")
        .upload_id(&id)
        .part_number(2)
        .body(ByteStream::from_static(b"x"))
        .send()
        .await;
    assert_eq!(code(r), "NoSuchUpload");
    assert_eq!(code(c.get_object().bucket("box").key("k").send().await), "NoSuchKey");
}

#[tokio::test]
async fn list_uploads_and_parts() {
    let (_s, c) = setup().await;
    let a = start(&c, "a").await;
    let b = start(&c, "dir/b").await;
    c.create_bucket().bucket("other").send().await.unwrap();
    c.create_multipart_upload().bucket("other").key("x").send().await.unwrap();
    let out = c.list_multipart_uploads().bucket("box").send().await.unwrap();
    let mut got: Vec<_> = out.uploads().iter().map(|u| (u.key().unwrap(), u.upload_id().unwrap())).collect();
    got.sort();
    assert_eq!(got, [("a", a.as_str()), ("dir/b", b.as_str())]);
    let out = c.list_multipart_uploads().bucket("box").prefix("dir/").send().await.unwrap();
    assert_eq!(out.uploads().len(), 1);
    part(&c, "a", &a, 3, b"333").await;
    part(&c, "a", &a, 1, b"1").await;
    let out = c.list_parts().bucket("box").key("a").upload_id(&a).send().await.unwrap();
    let parts: Vec<_> = out.parts().iter().map(|p| (p.part_number().unwrap(), p.size().unwrap())).collect();
    assert_eq!(parts, [(1, 1), (3, 3)]);
}

// Parts wait on disk: a restart does not lose them.
#[tokio::test]
async fn uploads_survive_a_restart() {
    let (s, c) = setup().await;
    let id = start(&c, "k").await;
    let e = part(&c, "k", &id, 1, b"kept").await;
    let s2 = s.another().await;
    s2.client()
        .complete_multipart_upload()
        .bucket("box")
        .key("k")
        .upload_id(&id)
        .multipart_upload(completed(&[(1, &e)]))
        .send()
        .await
        .unwrap();
    let got = c.get_object().bucket("box").key("k").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"kept");
}

#[tokio::test]
async fn parts_copied_from_objects() {
    let (_s, c) = setup().await;
    let src = part_data(9, 6 * MIB);
    c.put_object().bucket("box").key("src").body(ByteStream::from(src.clone())).send().await.unwrap();
    let id = start(&c, "dst").await;
    let p1 = c
        .upload_part_copy()
        .bucket("box")
        .key("dst")
        .upload_id(&id)
        .part_number(1)
        .copy_source("box/src")
        .copy_source_range(format!("bytes=0-{}", 5 * MIB - 1))
        .send()
        .await
        .unwrap();
    let p2 = c
        .upload_part_copy()
        .bucket("box")
        .key("dst")
        .upload_id(&id)
        .part_number(2)
        .copy_source("box/src")
        .send()
        .await
        .unwrap();
    let e1 = p1.copy_part_result().unwrap().e_tag().unwrap().to_string();
    let e2 = p2.copy_part_result().unwrap().e_tag().unwrap().to_string();
    c.complete_multipart_upload()
        .bucket("box")
        .key("dst")
        .upload_id(&id)
        .multipart_upload(completed(&[(1, &e1), (2, &e2)]))
        .send()
        .await
        .unwrap();
    let got = c.get_object().bucket("box").key("dst").send().await.unwrap().body.collect().await.unwrap().into_bytes();
    assert_eq!(got.len(), 11 * MIB);
    assert_eq!(&got[..5 * MIB], &src[..5 * MIB]);
    assert_eq!(&got[5 * MIB..], &src[..]);
    let r = c
        .upload_part_copy()
        .bucket("box")
        .key("dst")
        .upload_id("nope")
        .part_number(1)
        .copy_source("box/src")
        .send()
        .await;
    assert_eq!(code(r), "NoSuchUpload");
}

// ListMultipartUploads pages by key and upload ID markers, and groups keys at
// a delimiter.
#[tokio::test]
async fn upload_listings_page() {
    let (_s, c) = setup().await;
    let mut want = Vec::new();
    for key in ["a", "a", "b", "dir/c", "dir/d"] {
        want.push((key.to_string(), start(&c, key).await));
    }
    let mut got = Vec::new();
    let (mut key, mut id) = (None::<String>, None::<String>);
    let mut pages = 0;
    loop {
        let out = c
            .list_multipart_uploads()
            .bucket("box")
            .max_uploads(2)
            .set_key_marker(key.clone())
            .set_upload_id_marker(id.clone())
            .send()
            .await
            .unwrap();
        pages += 1;
        assert!(out.uploads().len() <= 2);
        got.extend(out.uploads().iter().map(|u| (u.key().unwrap().to_string(), u.upload_id().unwrap().to_string())));
        if out.is_truncated() != Some(true) {
            break;
        }
        key = out.next_key_marker().map(String::from);
        id = out.next_upload_id_marker().map(String::from);
        assert!(pages < 10);
    }
    assert_eq!(pages, 3);
    got.sort();
    want.sort();
    assert_eq!(got, want);

    let out = c.list_multipart_uploads().bucket("box").delimiter("/").send().await.unwrap();
    let prefixes: Vec<_> = out.common_prefixes().iter().map(|p| p.prefix().unwrap()).collect();
    assert_eq!(prefixes, ["dir/"]);
    assert_eq!(out.uploads().len(), 3);
}
