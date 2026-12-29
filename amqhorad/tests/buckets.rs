//! Buckets: one container file each in the data folder.

mod common;

use common::*;

async fn names(c: &aws_sdk_s3::Client) -> Vec<String> {
    let out = c.list_buckets().send().await.unwrap();
    out.buckets().iter().map(|b| b.name().unwrap().to_string()).collect()
}

#[tokio::test]
async fn create_list_head_delete() {
    let s = Server::start().await;
    let c = s.client();
    assert!(names(&c).await.is_empty());
    c.create_bucket().bucket("photos").send().await.unwrap();
    c.create_bucket().bucket("docs.2026").send().await.unwrap();
    assert_eq!(names(&c).await, ["docs.2026", "photos"]);
    // a bucket is a container file
    let file = s.data().join("photos.amqhora");
    amqhora::Container::open(&file, amqhora::OpenOptions::new()).unwrap().close().unwrap();
    c.head_bucket().bucket("photos").send().await.unwrap();
    assert_eq!(code(c.head_bucket().bucket("nothing").send().await), "NotFound");
    assert_eq!(code(c.create_bucket().bucket("photos").send().await), "BucketAlreadyOwnedByYou");
    c.delete_bucket().bucket("photos").send().await.unwrap();
    assert!(!file.exists());
    assert_eq!(names(&c).await, ["docs.2026"]);
    assert_eq!(code(c.delete_bucket().bucket("photos").send().await), "NoSuchBucket");
}

#[tokio::test]
async fn bucket_names_follow_s3_rules() {
    let s = Server::start().await;
    let c = s.client();
    for bad in ["ab", "Bad", "has_underscore", "-dash", "dash-", "a..b", "192.168.1.1", &"x".repeat(64)] {
        assert_eq!(code(c.create_bucket().bucket(bad).send().await), "InvalidBucketName", "{bad}");
    }
    assert!(names(&c).await.is_empty());
}

// Containers already in the data folder are buckets, under their name in
// lower case; other files are not.
#[tokio::test]
async fn existing_containers_are_buckets() {
    let dir = tempfile::tempdir().unwrap();
    for name in ["notes", "Experiments", "Not a bucket"] {
        let path = dir.path().join(format!("{name}.amqhora"));
        amqhora::Container::create(&path, amqhora::CreateOptions::new()).unwrap().close().unwrap();
    }
    std::fs::write(dir.path().join("readme.txt"), "not a container").unwrap();
    std::fs::write(dir.path().join("broken.amqhora"), "not a container either").unwrap();
    let s = Server::start_in(dir).await;
    let c = s.client();
    assert_eq!(names(&c).await, ["experiments", "notes"]);
    c.head_bucket().bucket("notes").send().await.unwrap();
    c.head_bucket().bucket("experiments").send().await.unwrap();
    assert_eq!(code(c.head_bucket().bucket("broken").send().await), "NotFound");
}

#[tokio::test]
async fn wrong_credentials_are_refused() {
    let s = Server::start().await;
    let c = s.client_with(ACCESS_KEY, "wrong");
    assert_eq!(code(c.list_buckets().send().await), "SignatureDoesNotMatch");
    let c = s.client_with("UNKNOWN", SECRET_KEY);
    assert_eq!(code(c.list_buckets().send().await), "InvalidAccessKeyId");
}

// DeleteBucket takes along what the server kept of the bucket: the
// container's -wal and -shm files, its multipart uploads, and its WebDAV
// locks. A bucket of the same name made later starts with none of them.
#[tokio::test]
async fn delete_bucket_leaves_nothing_behind() {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    c.put_object()
        .bucket("box")
        .key("f")
        .body(aws_sdk_s3::primitives::ByteStream::from_static(b"x"))
        .send()
        .await
        .unwrap();
    c.delete_object().bucket("box").key("f").send().await.unwrap();
    let upload = c.create_multipart_upload().bucket("box").key("big").send().await.unwrap();
    let id = upload.upload_id().unwrap().to_string();
    let lock = r#"<?xml version="1.0"?><D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>"#;
    let dav = |method: &str, path: &str| {
        reqwest::Client::new()
            .request(reqwest::Method::from_bytes(method.as_bytes()).unwrap(), format!("{}/dav{path}", s.url()))
            .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
    };
    let r = dav("LOCK", "/box/doc.txt").header("Depth", "0").body(lock).send().await.unwrap();
    assert!(r.status().is_success(), "{}", r.status());

    c.delete_bucket().bucket("box").send().await.unwrap();
    for suffix in ["", "-wal", "-shm", "-journal"] {
        assert!(!s.data().join(format!("box.amqhora{suffix}")).exists(), "{suffix}");
    }
    assert!(!s.data().join(".amqhorad/uploads").join(&id).exists());

    c.create_bucket().bucket("box").send().await.unwrap();
    let uploads = c.list_multipart_uploads().bucket("box").send().await.unwrap();
    assert!(uploads.uploads().is_empty());
    let r = dav("PUT", "/box/doc.txt").body("x").send().await.unwrap();
    assert_eq!(r.status(), reqwest::StatusCode::CREATED);
}
