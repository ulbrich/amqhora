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

// Headers and user metadata would be stored in plain text: an encrypted
// bucket refuses them, for single writes and for multipart uploads, and
// accepts the same write without them.
#[tokio::test]
async fn headers_are_refused_in_an_encrypted_bucket() {
    let s = Server::start_with(|c| with_password(c, "vault", "correct horse")).await;
    let c = s.client();
    c.create_bucket().bucket("vault").send().await.unwrap();
    let r = c
        .put_object()
        .bucket("vault")
        .key("a")
        .body(ByteStream::from_static(b"x"))
        .metadata("owner", "quartermaster-7")
        .send()
        .await;
    assert_eq!(code(r), "NotImplemented");
    let r = c.create_multipart_upload().bucket("vault").key("b").content_disposition("inline").send().await;
    assert_eq!(code(r), "NotImplemented");
    c.put_object().bucket("vault").key("a").body(ByteStream::from_static(b"x")).send().await.unwrap();
    assert!(!contains(&on_disk(&s, "vault"), b"quartermaster-7"));
}

/// Every byte under the server's own folder of the data folder.
fn spooled(s: &Server) -> Vec<u8> {
    fn walk(dir: &std::path::Path, out: &mut Vec<u8>) {
        for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let p = e.path();
            out.extend(p.to_string_lossy().as_bytes());
            if p.is_dir() {
                walk(&p, out);
            } else {
                out.extend(std::fs::read(&p).unwrap_or_default());
            }
        }
    }
    let mut out = Vec::new();
    walk(&s.data().join(".amqhorad"), &mut out);
    out
}

// The parts of a multipart upload into an encrypted bucket wait sealed: the
// spool holds neither their content nor its MD5, and after a restart with
// the same password the upload completes.
#[tokio::test]
async fn multipart_parts_wait_sealed() {
    use aws_sdk_s3::types::{CompletedMultipartUpload, CompletedPart};
    let s = Server::start_with(|c| with_password(c, "vault", "correct horse")).await;
    let c = s.client();
    c.create_bucket().bucket("vault").send().await.unwrap();
    let up = c.create_multipart_upload().bucket("vault").key("plans.txt").send().await.unwrap();
    let id = up.upload_id().unwrap().to_string();
    let part = c
        .upload_part()
        .bucket("vault")
        .key("plans.txt")
        .upload_id(&id)
        .part_number(1)
        .body(ByteStream::from_static(SECRET_TEXT))
        .send()
        .await
        .unwrap();
    let spool = spooled(&s);
    assert!(!contains(&spool, b"summer party"));
    let md5 = format!("{:x}", <md5::Md5 as md5::Digest>::digest(SECRET_TEXT));
    assert!(!contains(&spool, md5.as_bytes()), "the spool tells the MD5");
    assert_ne!(part.e_tag().unwrap().trim_matches('"'), md5);

    let again = s.another_with(|c| with_password(c, "vault", "correct horse")).await;
    let c = again.client();
    let listed = c.list_parts().bucket("vault").key("plans.txt").upload_id(&id).send().await.unwrap();
    assert_eq!(listed.parts()[0].size(), Some(SECRET_TEXT.len() as i64));
    assert_eq!(listed.parts()[0].e_tag(), part.e_tag());
    let done = CompletedMultipartUpload::builder()
        .parts(CompletedPart::builder().part_number(1).e_tag(part.e_tag().unwrap()).build())
        .build();
    c.complete_multipart_upload()
        .bucket("vault")
        .key("plans.txt")
        .upload_id(&id)
        .multipart_upload(done)
        .send()
        .await
        .unwrap();
    assert_eq!(get(&c, "vault", "plans.txt").await.0, SECRET_TEXT);
}

