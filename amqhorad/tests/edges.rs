//! The edges: what other programs set in a container, and requests that
//! are almost right.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;
use reqwest::{Method, StatusCode};

async fn setup() -> (Server, aws_sdk_s3::Client) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    (s, c)
}

async fn put(c: &aws_sdk_s3::Client, key: &str, body: &'static [u8]) -> String {
    let out = c.put_object().bucket("box").key(key).body(ByteStream::from_static(body)).send().await.unwrap();
    out.version_id().unwrap_or_default().to_string()
}

fn dav(s: &Server, method: &str, path: &str) -> reqwest::RequestBuilder {
    reqwest::Client::new()
        .request(Method::from_bytes(method.as_bytes()).unwrap(), format!("{}/dav{path}", s.url()))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
}

/// Opens the bucket's container next to the server, as another program would.
fn container(s: &Server) -> amqhora::Container {
    amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap()
}

// Read-only and non-deletable files, set by another program.
#[tokio::test]
async fn flags_set_elsewhere() {
    let (s, c) = setup().await;
    put(&c, "ro.txt", b"x").await;
    put(&c, "keep.txt", b"x").await;
    let ct = container(&s);
    ct.set_writable(ct.node_at("ro.txt").unwrap().id, false).unwrap();
    ct.set_deletable(ct.node_at("keep.txt").unwrap().id, false).unwrap();
    drop(ct);
    let r = c.put_object().bucket("box").key("ro.txt").body(ByteStream::from_static(b"y")).send().await;
    assert_eq!(code(r), "AccessDenied");
    assert_eq!(code(c.delete_object().bucket("box").key("keep.txt").send().await), "AccessDenied");
    let r = dav(&s, "PUT", "/box/ro.txt").body("y").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::FORBIDDEN);
    let r = dav(&s, "DELETE", "/box/keep.txt").send().await.unwrap();
    assert!(r.status() == StatusCode::FORBIDDEN || r.status() == StatusCode::MULTI_STATUS, "{}", r.status());
    assert_eq!(c.get_object().bucket("box").key("keep.txt").send().await.unwrap().content_length(), Some(1));
}

#[tokio::test]
async fn conditional_deletes() {
    let (_s, c) = setup().await;
    put(&c, "f", b"hello").await;
    let etag = "\"5d41402abc4b2a76b9719d911017c592\"";
    let r = c.delete_object().bucket("box").key("f").if_match("\"other\"").send().await;
    assert_eq!(code(r), "PreconditionFailed");
    assert_eq!(code(c.delete_object().bucket("box").key("nope").if_match(etag).send().await), "NoSuchKey");
    let out = c.delete_object().bucket("box").key("f").if_match(etag).send().await.unwrap();
    assert_eq!(out.delete_marker(), Some(true));
}

#[tokio::test]
async fn copy_one_version() {
    let (_s, c) = setup().await;
    let v1 = put(&c, "f", b"old").await;
    put(&c, "f", b"new").await;
    let out = c.copy_object().bucket("box").key("g").copy_source(format!("box/f?versionId={v1}")).send().await.unwrap();
    assert_eq!(out.copy_source_version_id(), Some(v1.as_str()));
    let got = c.get_object().bucket("box").key("g").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"old");
}

#[tokio::test]
async fn pages_of_parts() {
    let (_s, c) = setup().await;
    let id = c.create_multipart_upload().bucket("box").key("k").send().await.unwrap().upload_id().unwrap().to_string();
    for n in 1..=3 {
        c.upload_part()
            .bucket("box")
            .key("k")
            .upload_id(&id)
            .part_number(n)
            .body(ByteStream::from_static(b"p"))
            .send()
            .await
            .unwrap();
    }
    let out = c.list_parts().bucket("box").key("k").upload_id(&id).max_parts(2).send().await.unwrap();
    assert_eq!(out.parts().len(), 2);
    assert_eq!((out.is_truncated(), out.next_part_number_marker()), (Some(true), Some("2")));
    let out = c.list_parts().bucket("box").key("k").upload_id(&id).part_number_marker("2").send().await.unwrap();
    assert_eq!(out.parts().len(), 1);
    assert_eq!(out.is_truncated(), Some(false));
}

