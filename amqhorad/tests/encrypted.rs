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
// WebDAV.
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
        let f = ct.create_file(amqhora::Id::ROOT, "doc.txt", amqhora::FileOptions::new()).unwrap();
        ct.write(
            f,
            SECRET_TEXT,
            amqhora::VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed),
        )
        .unwrap();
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
    let _ = first;
}

/// Writes the container of bucket `plain` into `data`, as the command line
/// writes with a key: plain names, `doc.txt` with sealed content (every
/// version kept), and `plain.txt` with plain content.
fn plain_names_sealed_content(data: &std::path::Path) {
    let ct = amqhora::Container::create(data.join("plain.amqhora"), amqhora::CreateOptions::new()).unwrap();
    ct.encryption().add_password("pw", "").unwrap();
    let f = ct.create_file(amqhora::Id::ROOT, "doc.txt", amqhora::FileOptions::new()).unwrap();
    ct.write(f, SECRET_TEXT, amqhora::VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed))
        .unwrap();
    // every version kept, as the server keeps those of the files it makes
    ct.set_keep_copies(f, None).unwrap();
    let f = ct.create_file(amqhora::Id::ROOT, "plain.txt", amqhora::FileOptions::new()).unwrap();
    ct.write(f, b"plain", amqhora::VersionOptions::new().media_type("text/plain")).unwrap();
    ct.close().unwrap();
}

/// The versions of `doc.txt` in bucket `plain`: whether each is sealed,
/// oldest first.
fn doc_versions(s: &Server) -> Vec<bool> {
    let ct = amqhora::Container::open(s.data().join("plain.amqhora"), amqhora::OpenOptions::new()).unwrap();
    let f = ct.children(amqhora::Id::ROOT).unwrap().into_iter().find(|n| n.name.as_deref() == Some("doc.txt")).unwrap();
    ct.versions(f.id).unwrap().iter().map(|v| v.sealed).collect()
}

/// "ok", or the S3 error code of a failed call.
fn status<T: std::fmt::Debug, E>(r: Result<T, aws_sdk_s3::error::SdkError<E>>) -> String
where
    E: aws_sdk_s3::error::ProvideErrorMetadata + std::fmt::Debug,
{
    if r.is_ok() { "ok".into() } else { code(r) }
}

/// Every way of writing a new version of `doc.txt` in bucket `plain`: S3
/// PUT, multipart upload, CopyObject onto it, WebDAV PUT, empty and not;
/// the status of each, by name.
async fn writes_over_doc(s: &Server) -> Vec<(&'static str, String)> {
    let c = s.client();
    let mut got = Vec::new();
    let r = c.put_object().bucket("plain").key("doc.txt").body(ByteStream::from_static(b"put")).send().await;
    got.push(("PUT", status(r)));
    let id = c.create_multipart_upload().bucket("plain").key("doc.txt").send().await.unwrap();
    let id = id.upload_id().unwrap().to_string();
    let part = c
        .upload_part()
        .bucket("plain")
        .key("doc.txt")
        .upload_id(&id)
        .part_number(1)
        .body(ByteStream::from_static(b"multipart"))
        .send()
        .await
        .unwrap();
    let parts = aws_sdk_s3::types::CompletedMultipartUpload::builder()
        .parts(aws_sdk_s3::types::CompletedPart::builder().part_number(1).e_tag(part.e_tag().unwrap()).build())
        .build();
    let r = c
        .complete_multipart_upload()
        .bucket("plain")
        .key("doc.txt")
        .upload_id(&id)
        .multipart_upload(parts)
        .send()
        .await;
    got.push(("multipart", status(r)));
    let r = c.copy_object().bucket("plain").key("doc.txt").copy_source("plain/plain.txt").send().await;
    got.push(("CopyObject", status(r)));
    let dav = |method: &str, path: &str| {
        reqwest::Client::new()
            .request(reqwest::Method::from_bytes(method.as_bytes()).unwrap(), format!("{}/dav{path}", s.url()))
            .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
    };
    let r = dav("PUT", "/plain/doc.txt").body("").send().await.unwrap();
    got.push(("WebDAV empty PUT", r.status().as_u16().to_string()));
    let r = dav("PUT", "/plain/doc.txt").body("dav put").send().await.unwrap();
    got.push(("WebDAV PUT", r.status().as_u16().to_string()));
    got
}

