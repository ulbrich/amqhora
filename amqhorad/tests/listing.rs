//! Listing objects: keys in byte order over the whole bucket, prefixes,
//! delimiters and pages.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;

const KEYS: [&str; 9] = ["a-b", "a/1", "a/2/x", "a/2/y", "b", "c/", "c/d", "z/q/r", "zz"];

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    for key in KEYS {
        c.put_object().bucket("box").key(key).body(ByteStream::from_static(b"")).send().await.unwrap();
    }
    (s, c)
}

struct Page {
    keys: Vec<String>,
    prefixes: Vec<String>,
    next: Option<String>,
}

async fn list(
    c: &aws_sdk_s3::Client,
    prefix: &str,
    delimiter: Option<&str>,
    max: Option<i32>,
    token: Option<String>,
) -> Page {
    let mut r = c.list_objects_v2().bucket("box").prefix(prefix);
    if let Some(d) = delimiter {
        r = r.delimiter(d);
    }
    if let Some(m) = max {
        r = r.max_keys(m);
    }
    if let Some(t) = token {
        r = r.continuation_token(t);
    }
    let out = r.send().await.unwrap();
    assert_eq!(out.key_count(), Some((out.contents().len() + out.common_prefixes().len()) as i32));
    Page {
        keys: out.contents().iter().map(|o| o.key().unwrap().to_string()).collect(),
        prefixes: out.common_prefixes().iter().map(|p| p.prefix().unwrap().to_string()).collect(),
        next: out.next_continuation_token().map(String::from),
    }
}

#[tokio::test]
async fn everything_in_byte_order() {
    let (_s, c) = setup().await;
    let p = list(&c, "", None, None, None).await;
    // `a-b` sorts before `a/1`, though a walk of the tree meets `a` first
    assert_eq!(p.keys, KEYS);
    assert!(p.prefixes.is_empty());
    assert!(p.next.is_none());
}

#[tokio::test]
async fn delimiter() {
    let (_s, c) = setup().await;
    let p = list(&c, "", Some("/"), None, None).await;
    assert_eq!(p.keys, ["a-b", "b", "zz"]);
    assert_eq!(p.prefixes, ["a/", "c/", "z/"]);
    let p = list(&c, "a/", Some("/"), None, None).await;
    assert_eq!(p.keys, ["a/1"]);
    assert_eq!(p.prefixes, ["a/2/"]);
    // the marker of a folder made on purpose is listed under its own prefix
    let p = list(&c, "c/", Some("/"), None, None).await;
    assert_eq!(p.keys, ["c/", "c/d"]);
}

#[tokio::test]
async fn prefixes_that_end_inside_a_name() {
    let (_s, c) = setup().await;
    assert_eq!(list(&c, "a", None, None, None).await.keys, ["a-b", "a/1", "a/2/x", "a/2/y"]);
    let p = list(&c, "a", Some("/"), None, None).await;
    assert_eq!((p.keys, p.prefixes), (vec!["a-b".to_string()], vec!["a/".to_string()]));
    assert_eq!(list(&c, "a/2/", None, None, None).await.keys, ["a/2/x", "a/2/y"]);
    assert_eq!(list(&c, "z", None, None, None).await.keys, ["z/q/r", "zz"]);
    assert!(list(&c, "nothing/", None, None, None).await.keys.is_empty());
    assert!(list(&c, "b/", None, None, None).await.keys.is_empty(), "b is a file");
}

#[tokio::test]
async fn other_delimiters() {
    let (_s, c) = setup().await;
    let p = list(&c, "", Some("-"), None, None).await;
    assert_eq!(p.prefixes, ["a-"]);
    assert_eq!(p.keys.len(), KEYS.len() - 1);
    let p = list(&c, "a/", Some("2"), None, None).await;
    assert_eq!((p.keys, p.prefixes), (vec!["a/1".to_string()], vec!["a/2".to_string()]));
}

