//! Accounts: several key pairs, each limited to some buckets or to reading,
//! over S3, WebDAV and SQL.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;
use reqwest::StatusCode;
use serde_json::{Value, json};

fn account(access: &str, secret: &str, buckets: &[&str], read_only: bool) -> amqhorad::Account {
    amqhorad::Account {
        access_key: access.into(),
        secret_key: secret.into(),
        buckets: buckets.iter().map(|b| b.to_string()).collect(),
        read_only,
        author: None,
        may_purge: false,
    }
}

/// The test keys may do everything; `viewer` may read `docs`; `team` may
/// use the buckets `team-…`.
async fn setup() -> Server {
    let s = Server::start_with(|c| {
        c.accounts = vec![
            account("viewer", "viewer-secret", &["docs"], true),
            account("team", "team-secret", &["team-*"], false),
        ];
    })
    .await;
    let admin = s.client();
    for b in ["docs", "other"] {
        admin.create_bucket().bucket(b).send().await.unwrap();
        admin.put_object().bucket(b).key("a.txt").body(ByteStream::from_static(b"hello")).send().await.unwrap();
    }
    s
}

async fn put(c: &aws_sdk_s3::Client, bucket: &str, key: &str) -> Result<(), String> {
    c.put_object().bucket(bucket).key(key).body(ByteStream::from_static(b"x")).send().await.map(|_| ()).map_err(|e| {
        e.as_service_error().and_then(aws_sdk_s3::error::ProvideErrorMetadata::code).unwrap_or("").to_string()
    })
}

#[tokio::test]
async fn s3_rights() {
    let s = setup().await;
    let viewer = s.client_with("viewer", "viewer-secret");
    let got = viewer.get_object().bucket("docs").key("a.txt").send().await.unwrap();
    assert_eq!(got.body.collect().await.unwrap().into_bytes().as_ref(), b"hello");
    assert_eq!(put(&viewer, "docs", "b.txt").await, Err("AccessDenied".into()));
    assert_eq!(code(viewer.get_object().bucket("other").key("a.txt").send().await), "AccessDenied");
    assert_eq!(code(viewer.delete_object().bucket("docs").key("a.txt").send().await), "AccessDenied");
    assert_eq!(code(viewer.create_bucket().bucket("new-one").send().await), "AccessDenied");
    let names = |out: aws_sdk_s3::operation::list_buckets::ListBucketsOutput| -> Vec<String> {
        out.buckets().iter().filter_map(|b| b.name().map(str::to_string)).collect()
    };
    assert_eq!(names(viewer.list_buckets().send().await.unwrap()), ["docs"]);
    assert_eq!(names(s.client().list_buckets().send().await.unwrap()), ["docs", "other"]);

    let team = s.client_with("team", "team-secret");
    team.create_bucket().bucket("team-a").send().await.unwrap();
    put(&team, "team-a", "b.txt").await.unwrap();
    assert_eq!(code(team.create_bucket().bucket("teamb").send().await), "AccessDenied");
    // a copy needs the right to read its source
    let copy = team.copy_object().bucket("team-a").key("c.txt").copy_source("other/a.txt").send().await;
    assert_eq!(code(copy), "AccessDenied");
    // unknown keys and wrong secrets
    assert_eq!(code(s.client_with("nobody", "x").list_buckets().send().await), "InvalidAccessKeyId");
    assert_eq!(code(s.client_with("team", "viewer-secret").list_buckets().send().await), "SignatureDoesNotMatch");
}

#[tokio::test]
async fn webdav_rights() {
    let s = setup().await;
    let http = reqwest::Client::new();
    let req = |m: &str, path: &str, user: (&str, &str)| {
        http.request(reqwest::Method::from_bytes(m.as_bytes()).unwrap(), format!("{}/dav{path}", s.url()))
            .basic_auth(user.0, Some(user.1))
    };
    let viewer = ("viewer", "viewer-secret");
    let r = req("GET", "/docs/a.txt", viewer).send().await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    assert_eq!(r.text().await.unwrap(), "hello");
    assert_eq!(req("PUT", "/docs/b.txt", viewer).body("x").send().await.unwrap().status(), StatusCode::FORBIDDEN);
    assert_eq!(req("GET", "/other/a.txt", viewer).send().await.unwrap().status(), StatusCode::NOT_FOUND);
    let listing = req("PROPFIND", "/", viewer).header("Depth", "1").send().await.unwrap().text().await.unwrap();
    assert!(listing.contains("/dav/docs/") && !listing.contains("/dav/other/"), "{listing}");
    let team = ("team", "team-secret");
    assert_eq!(req("MKCOL", "/team-b", team).send().await.unwrap().status(), StatusCode::CREATED);
    assert_eq!(req("MKCOL", "/elsewhere", team).send().await.unwrap().status(), StatusCode::FORBIDDEN);
    // a move into a bucket the key may not use
    let r = req("MOVE", "/team-b", team).send().await.unwrap();
    assert!(!r.status().is_success());
    assert_eq!(req("GET", "/docs/a.txt", ("viewer", "wrong")).send().await.unwrap().status(), StatusCode::UNAUTHORIZED);
}