// Sealing is sticky: without the bucket's password the server cannot seal,
// so a new version over sealed content is refused, 403 over S3 and WebDAV,
// and the file keeps its versions. A partial PUT would read the sealed
// content first, which is refused too.
#[tokio::test]
async fn writes_over_sealed_content_without_the_password_are_refused() {
    let s = Server::start().await;
    plain_names_sealed_content(&s.data());
    let got = writes_over_doc(&s).await;
    let want: Vec<(&str, String)> = vec![
        ("PUT", "AccessDenied".into()),
        ("multipart", "AccessDenied".into()),
        ("CopyObject", "AccessDenied".into()),
        ("WebDAV empty PUT", "403".into()),
        ("WebDAV PUT", "403".into()),
    ];
    assert_eq!(got, want);
    let r = reqwest::Client::new()
        .put(format!("{}/dav/plain/doc.txt", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .header("Content-Range", "bytes 0-1/*")
        .body("xy")
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), reqwest::StatusCode::FORBIDDEN);
    assert_eq!(doc_versions(&s), [true]);
    // a file whose content is plain takes new versions as before
    s.client()
        .put_object()
        .bucket("plain")
        .key("plain.txt")
        .body(ByteStream::from_static(b"two"))
        .send()
        .await
        .unwrap();
    // a WebDAV COPY of the sealed content with Overwrite: T is refused
    // before the file there goes to the trash
    let r = reqwest::Client::new()
        .request(reqwest::Method::from_bytes(b"COPY").unwrap(), format!("{}/dav/plain/doc.txt", s.url()))
        .header("Destination", format!("{}/dav/plain/plain.txt", s.url()))
        .header("Overwrite", "T")
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), reqwest::StatusCode::FORBIDDEN);
    assert_eq!(get(&s.client(), "plain", "plain.txt").await.0, b"two");
    let markers = s.client().list_object_versions().bucket("plain").send().await.unwrap();
    assert!(markers.delete_markers().is_empty(), "{markers:?}");
    // the other way, it writes no version: the file there goes to the
    // trash, sealed as it is, and the copy takes its place
    let r = reqwest::Client::new()
        .request(reqwest::Method::from_bytes(b"COPY").unwrap(), format!("{}/dav/plain/plain.txt", s.url()))
        .header("Destination", format!("{}/dav/plain/doc.txt", s.url()))
        .header("Overwrite", "T")
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), reqwest::StatusCode::NO_CONTENT);
    assert_eq!(doc_versions(&s), [false]);
    assert_eq!(get(&s.client(), "plain", "doc.txt").await.0, b"two");
}

// With `allow_plain` each of those writes is plain instead, and can be
// read at once.
#[tokio::test]
async fn allow_plain_writes_plain_over_sealed_content() {
    let s = Server::start_with(|c| c.allow_plain = true).await;
    plain_names_sealed_content(&s.data());
    let got = writes_over_doc(&s).await;
    assert!(got.iter().all(|(_, status)| ["ok", "201", "204"].contains(&status.as_str())), "{got:?}");
    assert_eq!(doc_versions(&s), [true, false, false, false, false, false]);
    assert_eq!(get(&s.client(), "plain", "doc.txt").await.0, b"dav put");
}

/// Sends a WebDAV COPY or MOVE; its status.
async fn dav_copy(s: &Server, method: &str, from: &str, to: &str) -> reqwest::StatusCode {
    reqwest::Client::new()
        .request(reqwest::Method::from_bytes(method.as_bytes()).unwrap(), format!("{}/dav{from}", s.url()))
        .header("Destination", format!("{}/dav{to}", s.url()))
        .header("Overwrite", "F")
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .send()
        .await
        .unwrap()
        .status()
}