#[tokio::test]
async fn pages() {
    let (_s, c) = setup().await;
    let mut all = Vec::new();
    let mut token = None;
    let mut pages = 0;
    loop {
        let p = list(&c, "", None, Some(2), token).await;
        assert!(p.keys.len() <= 2);
        all.extend(p.keys);
        pages += 1;
        match p.next {
            Some(t) => token = Some(t),
            None => break,
        }
    }
    assert_eq!(all, KEYS);
    assert_eq!(pages, 5);
    // prefixes count towards a page
    let p = list(&c, "", Some("/"), Some(4), None).await;
    assert_eq!(
        (p.keys, p.prefixes),
        (vec!["a-b".to_string(), "b".to_string()], vec!["a/".to_string(), "c/".to_string()])
    );
    let p = list(&c, "", Some("/"), Some(4), p.next).await;
    assert_eq!((p.keys, p.prefixes), (vec!["zz".to_string()], vec!["z/".to_string()]));
    assert!(p.next.is_none());
}

#[tokio::test]
async fn start_after() {
    let (_s, c) = setup().await;
    let out = c.list_objects_v2().bucket("box").start_after("a/2/x").send().await.unwrap();
    let keys: Vec<_> = out.contents().iter().map(|o| o.key().unwrap()).collect();
    assert_eq!(keys, ["a/2/y", "b", "c/", "c/d", "z/q/r", "zz"]);
    let out = c.list_objects_v2().bucket("box").max_keys(0).send().await.unwrap();
    assert!(out.contents().is_empty());
}

#[tokio::test]
async fn details_of_each_object() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    c.put_object().bucket("box").key("h").body(ByteStream::from_static(b"hello")).send().await.unwrap();
    let out = c.list_objects_v2().bucket("box").send().await.unwrap();
    let o = &out.contents()[0];
    assert_eq!(o.size(), Some(5));
    assert_eq!(o.e_tag(), Some("\"5d41402abc4b2a76b9719d911017c592\""));
    assert!(o.last_modified().is_some());
    assert_eq!(out.name(), Some("box"));
    assert_eq!(code(c.list_objects_v2().bucket("nobox").send().await), "NoSuchBucket");
}

// Deleted objects are in the trash, not in listings.
#[tokio::test]
async fn trash_is_not_listed() {
    let (_s, c) = setup().await;
    c.delete_object().bucket("box").key("a/1").send().await.unwrap();
    c.delete_object().bucket("box").key("a/2/x").send().await.unwrap();
    c.delete_object().bucket("box").key("a/2/y").send().await.unwrap();
    let p = list(&c, "", Some("/"), None, None).await;
    assert_eq!(p.prefixes, ["c/", "z/"]);
}

#[tokio::test]
async fn list_objects_v1() {
    let (_s, c) = setup().await;
    let out = c.list_objects().bucket("box").max_keys(3).send().await.unwrap();
    let keys: Vec<_> = out.contents().iter().map(|o| o.key().unwrap()).collect();
    assert_eq!(keys, ["a-b", "a/1", "a/2/x"]);
    assert_eq!(out.is_truncated(), Some(true));
    let out = c.list_objects().bucket("box").marker("a/2/x").delimiter("/").send().await.unwrap();
    let keys: Vec<_> = out.contents().iter().map(|o| o.key().unwrap()).collect();
    let prefixes: Vec<_> = out.common_prefixes().iter().map(|p| p.prefix().unwrap()).collect();
    assert_eq!((keys, prefixes), (vec!["b", "zz"], vec!["c/", "z/"]));
    assert_eq!(out.is_truncated(), Some(false));
}

// Python's boto3 asks for URL-encoded keys.
#[tokio::test]
async fn url_encoded_keys() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    c.put_object().bucket("box").key("dir/a b+ü.txt").body(ByteStream::from_static(b"")).send().await.unwrap();
    let out = c
        .list_objects_v2()
        .bucket("box")
        .encoding_type(aws_sdk_s3::types::EncodingType::Url)
        .delimiter("/")
        .send()
        .await
        .unwrap();
    assert_eq!(out.common_prefixes()[0].prefix(), Some("dir/"));
    let out =
        c.list_objects_v2().bucket("box").encoding_type(aws_sdk_s3::types::EncodingType::Url).send().await.unwrap();
    assert_eq!(out.contents()[0].key(), Some("dir/a%20b%2B%C3%BC.txt"));
}