async fn pipeline(s: &Server, bucket: &str, token: &str, baton: Option<&str>, requests: Value) -> (u16, Value) {
    let r = reqwest::Client::new()
        .post(format!("{}/sql/{bucket}/v2/pipeline", s.url()))
        .bearer_auth(token)
        .json(&json!({ "baton": baton, "requests": requests }))
        .send()
        .await
        .unwrap();
    let status = r.status().as_u16();
    (status, r.json().await.unwrap_or(Value::Null))
}

fn exec(sql: &str) -> Value {
    json!({"type": "execute", "stmt": {"sql": sql}})
}

#[tokio::test]
async fn sql_rights() {
    let s = setup().await;
    let (status, body) = pipeline(
        &s,
        "docs",
        SECRET_KEY,
        None,
        json!([exec("CREATE TABLE x_t (v TEXT)"), exec("INSERT INTO x_t VALUES ('a')"), {"type": "close"}]),
    )
    .await;
    assert_eq!(status, 200, "{body}");
    let (status, body) =
        pipeline(&s, "docs", "viewer-secret", None, json!([exec("SELECT v FROM x_t"), exec("INSERT INTO x_t VALUES ('b')"), exec("DELETE FROM x_t"), {"type": "close"}])).await;
    assert_eq!(status, 200);
    let results = body["results"].as_array().unwrap();
    assert_eq!(results[0]["type"], "ok", "{body}");
    assert_eq!(results[1]["type"], "error", "{body}");
    assert_eq!(results[2]["type"], "error", "{body}");
    assert!(results[1]["error"]["message"].as_str().unwrap().contains("only read"), "{body}");
    assert_eq!(pipeline(&s, "other", "viewer-secret", None, json!([exec("SELECT 1")])).await.0, 403);
    assert_eq!(pipeline(&s, "docs", "wrong", None, json!([exec("SELECT 1")])).await.0, 401);
    // a stream belongs to the key that began it
    let (_, body) = pipeline(&s, "docs", SECRET_KEY, None, json!([exec("SELECT 1")])).await;
    let baton = body["baton"].as_str().unwrap().to_string();
    let (status, _) = pipeline(&s, "docs", "viewer-secret", Some(&baton), json!([exec("SELECT 1")])).await;
    assert_eq!(status, 400);
    let (_, body) =
        pipeline(&s, "docs", "viewer-secret", None, json!([exec("SELECT count(*) FROM x_t"), {"type": "close"}])).await;
    assert_eq!(body["results"][0]["response"]["result"]["rows"][0][0]["value"], "1");
}

#[tokio::test]
async fn keys_must_differ() {
    let dir = tempfile::tempdir().unwrap();
    let mut config = amqhorad::Config::new(dir.path());
    config.credentials = Some(("a".into(), "same".into()));
    config.accounts = vec![account("b", "same", &["*"], false)];
    assert!(amqhorad::app(config).is_err());
}

// A key that may only read runs only deferred transactions: BEGIN IMMEDIATE
// and BEGIN EXCLUSIVE would take the file's write lock, and with it the
// writers' turn, from those who may write.
#[tokio::test]
async fn sql_reads_in_deferred_transactions_only() {
    let s = setup().await;
    let (status, body) = pipeline(
        &s,
        "docs",
        SECRET_KEY,
        None,
        json!([exec("CREATE TABLE x_t (v TEXT)"), exec("INSERT INTO x_t VALUES ('a')"), {"type": "close"}]),
    )
    .await;
    assert_eq!(status, 200, "{body}");
    for begin in ["BEGIN IMMEDIATE", "begin /* now */ exclusive transaction", "BEGIN EXCLUSIVE"] {
        let (status, body) = pipeline(&s, "docs", "viewer-secret", None, json!([exec(begin)])).await;
        assert_eq!(status, 200, "{body}");
        let r = &body["results"][0];
        assert_eq!(r["type"], "error", "{begin}: {body}");
        assert!(r["error"]["message"].as_str().unwrap().contains("only read"), "{body}");
        let viewer_baton = body["baton"].as_str().map(str::to_string);
        // nothing was begun, so a writer is not kept waiting
        let started = std::time::Instant::now();
        let (_, body) = pipeline(
            &s,
            "docs",
            SECRET_KEY,
            None,
            json!([exec("BEGIN IMMEDIATE"), exec("INSERT INTO x_t VALUES ('b')"), exec("COMMIT"), {"type": "close"}]),
        )
        .await;
        assert_eq!(body["results"][2]["type"], "ok", "{begin}: {body}");
        assert!(started.elapsed() < std::time::Duration::from_secs(1), "{begin}");
        if let Some(baton) = viewer_baton {
            pipeline(&s, "docs", "viewer-secret", Some(&baton), json!([{"type": "close"}])).await;
        }
    }
    // a deferred transaction reads as it should
    let (status, body) = pipeline(
        &s,
        "docs",
        "viewer-secret",
        None,
        json!([exec("BEGIN"), exec("SELECT count(*) FROM x_t"), exec("SAVEPOINT s"), exec("RELEASE s"), exec("COMMIT"), {"type": "close"}]),
    )
    .await;
    assert_eq!(status, 200);
    for r in body["results"].as_array().unwrap() {
        assert_eq!(r["type"], "ok", "{body}");
    }
    assert_eq!(body["results"][1]["response"]["result"]["rows"][0][0]["value"], "4");
}