// A copy of sealed content, or of a folder that holds sealed content or a
// sealed name at any depth, needs the source bucket's password: over S3
// and WebDAV, within a bucket and between buckets, 403 where the server has
// not got it. A MOVE within a bucket reads nothing and moves.
#[tokio::test]
async fn copies_of_sealed_content_need_the_password() {
    let s = Server::start().await;
    s.client().create_bucket().bucket("other").send().await.unwrap();
    // plain names, sealed content and a sealed name further down, as the
    // command line writes with a key
    let path = s.data().join("plain.amqhora");
    {
        let ct = amqhora::Container::create(&path, amqhora::CreateOptions::new()).unwrap();
        ct.encryption().add_password("pw", "").unwrap();
        let sealed = || amqhora::VersionOptions::new().sealing(amqhora::Sealing::Sealed);
        let f = ct.create_file(amqhora::Id::ROOT, "doc.txt", amqhora::FileOptions::new()).unwrap();
        ct.write(f, SECRET_TEXT, sealed().media_type("text/plain")).unwrap();
        let dir = ct.create_folder(amqhora::Id::ROOT, "dir").unwrap();
        let f = ct.create_file(dir, "in.txt", amqhora::FileOptions::new()).unwrap();
        ct.write(f, SECRET_TEXT, sealed().media_type("text/plain")).unwrap();
        let deep = ct.create_folder(amqhora::Id::ROOT, "deep").unwrap();
        let sub = ct.create_folder(deep, "sub").unwrap();
        ct.create_file(sub, "secret name.txt", amqhora::FileOptions::new().sealed_name(true)).unwrap();
        ct.close().unwrap();
    }
    let s = s.another().await;
    let c = s.client();
    let r = c.copy_object().bucket("plain").key("copy.txt").copy_source("plain/doc.txt").send().await;
    assert_eq!(code(r), "AccessDenied");
    let r = c.copy_object().bucket("other").key("copy.txt").copy_source("plain/doc.txt").send().await;
    assert_eq!(code(r), "AccessDenied");
    let forbidden = reqwest::StatusCode::FORBIDDEN;
    for (from, to) in [
        ("/plain/doc.txt", "/plain/copy.txt"),
        ("/plain/doc.txt", "/other/copy.txt"),
        ("/plain/dir/", "/plain/dir2/"),
        ("/plain/dir/", "/other/dir/"),
        ("/plain/deep/", "/plain/deep2/"),
        ("/plain/deep/", "/other/deep/"),
        ("/plain/dir/", "/new-bucket/"),
    ] {
        assert_eq!(dav_copy(&s, "COPY", from, to).await, forbidden, "COPY {from} {to}");
    }
    assert_eq!(dav_copy(&s, "MOVE", "/plain/dir/", "/other/dir/").await, forbidden);
    assert_eq!(dav_copy(&s, "MOVE", "/plain/deep/", "/other/deep/").await, forbidden);
    // nothing was made on the way
    let listed = c.list_objects_v2().bucket("other").send().await.unwrap();
    assert!(listed.contents().is_empty(), "{listed:?}");
    assert_eq!(code(c.head_bucket().bucket("new-bucket").send().await), "NotFound");
    let plain = c.list_objects_v2().bucket("plain").send().await.unwrap();
    let keys: Vec<&str> = plain.contents().iter().filter_map(|o| o.key()).collect();
    assert!(!keys.iter().any(|k| k.contains("copy") || k.contains('2')), "{keys:?}");
    // with `Overwrite: T` too, before the folder there goes to the trash
    let dav = |method: &str, path: &str| {
        reqwest::Client::new()
            .request(reqwest::Method::from_bytes(method.as_bytes()).unwrap(), format!("{}/dav{path}", s.url()))
            .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
    };
    assert_eq!(dav("MKCOL", "/plain/target/").send().await.unwrap().status(), reqwest::StatusCode::CREATED);
    let r = dav("COPY", "/plain/dir/")
        .header("Destination", format!("{}/dav/plain/target/", s.url()))
        .header("Overwrite", "T")
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), forbidden);
    assert_eq!(dav("PROPFIND", "/plain/target/").header("Depth", "0").send().await.unwrap().status(), 207);
    assert_eq!(dav_copy(&s, "MOVE", "/plain/dir/", "/plain/moved/").await, reqwest::StatusCode::CREATED);
}
