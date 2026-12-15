//! `amqhorad`: serves Amqhora containers over S3 and WebDAV, one bucket per
//! container file in a data folder. See `amqhorad/README.md`.

mod access;
mod conditions;
pub mod config;
mod dav;
mod listing;
mod multipart;
mod objects;
mod s3;
mod sql;
mod store;
mod streams;
mod versions;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use axum::error_handling::HandleError;
use s3s::service::S3ServiceBuilder;

pub use access::Account;
pub use store::valid_bucket_name;

use access::Accounts;

/// What the server serves and who may use it.
#[derive(Clone, Debug)]
pub struct Config {
    /// The folder of the containers: `<bucket>.amqhora` each.
    pub data: PathBuf,
    /// The access key and secret key every request must be signed with;
    /// `None` serves without authentication.
    pub credentials: Option<(String, String)>,
    /// More key pairs, each with the buckets it may use and whether it
    /// may only read. With neither these nor `credentials`, the server
    /// serves without authentication.
    pub accounts: Vec<Account>,
    /// The passwords of encrypted buckets, by bucket name: such a bucket is
    /// unlocked when it opens, and new names and content in it are sealed.
    pub passwords: std::collections::HashMap<String, String>,
    /// Whether to serve SQL (Hrana) at `/sql/<bucket>`.
    pub sql: bool,
    /// Whether containers are in WAL mode while they are open.
    pub wal: bool,
    /// How many more connections each bucket opens for reads.
    pub readers: usize,
    /// How long an SQL stream may stay idle before it ends.
    pub sql_stream_timeout: Duration,
    /// Whether commits reach the disk itself on macOS, not only the
    /// drive's cache (`amqhora::OpenOptions::full_sync`); other systems
    /// ignore it.
    pub full_sync: bool,
}

impl Config {
    /// Serves `data` without keys and without SQL, in WAL mode, with four
    /// read connections per bucket, and with full syncs on macOS.
    pub fn new(data: impl Into<PathBuf>) -> Config {
        Config {
            data: data.into(),
            credentials: None,
            accounts: Vec::new(),
            passwords: std::collections::HashMap::new(),
            sql: false,
            wal: true,
            readers: 4,
            sql_stream_timeout: Duration::from_secs(10),
            full_sync: cfg!(target_vendor = "apple"),
        }
    }
}

/// The prefix of the SQL personality; no bucket may have its name.
pub const SQL_PREFIX: &str = "/sql";

/// The prefix of the WebDAV personality; no bucket may have its name.
pub const DAV_PREFIX: &str = "/dav";

