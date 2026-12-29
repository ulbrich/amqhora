//! Turning the endpoints off: S3 and WebDAV are on unless turned off, SQL,
//! sync and artefacts off unless turned on, and a server with none of them is
//! refused.

mod common;

use common::*;
use reqwest::StatusCode;

async fn status(method: &str, url: String) -> StatusCode {
    reqwest::Client::new()
        .request(reqwest::Method::from_bytes(method.as_bytes()).unwrap(), url)
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .send()
        .await
        .unwrap()
        .status()
}

#[tokio::test]
async fn webdav_without_s3() {
    let s = Server::start_with(|c| c.s3 = false).await;
    assert_eq!(status("MKCOL", format!("{}/dav/docs", s.url())).await, StatusCode::CREATED);
    assert_eq!(status("PROPFIND", format!("{}/dav/docs/", s.url())).await, StatusCode::MULTI_STATUS);
    // signed S3 requests find no S3
    let e = s.client().list_buckets().send().await.unwrap_err();
    assert_eq!(e.raw_response().map(|r| r.status().as_u16()), Some(404));
    let e = s.client().head_bucket().bucket("docs").send().await.unwrap_err();
    assert_eq!(e.raw_response().map(|r| r.status().as_u16()), Some(404));
    assert_eq!(status("GET", format!("{}/docs/a.txt", s.url())).await, StatusCode::NOT_FOUND);
    assert_eq!(status("POST", format!("{}/sql/docs/v2/pipeline", s.url())).await, StatusCode::UNSUPPORTED_MEDIA_TYPE);
}

#[tokio::test]
async fn s3_without_webdav() {
    let s = Server::start_with(|c| c.dav = false).await;
    s.client().create_bucket().bucket("docs").send().await.unwrap();
    for method in ["GET", "PROPFIND", "MKCOL", "PUT", "OPTIONS"] {
        for path in ["/dav", "/dav/", "/dav/docs/", "/dav/docs/a.txt"] {
            assert_eq!(status(method, format!("{}{path}", s.url())).await, StatusCode::NOT_FOUND, "{method} {path}");
        }
    }
    let names: Vec<_> = s
        .client()
        .list_buckets()
        .send()
        .await
        .unwrap()
        .buckets()
        .iter()
        .map(|b| b.name().unwrap().to_string())
        .collect();
    assert_eq!(names, ["docs"], "the /dav prefix never reached S3");
}

#[tokio::test]
async fn artefacts_alone() {
    let s = Server::start_with(|c| {
        c.s3 = false;
        c.dav = false;
        c.sql = false;
        c.artefacts = vec!["site".into()];
    })
    .await;
    assert_eq!(status("GET", format!("{}/", s.url())).await, StatusCode::NOT_FOUND);
    assert_eq!(status("PROPFIND", format!("{}/dav/", s.url())).await, StatusCode::NOT_FOUND);
    assert_eq!(status("GET", format!("{}/sql/site/v2", s.url())).await, StatusCode::NOT_FOUND);
    assert_eq!(
        status("GET", format!("{}/artefacts/site/", s.url())).await,
        StatusCode::NOT_FOUND,
        "no such bucket yet"
    );
}

#[test]
fn nothing_to_serve_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    let mut config = amqhorad::Config::new(&data);
    assert!(config.serves_something() && config.needs_keys(), "S3 and WebDAV by default");
    config.s3 = false;
    config.dav = false;
    assert!(!config.serves_something());
    let e = amqhorad::app(config.clone()).unwrap_err();
    assert_eq!(e.kind(), std::io::ErrorKind::InvalidInput);
    assert!(e.to_string().contains("nothing to serve"), "{e}");
    assert!(!data.exists(), "nothing is made");
    config.artefacts = vec!["site".into()];
    assert!(config.serves_something() && !config.needs_keys());
    config.artefacts.clear();
    config.sync = true;
    assert!(config.serves_something() && config.needs_keys());
    config.sync = false;
    config.sql = true;
    assert!(config.serves_something() && config.needs_keys());
}
