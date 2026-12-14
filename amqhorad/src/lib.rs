//! `amqhorad`: serves Amqhora containers over S3 and WebDAV, one bucket per
//! container file in a data folder. See `amqhorad/README.md`.

mod conditions;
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
use s3s::auth::SimpleAuth;
use s3s::service::S3ServiceBuilder;

pub use store::valid_bucket_name;

/// What the server serves and who may use it.
#[derive(Clone, Debug)]
pub struct Config {
    /// The folder of the containers: `<bucket>.amqhora` each.
    pub data: PathBuf,
    /// The access key and secret key every request must be signed with;
    /// `None` serves without authentication.
    pub credentials: Option<(String, String)>,
    /// Whether to serve SQL (Hrana) at `/sql/<bucket>`.
    pub sql: bool,
    /// Whether containers are in WAL mode while they are open.
    pub wal: bool,
    /// How many more connections each bucket opens for reads.
    pub readers: usize,
    /// How long an SQL stream may stay idle before it ends.
    pub sql_stream_timeout: Duration,
}

impl Config {
    /// Serves `data` without keys and without SQL, in WAL mode, with four
    /// read connections per bucket.
    pub fn new(data: impl Into<PathBuf>) -> Config {
        Config {
            data: data.into(),
            credentials: None,
            sql: false,
            wal: true,
            readers: 4,
            sql_stream_timeout: Duration::from_secs(10),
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
    let store = Arc::new(store::Store::new(&config.data, config.wal)?.readers(config.readers));
    let service = {
        let uploads = Arc::new(multipart::Uploads::new(&config.data)?);
        let mut b = S3ServiceBuilder::new(s3::AmqhoraS3 { store: store.clone(), uploads });
        if let Some((access, secret)) = &config.credentials {
            b.set_auth(SimpleAuth::from_single(access.clone(), secret.clone()));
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
            .filesystem(Box::new(dav::AmqhoraFs { store: store.clone() }))
            .locksystem(dav_server::memls::MemLs::new())
            .strip_prefix(DAV_PREFIX)
            .build_handler(),
    );
    let credentials = Arc::new(config.credentials);
    let creds = credentials.clone();
    let handler = move |req: axum::extract::Request| {
        let (dav, credentials) = (dav.clone(), creds.clone());
        async move {
            if !authorized(&req, &credentials) {
                return axum::response::Response::builder()
                    .status(http::StatusCode::UNAUTHORIZED)
                    .header(http::header::WWW_AUTHENTICATE, "Basic realm=\"amqhorad\", charset=\"UTF-8\"")
                    .body(axum::body::Body::empty())
                    .unwrap_or_default();
            }
            let res = dav.handle(req).await;
            res.map(axum::body::Body::new)
        }
    };
    let mut router = axum::Router::new();
    if let Some(sql) = sql {
        router = sql_routes(router, sql, credentials);
    }
    Ok(router
        .route(DAV_PREFIX, axum::routing::any(handler.clone()))
        .route(&format!("{DAV_PREFIX}/"), axum::routing::any(handler.clone()))
        .route(&format!("{DAV_PREFIX}/{{*path}}"), axum::routing::any(handler))
        .fallback_service(service))
}

/// The routes of the SQL personality, and a task that ends idle streams.
fn sql_routes(
    router: axum::Router,
    sql: Arc<sql::SqlService>,
    credentials: Arc<Option<(String, String)>>,
) -> axum::Router {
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
        let (sql, credentials) = (sql.clone(), credentials.clone());
        async move {
            if !authorized(&req, &credentials) {
                return (http::StatusCode::UNAUTHORIZED, "the secret key is needed as a bearer token").into_response();
            }
            let body = match axum::body::to_bytes(req.into_body(), 64 << 20).await {
                Ok(b) => b,
                Err(_) => return (http::StatusCode::PAYLOAD_TOO_LARGE, "the pipeline is too large").into_response(),
            };
            let outcome = tokio::task::spawn_blocking(move || sql.pipeline(&bucket, &body)).await;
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

/// Whether a WebDAV or SQL request carries the keys: Basic authentication
/// with the access key as user and the secret key as password, or the
/// secret key as a bearer token. Always without keys.
fn authorized(req: &axum::extract::Request, credentials: &Option<(String, String)>) -> bool {
    use base64::Engine;
    let Some((access, secret)) = credentials else { return true };
    let header = req.headers().get(http::header::AUTHORIZATION).and_then(|v| v.to_str().ok()).unwrap_or("");
    if let Some(token) = header.strip_prefix("Bearer ") {
        return same(token.trim().as_bytes(), secret.as_bytes());
    }
    let given =
        header.strip_prefix("Basic ").and_then(|v| base64::engine::general_purpose::STANDARD.decode(v.trim()).ok());
    let expected = format!("{access}:{secret}");
    given.is_some_and(|g| same(&g, expected.as_bytes()))
}

/// Compares in time that does not depend on where the bytes differ.
fn same(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |d, (x, y)| d | (x ^ y)) == 0
}
