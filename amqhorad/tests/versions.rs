//! Versioning is always on: every write is a version of the file, a
//! delete moves the file to the trash and shows as a delete marker.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use aws_sdk_s3::types::{BucketVersioningStatus, VersioningConfiguration};
use common::*;

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    (s, c)
}

async fn put(c: &aws_sdk_s3::Client, key: &str, body: &'static [u8]) -> String {
    let out = c.put_object().bucket("box").key(key).body(ByteStream::from_static(body)).send().await.unwrap();
    out.version_id().unwrap().to_string()
}

async fn body(c: &aws_sdk_s3::Client, key: &str, version: Option<&str>) -> Result<Vec<u8>, String> {
    let r = c.get_object().bucket("box").key(key).set_version_id(version.map(String::from)).send().await;
    match r {
        Ok(out) => Ok(out.body.collect().await.unwrap().into_bytes().to_vec()),
        Err(e) => Err(code::<(), _>(Err(e))),
    }
}

/// (key, version ID, latest, delete marker) of every entry.
async fn versions(c: &aws_sdk_s3::Client, prefix: &str) -> Vec<(String, String, bool, bool)> {
    let out = c.list_object_versions().bucket("box").prefix(prefix).send().await.unwrap();
    // markers first, then versions newest first; the sort by key keeps that
    let mut all: Vec<(String, String, bool, bool)> = out
        .delete_markers()
        .iter()
        .map(|m| (m.key().unwrap().into(), m.version_id().unwrap().into(), m.is_latest().unwrap(), true))
        .chain(
            out.versions()
                .iter()
                .map(|v| (v.key().unwrap().into(), v.version_id().unwrap().into(), v.is_latest().unwrap(), false)),
        )
        .collect();
    all.sort_by(|a, b| a.0.cmp(&b.0));
    all
}

#[tokio::test]
async fn versioning_is_always_on() {
    let (_s, c) = setup().await;
    let out = c.get_bucket_versioning().bucket("box").send().await.unwrap();
    assert_eq!(out.status(), Some(&BucketVersioningStatus::Enabled));
    let conf = |s| VersioningConfiguration::builder().status(s).build();
    c.put_bucket_versioning()
        .bucket("box")
        .versioning_configuration(conf(BucketVersioningStatus::Enabled))
        .send()
        .await
        .unwrap();
    let r = c
        .put_bucket_versioning()
        .bucket("box")
        .versioning_configuration(conf(BucketVersioningStatus::Suspended))
        .send()
        .await;
    assert_eq!(code(r), "InvalidArgument");
    assert_eq!(code(c.get_bucket_versioning().bucket("nobox").send().await), "NoSuchBucket");
}

#[tokio::test]
async fn read_any_version() {
    let (_s, c) = setup().await;
    let v1 = put(&c, "f", b"one").await;
    let v2 = put(&c, "f", b"two").await;
    assert_ne!(v1, v2);
    assert_eq!(body(&c, "f", Some(&v1)).await.unwrap(), b"one");
    assert_eq!(body(&c, "f", Some(&v2)).await.unwrap(), b"two");
    assert_eq!(body(&c, "f", None).await.unwrap(), b"two");
    let head = c.head_object().bucket("box").key("f").version_id(&v1).send().await.unwrap();
    assert_eq!((head.content_length(), head.version_id()), (Some(3), Some(v1.as_str())));
    // a version of another file, an unknown one, and one that is no ID
    let other = put(&c, "g", b"x").await;
    assert_eq!(body(&c, "f", Some(&other)).await.unwrap_err(), "NoSuchVersion");
    assert_eq!(body(&c, "f", Some("0190a1b2-0000-7000-8000-000000000000")).await.unwrap_err(), "NoSuchVersion");
    assert_eq!(body(&c, "f", Some("garbage")).await.unwrap_err(), "NoSuchVersion");
    assert_eq!(body(&c, "nope", Some(&v1)).await.unwrap_err(), "NoSuchKey");
    // "null" names the current version of an object written without versioning
    assert_eq!(body(&c, "f", Some("null")).await.unwrap(), b"two");
}