#[tokio::test]
async fn copy_ranges_that_are_wrong() {
    let (_s, c) = setup().await;
    put(&c, "src", b"0123456789").await;
    let id = c.create_multipart_upload().bucket("box").key("k").send().await.unwrap().upload_id().unwrap().to_string();
    let copy = |range: &str| {
        c.upload_part_copy()
            .bucket("box")
            .key("k")
            .upload_id(&id)
            .part_number(1)
            .copy_source("box/src")
            .copy_source_range(range)
            .send()
    };
    assert_eq!(code(copy("bytes=x-3").await), "InvalidArgument");
    assert_eq!(code(copy("3-4").await), "InvalidArgument");
    assert_eq!(code(copy("bytes=5-10").await), "InvalidRange");
    assert_eq!(code(copy("bytes=5-4").await), "InvalidRange");
    let r = c
        .upload_part_copy()
        .bucket("box")
        .key("k")
        .upload_id(&id)
        .part_number(1)
        .copy_source("box/src")
        .copy_source_if_none_match("*")
        .send()
        .await;
    assert_eq!(code(r), "PreconditionFailed");
}

#[tokio::test]
async fn continuation_tokens_from_elsewhere() {
    let (_s, c) = setup().await;
    let r = c.list_objects_v2().bucket("box").continuation_token("not hex").send().await;
    assert_eq!(code(r), "InvalidArgument");
    let r = c.list_objects_v2().bucket("box").continuation_token("ff").send().await;
    assert_eq!(code(r), "InvalidArgument", "hex, but not UTF-8");
}

// Deleting the marker of a folder that holds something: the folder stays
// while it does, then goes with its last object.
#[tokio::test]
async fn markers_of_folders_that_hold_something() {
    let (s, c) = setup().await;
    put(&c, "keep/", b"").await;
    put(&c, "keep/a", b"x").await;
    c.delete_object().bucket("box").key("keep/").send().await.unwrap();
    assert!(container(&s).node_at("keep").is_ok());
    c.delete_object().bucket("box").key("keep/a").send().await.unwrap();
    assert!(container(&s).node_at("keep").is_err());
    // a folder marker of a file, and a file key of a folder, delete nothing
    put(&c, "f", b"x").await;
    put(&c, "d/x", b"x").await;
    c.delete_object().bucket("box").key("f/").send().await.unwrap();
    c.delete_object().bucket("box").key("d").send().await.unwrap();
    assert!(container(&s).node_at("f").is_ok() && container(&s).node_at("d/x").is_ok());
    // versions of a folder
    let r = c.get_object().bucket("box").key("d/").version_id("0190a1b2-0000-7000-8000-000000000000").send().await;
    assert_eq!(code(r), "NoSuchVersion");
}

// The folder of a deleted object came back with a new object in it: the
// old one cannot come back over the new one.
#[tokio::test]
async fn restore_into_a_folder_made_again() {
    let (_s, c) = setup().await;
    put(&c, "d/f", b"old").await;
    let marker = c.delete_object().bucket("box").key("d/f").send().await.unwrap().version_id().unwrap().to_string();
    put(&c, "d/f", b"new").await;
    let r = c.delete_object().bucket("box").key("d/f").version_id(&marker).send().await;
    assert_eq!(code(r), "ObjectConflict");
    // a marker under another key is no version of this one
    put(&c, "e/g", b"x").await;
    let r = c.delete_object().bucket("box").key("e/g").version_id(&marker).send().await;
    assert_eq!(code(r), "NoSuchVersion");
}