// A WebDAV upload and a copy in an encrypted bucket go through sealed spool
// files and arrive whole.
#[tokio::test]
async fn webdav_uploads_and_copies_arrive() {
    let s = Server::start_with(|c| with_password(c, "vault", "correct horse")).await;
    let c = s.client();
    c.create_bucket().bucket("vault").send().await.unwrap();
    let body = SECRET_TEXT.repeat(3000);
    let r = reqwest::Client::new()
        .put(format!("{}/dav/vault/big.txt", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .body(body.clone())
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    assert_eq!(get(&c, "vault", "big.txt").await.0, body);
    c.copy_object().bucket("vault").key("copy.txt").copy_source("vault/big.txt").send().await.unwrap();
    assert_eq!(get(&c, "vault", "copy.txt").await.0, body);
}

// Versions in an encrypted bucket list under their names, read through the
// library, and a delete marker undoes like in any other bucket.
#[tokio::test]
async fn versions_of_sealed_names() {
    let s = Server::start_with(|c| with_password(c, "vault", "correct horse")).await;
    let c = s.client();
    c.create_bucket().bucket("vault").send().await.unwrap();
    for body in [&b"one"[..], b"two"] {
        c.put_object().bucket("vault").key("dir/a.txt").body(ByteStream::from_static(body)).send().await.unwrap();
    }
    let listed = c.list_object_versions().bucket("vault").send().await.unwrap();
    let keys: Vec<_> = listed.versions().iter().map(|v| v.key().unwrap()).collect();
    assert_eq!(keys, ["dir/a.txt", "dir/a.txt"]);
    let marker = c.delete_object().bucket("vault").key("dir/a.txt").send().await.unwrap();
    let marker = marker.version_id().unwrap().to_string();
    let listed = c.list_object_versions().bucket("vault").send().await.unwrap();
    assert_eq!(listed.delete_markers().len(), 1);
    assert_eq!(listed.delete_markers()[0].key(), Some("dir/a.txt"));
    assert_eq!(listed.delete_markers()[0].version_id(), Some(marker.as_str()));
    c.delete_object().bucket("vault").key("dir/a.txt").version_id(&marker).send().await.unwrap();
    assert_eq!(get(&c, "vault", "dir/a.txt").await.0, b"two");
    assert!(!contains(&on_disk(&s, "vault"), b"a.txt"));
}

// Without the bucket's password the server cannot read sealed content: a
// GET of it is refused with 403 before the answer begins, over S3 and
// WebDAV. A write is plain, as the command line writes without a key, and
// can be read at once.
#[tokio::test]
async fn sealed_content_without_the_password() {
    let s = Server::start_with(|c| with_password(c, "box", "correct horse")).await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let sealed = s.client().put_object().bucket("box").key("doc.txt").body(ByteStream::from_static(SECRET_TEXT));
    let first = sealed.send().await.unwrap().version_id().unwrap().to_string();
    drop(s.client());

    let none = s.another_with(|c| c.passwords.clear()).await;
    let c = none.client();
    // sealed names stay out of listings; a key among them needs the key
    let r = c.get_object().bucket("box").key("doc.txt").send().await;
    assert_eq!(code(r), "AccessDenied");
    let listed = c.list_objects_v2().bucket("box").send().await.unwrap();
    assert!(listed.contents().is_empty());
    // a new name beside sealed ones: only the key can compare them
    let r = c.put_object().bucket("box").key("new.txt").body(ByteStream::from_static(b"x")).send().await;
    assert_eq!(code(r), "AccessDenied");

    // a container whose names are plain but content sealed: written with
    // the library and a key, as the command line's `cp --seal` does
    let path = none.data().join("plain.amqhora");
    {
        let ct = amqhora::Container::create(&path, amqhora::CreateOptions::new()).unwrap();
        ct.encryption().add_password("pw", "").unwrap();
        let f = ct.create_file(amqhora::Id::ROOT, "doc.txt").unwrap();
        ct.write(f, SECRET_TEXT, "text/plain", amqhora::VersionOptions::new().sealed(true)).unwrap();
        ct.close().unwrap();
    }
    let r = c.get_object().bucket("plain").key("doc.txt").send().await;
    assert_eq!(code(r), "AccessDenied");
    let r = reqwest::Client::new()
        .get(format!("{}/dav/plain/doc.txt", none.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), reqwest::StatusCode::FORBIDDEN);
    c.put_object().bucket("plain").key("doc.txt").body(ByteStream::from_static(b"new and plain")).send().await.unwrap();
    assert_eq!(get(&c, "plain", "doc.txt").await.0, b"new and plain");
    let _ = first;
}