#[tokio::test]
async fn list_versions() {
    let (_s, c) = setup().await;
    let a1 = put(&c, "a", b"1").await;
    let a2 = put(&c, "a", b"22").await;
    let b1 = put(&c, "dir/b", b"333").await;
    assert_eq!(
        versions(&c, "").await,
        [
            ("a".into(), a2.clone(), true, false),
            ("a".into(), a1.clone(), false, false),
            ("dir/b".into(), b1.clone(), true, false),
        ]
    );
    let out = c.list_object_versions().bucket("box").prefix("a").send().await.unwrap();
    let sizes: Vec<_> = out.versions().iter().map(|v| v.size().unwrap()).collect();
    assert_eq!(sizes, [2, 1], "newest first");
    assert!(out.versions()[0].e_tag().is_some() && out.versions()[0].last_modified().is_some());
    assert_eq!(versions(&c, "dir/").await.len(), 1);
}

#[tokio::test]
async fn delete_a_version() {
    let (_s, c) = setup().await;
    let v1 = put(&c, "f", b"one").await;
    let v2 = put(&c, "f", b"two").await;
    let v3 = put(&c, "f", b"three").await;
    // an older one: it goes, the object stays
    c.delete_object().bucket("box").key("f").version_id(&v2).send().await.unwrap();
    assert_eq!(body(&c, "f", Some(&v2)).await.unwrap_err(), "NoSuchVersion");
    assert_eq!(versions(&c, "").await.len(), 2);
    // the current one: the one before becomes current
    let out = c.delete_object().bucket("box").key("f").version_id(&v3).send().await.unwrap();
    assert_eq!(out.version_id(), Some(v3.as_str()));
    assert_eq!(body(&c, "f", None).await.unwrap(), b"one");
    assert_eq!(versions(&c, "").await, [("f".into(), v1.clone(), true, false)]);
    // the last one: the object goes, as in S3
    c.delete_object().bucket("box").key("f").version_id(&v1).send().await.unwrap();
    assert_eq!(body(&c, "f", None).await.unwrap_err(), "NoSuchKey");
    let r = c.delete_object().bucket("box").key("f").version_id(&v2).send().await;
    assert_eq!(code(r), "NoSuchVersion");
}

#[tokio::test]
async fn deletes_leave_markers_that_undo() {
    let (_s, c) = setup().await;
    let v1 = put(&c, "dir/f", b"one").await;
    let out = c.delete_object().bucket("box").key("dir/f").send().await.unwrap();
    assert_eq!(out.delete_marker(), Some(true));
    let marker = out.version_id().unwrap().to_string();
    assert_eq!(body(&c, "dir/f", None).await.unwrap_err(), "NoSuchKey");
    assert_eq!(
        versions(&c, "").await,
        [("dir/f".into(), marker.clone(), true, true), ("dir/f".into(), v1.clone(), false, false)]
    );
    // deleting the marker brings the object back, into a folder made again
    let out = c.delete_object().bucket("box").key("dir/f").version_id(&marker).send().await.unwrap();
    assert_eq!(out.delete_marker(), Some(true));
    assert_eq!(body(&c, "dir/f", None).await.unwrap(), b"one");
    assert_eq!(versions(&c, "").await, [("dir/f".into(), v1, true, false)]);
}

// A new object where a deleted one was: the marker is no longer the latest.
#[tokio::test]
async fn markers_under_a_new_object() {
    let (_s, c) = setup().await;
    put(&c, "f", b"old").await;
    let marker = c.delete_object().bucket("box").key("f").send().await.unwrap().version_id().unwrap().to_string();
    let v = put(&c, "f", b"new").await;
    let all = versions(&c, "").await;
    assert!(all.contains(&("f".into(), v, true, false)));
    assert!(all.contains(&("f".into(), marker.clone(), false, true)));
    // the old one cannot come back while the new one is there
    let r = c.delete_object().bucket("box").key("f").version_id(&marker).send().await;
    assert_eq!(code(r), "ObjectConflict");
}