/// Serves `app` on `listener` until `shutdown` completes, without Nagle's
/// algorithm: with it, a small response waited for the client's delayed
/// acknowledgement, up to 40 ms on Linux.
pub async fn serve(
    listener: tokio::net::TcpListener,
    app: axum::Router,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> std::io::Result<()> {
    use axum::serve::ListenerExt;
    let listener = listener.tap_io(|tcp| {
        let _ = tcp.set_nodelay(true);
    });
    axum::serve(listener, app).with_graceful_shutdown(shutdown).await
}

/// The HTTP application: WebDAV under `/dav`, S3 everywhere else.
pub fn app(config: Config) -> std::io::Result<axum::Router> {
    let store = Arc::new(
        store::Store::new(&config.data, config.wal)?
            .readers(config.readers)
            .full_sync(config.full_sync)
            .passwords(config.passwords.clone()),
    );
    let mut accounts: Vec<Account> = config.credentials.iter().map(|(a, s)| Account::full(a, s)).collect();
    accounts.extend(config.accounts.iter().cloned());
    if let Some(a) = accounts.iter().enumerate().find_map(|(i, a)| {
        accounts[..i].iter().any(|b| b.access_key == a.access_key || b.secret_key == a.secret_key).then_some(a)
    }) {
        return Err(std::io::Error::other(format!(
            "two accounts share the access key or the secret key of {}",
            a.access_key
        )));
    }
    let accounts = Accounts::new(accounts);
    let service = {
        let uploads = Arc::new(multipart::Uploads::new(&config.data)?);
        let mut b = S3ServiceBuilder::new(s3::AmqhoraS3 { store: store.clone(), uploads });
        if !accounts.anonymous() {
            b.set_auth(accounts.clone());
            b.set_access(accounts.clone());
        }
        b.build()
    };
    let service = HandleError::new(service, |e: s3s::HttpError| async move {
        tracing::error!(?e, "S3 service error");
        (http::StatusCode::INTERNAL_SERVER_ERROR, "internal error")
    });
    let sql = config.sql.then(|| sql::SqlService::new(store.clone(), config.sql_stream_timeout));
    let dav = Arc::new(
        dav_server::DavHandler::builder()
            .locksystem(dav_server::memls::MemLs::new())
            .strip_prefix(DAV_PREFIX)
            // dav-server's default of 16 KiB makes many small body frames
            .read_buf_size(256 << 10)
            .build_handler(),
    );
    let (dav_store, dav_accounts) = (store.clone(), accounts.clone());
    let handler = move |req: axum::extract::Request| {
        let (dav, store, accounts) = (dav.clone(), dav_store.clone(), dav_accounts.clone());
        async move {
            let Some(who) = accounts.who(header(&req)) else {
                return axum::response::Response::builder()
                    .status(http::StatusCode::UNAUTHORIZED)
                    .header(http::header::WWW_AUTHENTICATE, "Basic realm=\"amqhorad\", charset=\"UTF-8\"")
                    .body(axum::body::Body::empty())
                    .unwrap_or_default();
            };
            let reads = matches!(req.method().as_str(), "GET" | "HEAD" | "OPTIONS" | "PROPFIND");
            if who.read_only() && !reads {
                return axum::response::Response::builder()
                    .status(http::StatusCode::FORBIDDEN)
                    .body(axum::body::Body::empty())
                    .unwrap_or_default();
            }
            let fs = dav::AmqhoraFs { store, who };
            let res = dav.handle_with(dav_server::DavConfig::new().filesystem(Box::new(fs)), req).await;
            res.map(axum::body::Body::new)
        }
    };
    let mut router = axum::Router::new();
    if let Some(sql) = sql {
        router = sql_routes(router, sql, accounts);
    }
    Ok(router
        .route(DAV_PREFIX, axum::routing::any(handler.clone()))
        .route(&format!("{DAV_PREFIX}/"), axum::routing::any(handler.clone()))
        .route(&format!("{DAV_PREFIX}/{{*path}}"), axum::routing::any(handler))
        .fallback_service(service))
}

/// The routes of the SQL personality, and a task that ends idle streams.
fn sql_routes(router: axum::Router, sql: Arc<sql::SqlService>, accounts: Accounts) -> axum::Router {
    use axum::extract::Path;
    use axum::response::IntoResponse;
    if let Ok(rt) = tokio::runtime::Handle::try_current() {
        let weak = Arc::downgrade(&sql);
        let every = sql.sweep_every();
        rt.spawn(async move {
            loop {
                tokio::time::sleep(every).await;
                let Some(sql) = weak.upgrade() else { return };
                sql.sweep();
            }
        });
    }
    let pipeline = move |Path(bucket): Path<String>, req: axum::extract::Request| {
        let (sql, accounts) = (sql.clone(), accounts.clone());
        async move {
            let Some(who) = accounts.who(header(&req)) else {
                return (http::StatusCode::UNAUTHORIZED, "the secret key is needed as a bearer token").into_response();
            };
            if !who.may_use(&bucket) {
                return (http::StatusCode::FORBIDDEN, "this key may not use the bucket").into_response();
            }
            let body = match axum::body::to_bytes(req.into_body(), 64 << 20).await {
                Ok(b) => b,
                Err(_) => return (http::StatusCode::PAYLOAD_TOO_LARGE, "the pipeline is too large").into_response(),
            };
            let outcome = tokio::task::spawn_blocking(move || sql.pipeline(&bucket, &body, &who)).await;
            match outcome {
                Ok(sql::Outcome::Ok(v)) => axum::Json(v).into_response(),
                Ok(sql::Outcome::Failed(status, message)) => {
                    let status = http::StatusCode::from_u16(status).unwrap_or(http::StatusCode::BAD_REQUEST);
                    (status, axum::Json(serde_json::json!({ "message": message }))).into_response()
                }
                Err(_) => http::StatusCode::INTERNAL_SERVER_ERROR.into_response(),
            }
        }
    };
    let version = || async { http::StatusCode::OK };
    router
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v2"), axum::routing::get(version))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v3"), axum::routing::get(version))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v2/pipeline"), axum::routing::post(pipeline.clone()))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v3/pipeline"), axum::routing::post(pipeline))
}

/// The `Authorization` header of a request, if it is text.
fn header(req: &axum::extract::Request) -> Option<&str> {
    req.headers().get(http::header::AUTHORIZATION).and_then(|v| v.to_str().ok())
}
