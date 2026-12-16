//! HTTPS: the server's own TLS, with a certificate made for the test.

mod common;

use std::path::PathBuf;

use common::*;

/// A self-signed certificate for `localhost`, as PEM files in `dir`, and
/// the certificate's PEM for the client to trust.
fn certificate(dir: &std::path::Path) -> (PathBuf, PathBuf, Vec<u8>) {
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
    let (c, k) = (dir.join("cert.pem"), dir.join("key.pem"));
    std::fs::write(&c, cert.cert.pem()).unwrap();
    std::fs::write(&k, cert.signing_key.serialize_pem()).unwrap();
    (c, k, cert.cert.pem().into_bytes())
}

async fn start_tls(data: &std::path::Path, cert: &std::path::Path, key: &std::path::Path) -> u16 {
    let mut config = amqhorad::Config::new(data);
    config.credentials = Some((ACCESS_KEY.into(), SECRET_KEY.into()));
    let tls = amqhorad::tls_config(cert, key).unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let app = amqhorad::app(config).unwrap();
    tokio::spawn(async move { amqhorad::serve_tls(listener, app, tls, std::future::pending()).await.unwrap() });
    port
}

#[tokio::test]
async fn serves_https() {
    let dir = tempfile::tempdir().unwrap();
    let (cert, key, pem) = certificate(dir.path());
    let data = dir.path().join("data");
    std::fs::create_dir(&data).unwrap();
    let port = start_tls(&data, &cert, &key).await;

    let client =
        reqwest::Client::builder().add_root_certificate(reqwest::Certificate::from_pem(&pem).unwrap()).build().unwrap();
    let base = format!("https://localhost:{port}/dav");
    let put = client
        .request(reqwest::Method::from_bytes(b"MKCOL").unwrap(), format!("{base}/box/"))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .send()
        .await
        .unwrap();
    assert!(put.status().is_success() || put.status() == 405, "{}", put.status());
    let r = client
        .put(format!("{base}/box/hello.txt"))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .body("over TLS")
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{}", r.status());
    let r = client.get(format!("{base}/box/hello.txt")).basic_auth(ACCESS_KEY, Some(SECRET_KEY)).send().await.unwrap();
    assert_eq!(r.text().await.unwrap(), "over TLS");

    // a client that does not trust the certificate is refused
    assert!(reqwest::Client::new().get(format!("{base}/")).send().await.is_err());
    // plain HTTP on the TLS port gets no answer
    let plain = reqwest::Client::new().get(format!("http://127.0.0.1:{port}/dav/")).send().await;
    assert!(plain.is_err() || !plain.unwrap().status().is_success());
}

// A slow client that never finishes its handshake does not keep others out.
#[tokio::test]
async fn a_stalled_handshake_blocks_nobody() {
    let dir = tempfile::tempdir().unwrap();
    let (cert, key, pem) = certificate(dir.path());
    let port = start_tls(dir.path(), &cert, &key).await;
    let _idle = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
    let client = reqwest::Client::builder()
        .add_root_certificate(reqwest::Certificate::from_pem(&pem).unwrap())
        .timeout(std::time::Duration::from_secs(5))
        .build()
        .unwrap();
    let r = client
        .request(reqwest::Method::from_bytes(b"PROPFIND").unwrap(), format!("https://localhost:{port}/dav/"))
        .basic_auth(ACCESS_KEY, Some(SECRET_KEY))
        .header("Depth", "0")
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 207);
}

#[test]
fn unreadable_files_are_named() {
    let dir = tempfile::tempdir().unwrap();
    let (cert, _key, _) = certificate(dir.path());
    let missing = dir.path().join("missing.pem");
    let err = amqhorad::tls_config(&cert, &missing).unwrap_err().to_string();
    assert!(err.contains("missing.pem"), "{err}");
    // a certificate where the key should be
    let err = amqhorad::tls_config(&cert, &cert).unwrap_err().to_string();
    assert!(err.contains("cert.pem") && err.contains("key"), "{err}");
}
