//! Encrypted buckets: a bucket with a password seals the names and the
//! content of what is written to it.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;

const SECRET_TEXT: &[u8] = b"the plans for the summer party, which nobody may read";

fn with_password(c: &mut amqhorad::Config, bucket: &str, password: &str) {
    c.passwords.insert(bucket.into(), password.into());
}

/// The bucket's file and its write-ahead log, as bytes.
fn on_disk(s: &Server, bucket: &str) -> Vec<u8> {
    let mut all = Vec::new();
    for suffix in ["", "-wal"] {
        if let Ok(bytes) = std::fs::read(s.data().join(format!("{bucket}.amqhora{suffix}"))) {
            all.extend(bytes);
        }
    }
    all
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

fn etag_rows(s: &Server, bucket: &str) -> i64 {
    let conn = rusqlite::Connection::open(s.data().join(format!("{bucket}.amqhora"))).unwrap();
    conn.query_row("SELECT count(*) FROM x_amqhorad_objects", [], |r| r.get(0)).unwrap()
}

async fn get(c: &aws_sdk_s3::Client, bucket: &str, key: &str) -> (Vec<u8>, String) {
    let out = c.get_object().bucket(bucket).key(key).send().await.unwrap();
    let etag = out.e_tag().unwrap().to_string();
    (out.body.collect().await.unwrap().into_bytes().to_vec(), etag)
}

#[tokio::test]
async fn names_and_content_are_sealed() {
    let s = Server::start_with(|c| with_password(c, "vault", "correct horse")).await;
    let c = s.client();
    c.create_bucket().bucket("vault").send().await.unwrap();
    let put = c
        .put_object()
        .bucket("vault")
        .key("secret-folder/party-plans.txt")
        .body(ByteStream::from_static(SECRET_TEXT))
        .send()
        .await
        .unwrap();
    let (body, etag) = get(&c, "vault", "secret-folder/party-plans.txt").await;
    assert_eq!(body, SECRET_TEXT);
    assert_eq!(Some(etag.as_str()), put.e_tag());
    let listed = c.list_objects_v2().bucket("vault").send().await.unwrap();
    assert_eq!(listed.contents()[0].key(), Some("secret-folder/party-plans.txt"));
    assert_eq!(listed.contents()[0].e_tag(), Some(etag.as_str()));

    let disk = on_disk(&s, "vault");
    assert!(!contains(&disk, b"party-plans"));
    assert!(!contains(&disk, b"secret-folder"));
    assert!(!contains(&disk, b"summer party"));
    // an MD5 would tell whether a guess is right
    assert_eq!(etag_rows(&s, "vault"), 0);

    // after a restart with the same password
    let again = s.another_with(|c| with_password(c, "vault", "correct horse")).await;
    let (body, etag_again) = get(&again.client(), "vault", "secret-folder/party-plans.txt").await;
    assert_eq!(body, SECRET_TEXT);
    assert_eq!(etag_again, etag);
}

#[tokio::test]
async fn a_wrong_password_opens_nothing() {
    let s = Server::start_with(|c| with_password(c, "vault", "correct horse")).await;
    let c = s.client();
    c.create_bucket().bucket("vault").send().await.unwrap();
    c.put_object().bucket("vault").key("a.txt").body(ByteStream::from_static(SECRET_TEXT)).send().await.unwrap();

    let wrong = s.another_with(|c| with_password(c, "vault", "battery staple")).await;
    assert!(wrong.client().get_object().bucket("vault").key("a.txt").send().await.is_err());
    let none = s.another_with(|c| c.passwords.clear()).await;
    assert!(none.client().get_object().bucket("vault").key("a.txt").send().await.is_err());
}

#[tokio::test]
async fn a_plain_bucket_gains_a_password() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    c.put_object().bucket("box").key("old.txt").body(ByteStream::from_static(b"old and plain")).send().await.unwrap();
    assert_eq!(etag_rows(&s, "box"), 1);

    let sealed = s.another_with(|c| with_password(c, "box", "correct horse")).await;
    let c = sealed.client();
    c.put_object().bucket("box").key("new-name.txt").body(ByteStream::from_static(SECRET_TEXT)).send().await.unwrap();
    assert_eq!(get(&c, "box", "old.txt").await.0, b"old and plain");
    assert_eq!(get(&c, "box", "new-name.txt").await.0, SECRET_TEXT);
    let disk = on_disk(&sealed, "box");
    assert!(!contains(&disk, b"new-name"));
    assert!(!contains(&disk, b"summer party"));
}