#[tokio::test]
async fn webdav_refusals() {
    let (s, c) = setup().await;
    put(&c, "file", b"0123456789").await;
    let status = |r: reqwest::Response| r.status();
    // nothing goes into a file, and a file is no folder
    for r in [dav(&s, "PUT", "/box/file/x").body("x"), dav(&s, "MKCOL", "/box/file/sub")] {
        let code = status(r.send().await.unwrap());
        assert!(code == StatusCode::CONFLICT || code == StatusCode::FORBIDDEN, "{code}");
    }
    let r = dav(&s, "PROPFIND", "/box/file").header("Depth", "0").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::MULTI_STATUS);
    assert!(r.text().await.unwrap().contains("<D:getcontentlength>10</D:getcontentlength>"));
    // names the format refuses
    assert_eq!(status(dav(&s, "PUT", "/box/a%01b").body("x").send().await.unwrap()), StatusCode::FORBIDDEN);
    assert_eq!(status(dav(&s, "MKCOL", "/box/c%7Fd").send().await.unwrap()), StatusCode::FORBIDDEN);
    // a path that is not UTF-8
    assert_eq!(status(dav(&s, "GET", "/box/%FF").send().await.unwrap()), StatusCode::NOT_FOUND);
    // the top cannot be moved or copied
    let r = dav(&s, "MOVE", "/box/file").header("Destination", format!("{}/dav/file2", s.url())).send().await.unwrap();
    assert!(r.status().is_client_error(), "{}", r.status());
    // appends (SabreDAV's PATCH) keep what is there
    let r = dav(&s, "PATCH", "/box/file")
        .header("Content-Type", "application/x-sabredav-partialupdate")
        .header("X-Update-Range", "append")
        .body("+")
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    let got = dav(&s, "GET", "/box/file").send().await.unwrap().text().await.unwrap();
    assert_eq!(got, "0123456789+");
    // a range from the end
    let r = dav(&s, "GET", "/box/file").header("Range", "bytes=-3").send().await.unwrap();
    assert_eq!(r.text().await.unwrap(), "89+");
}

// A copy over WebDAV of a file without content, made by another program.
#[tokio::test]
async fn webdav_copy_of_an_empty_file() {
    let (s, _c) = setup().await;
    let ct = container(&s);
    ct.create_file(amqhora::Id::ROOT, "empty", amqhora::FileOptions::new()).unwrap();
    drop(ct);
    let r =
        dav(&s, "COPY", "/box/empty").header("Destination", format!("{}/dav/box/copy", s.url())).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::CREATED);
    let r = dav(&s, "GET", "/box/copy").send().await.unwrap();
    assert_eq!(r.headers()["content-length"], "0");
}

// A path deeper than the format allows (255 folders, R13) is a key it
// refuses: `InvalidObjectName` (400) over S3, 403 over WebDAV, as a name it
// refuses.
#[tokio::test]
async fn too_deep() {
    let (s, c) = setup().await;
    let deepest = "a/".repeat(255);
    put(&c, &deepest, b"").await;
    let r =
        c.put_object().bucket("box").key(format!("{deepest}f.txt")).body(ByteStream::from_static(b"x")).send().await;
    assert_eq!(code(r), "InvalidObjectName");
    let r = dav(&s, "MKCOL", &format!("/box/{deepest}b")).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::FORBIDDEN);
    let r = dav(&s, "PUT", &format!("/box/{deepest}f.txt")).body("x").send().await.unwrap();
    assert_eq!(r.status(), StatusCode::FORBIDDEN);
    // a folder copied where it would nest too deep: dav-server reports the
    // destination's 403 in a multistatus
    put(&c, "dir/sub/g.txt", b"g").await;
    let r = dav(&s, "COPY", "/box/dir/")
        .header("Destination", format!("{}/dav/box/{}dir/", s.url(), "a/".repeat(254)))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), StatusCode::MULTI_STATUS);
    let body = r.text().await.unwrap();
    assert!(body.contains("403 Forbidden"), "{body}");
}
