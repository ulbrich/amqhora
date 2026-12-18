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

/// (key, version ID) of every version and marker of one page, and its common
/// prefixes.
fn page_items(out: &aws_sdk_s3::operation::list_object_versions::ListObjectVersionsOutput) -> Vec<(String, String)> {
    let mut all: Vec<(String, String)> = out
        .versions()
        .iter()
        .map(|v| (v.key().unwrap().into(), v.version_id().unwrap().into()))
        .chain(out.delete_markers().iter().map(|m| (m.key().unwrap().into(), m.version_id().unwrap().into())))
        .collect();
    all.sort();
    all
}

// ListObjectVersions pages by key and version ID markers: every entry comes
// once, across pages of at most max-keys, and the last page says it is the
// last; a page may end within one key's versions.
#[tokio::test]
async fn version_listings_page() {
    let (_s, c) = setup().await;
    for body in [b"1" as &'static [u8], b"2", b"3"] {
        put(&c, "a", body).await;
    }
    put(&c, "b", b"1").await;
    put(&c, "b", b"2").await;
    c.delete_object().bucket("box").key("b").send().await.unwrap();
    put(&c, "c", b"1").await;
    let whole = c.list_object_versions().bucket("box").send().await.unwrap();
    assert_eq!(whole.is_truncated(), Some(false));
    let mut want = page_items(&whole);
    assert_eq!(want.len(), 7);

    let mut got = Vec::new();
    let (mut key, mut version) = (None::<String>, None::<String>);
    let mut pages = 0;
    loop {
        let out = c
            .list_object_versions()
            .bucket("box")
            .max_keys(2)
            .set_key_marker(key.clone())
            .set_version_id_marker(version.clone())
            .send()
            .await
            .unwrap();
        pages += 1;
        let items = page_items(&out);
        assert!(items.len() <= 2, "page {pages}: {items:?}");
        got.extend(items);
        if out.is_truncated() != Some(true) {
            break;
        }
        key = out.next_key_marker().map(String::from);
        version = out.next_version_id_marker().map(String::from);
        assert!(key.is_some(), "a truncated page names where the next starts");
        assert!(pages < 10, "the listing does not end");
    }
    assert_eq!(pages, 4);
    got.sort();
    want.sort();
    assert_eq!(got, want);

    // a key marker without a version ID marker starts after all of that key
    let out = c.list_object_versions().bucket("box").key_marker("a").send().await.unwrap();
    assert!(page_items(&out).iter().all(|(k, _)| k != "a"));
}

// A delimiter rolls the keys below it into common prefixes, each once and
// counted once toward max-keys.
#[tokio::test]
async fn version_listings_group_by_delimiter() {
    let (_s, c) = setup().await;
    put(&c, "d/x", b"1").await;
    put(&c, "d/x", b"2").await;
    put(&c, "d/y", b"1").await;
    put(&c, "e", b"1").await;
    put(&c, "f/z", b"1").await;
    let out = c.list_object_versions().bucket("box").delimiter("/").send().await.unwrap();
    let prefixes: Vec<_> = out.common_prefixes().iter().map(|p| p.prefix().unwrap()).collect();
    assert_eq!(prefixes, ["d/", "f/"]);
    assert_eq!(page_items(&out).iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>(), ["e"]);
    assert_eq!(out.delimiter(), Some("/"));

    let first = c.list_object_versions().bucket("box").delimiter("/").max_keys(1).send().await.unwrap();
    assert_eq!(first.common_prefixes().len(), 1);
    assert_eq!(first.is_truncated(), Some(true));
    assert_eq!(first.next_key_marker(), Some("d/"));
    let rest = c.list_object_versions().bucket("box").delimiter("/").key_marker("d/").send().await.unwrap();
    let prefixes: Vec<_> = rest.common_prefixes().iter().map(|p| p.prefix().unwrap()).collect();
    assert_eq!(prefixes, ["f/"]);
    assert_eq!(page_items(&rest).len(), 1);
}

// A folder's marker (`dir/`) is listed by ListObjectVersions as by
// ListObjects: one version with the ID `null`. Folders a write made on the
// way have none.
#[tokio::test]
async fn folder_markers_have_one_version() {
    let (_s, c) = setup().await;
    c.put_object().bucket("box").key("dir/").send().await.unwrap();
    put(&c, "made/on/the-way.txt", b"x").await;
    let objects: Vec<String> = c
        .list_objects_v2()
        .bucket("box")
        .send()
        .await
        .unwrap()
        .contents()
        .iter()
        .map(|o| o.key().unwrap().to_string())
        .collect();
    assert_eq!(objects, ["dir/", "made/on/the-way.txt"]);
    let listed = versions(&c, "").await;
    let keys: Vec<(&str, &str)> = listed.iter().map(|(k, v, _, _)| (k.as_str(), v.as_str())).collect();
    assert_eq!(keys[0], ("dir/", "null"));
    assert_eq!(keys.iter().map(|k| k.0).collect::<Vec<_>>(), objects);
    assert!(listed[0].2, "the marker is its latest version");
    // with a delimiter, a common prefix as in ListObjects
    let out = c.list_object_versions().bucket("box").delimiter("/").send().await.unwrap();
    let prefixes: Vec<_> = out.common_prefixes().iter().map(|p| p.prefix().unwrap()).collect();
    assert_eq!(prefixes, ["dir/", "made/"]);
}

// The server keeps a file's keep_copies as it is: a file it makes keeps
// every version, one made elsewhere keeps what its setting says (here none
// before the current one). A version gone that way
// is gone from the listing and from reads.
#[tokio::test]
async fn versions_kept_as_the_file_says() {
    let dir = tempfile::tempdir().unwrap();
    {
        let ct = amqhora::Container::create(dir.path().join("box.amqhora"), amqhora::CreateOptions::new()).unwrap();
        let f = ct.create_file(amqhora::Id::ROOT, "theirs.txt", amqhora::FileOptions::new()).unwrap();
        ct.set_keep_copies(f, Some(0)).unwrap();
        ct.write(f, b"one", amqhora::VersionOptions::new().media_type("text/plain")).unwrap();
    }
    let s = Server::start_in(dir).await;
    let c = s.client();
    let first =
        c.list_object_versions().bucket("box").send().await.unwrap().versions()[0].version_id().unwrap().to_string();
    put(&c, "theirs.txt", b"two").await;
    put(&c, "theirs.txt", b"three").await;
    put(&c, "ours.txt", b"one").await;
    put(&c, "ours.txt", b"two").await;
    let listed = versions(&c, "").await;
    let count = |k: &str| listed.iter().filter(|e| e.0 == k).count();
    assert_eq!(count("ours.txt"), 2);
    assert_eq!(count("theirs.txt"), 1, "{listed:?}");
    assert_eq!(body(&c, "theirs.txt", Some(&first)).await, Err("NoSuchVersion".into()));
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    assert_eq!(ct.node_at("theirs.txt").unwrap().keep_copies, Some(0), "the server leaves the setting alone");
    assert_eq!(ct.node_at("ours.txt").unwrap().keep_copies, None);
}
