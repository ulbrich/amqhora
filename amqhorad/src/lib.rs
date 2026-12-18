//! `amqhorad`: serves Amqhora containers over S3, WebDAV and SQL (Hrana
//! over HTTP and WebSocket), one bucket per container file in a data folder.
//! See `amqhorad/README.md`.

mod access;
mod conditions;
pub mod config;
mod copies;
mod dav;
mod deadprops;
mod finder;
mod listing;
mod locks;
mod multipart;
mod objects;
mod placeholders;
mod s3;
mod sealed_spool;
mod sql;
mod store;
mod streams;
mod versions;

use std::path::PathBuf;
use std::sync::Arc;

use axum::error_handling::HandleError;
use s3s::service::S3ServiceBuilder;

pub use access::Account;
pub use finder::MacosMetadata;
pub use sql::SqlLimits;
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
    /// The limits of SQL: idle and write transactions, sockets, cursors,
    /// blocking tasks.
    pub sql_limits: SqlLimits,
    /// Whether commits reach the disk itself on macOS, not only the
    /// drive's cache (`amqhora::OpenOptions::full_sync`); other systems
    /// ignore it.
    pub full_sync: bool,
    /// Whether a new version over sealed content in a bucket without a
    /// password is written plain, with a warning in the log; otherwise it
    /// is refused (403), since the server cannot seal it.
    pub allow_plain: bool,
    /// What WebDAV does with the files macOS writes next to what Finder
    /// copies (`._NAME`, `.DS_Store`, …): keeps them in memory for a short
    /// time, or stores them like any file.
    pub macos_metadata: MacosMetadata,
    /// How long after a WebDAV PUT made a new file empty the same
    /// account's next PUT of content replaces that empty version, which
    /// then goes to the version trash: Finder and Windows make each file
    /// they copy empty first. Zero keeps every empty version.
    pub placeholder_window: std::time::Duration,
}

impl Config {
    /// Serves `data` without keys and without SQL, in WAL mode, with four
    /// read connections per bucket, with full syncs on macOS, never
    /// writing plain over sealed content, discarding macOS's housekeeping
    /// files, and replacing the empty version of a file a WebDAV PUT made
    /// for 60 seconds.
    pub fn new(data: impl Into<PathBuf>) -> Config {
        Config {
            data: data.into(),
            credentials: None,
            accounts: Vec::new(),
            passwords: std::collections::HashMap::new(),
            sql: false,
            wal: true,
            readers: 4,
            sql_limits: SqlLimits::default(),
            full_sync: cfg!(target_vendor = "apple"),
            allow_plain: false,
            macos_metadata: MacosMetadata::default(),
            placeholder_window: std::time::Duration::from_secs(60),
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
            .allow_plain(config.allow_plain)
            .sql_tasks(config.sql_limits.bucket_tasks)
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
    let locks = locks::Locks::open(&config.data, DAV_PREFIX)?;
    let service = {
        let uploads = Arc::new(multipart::Uploads::new(&config.data, config.passwords.clone())?);
        let mut b = S3ServiceBuilder::new(s3::AmqhoraS3 { store: store.clone(), uploads, locks: locks.clone() });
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
    let sql = config.sql.then(|| sql::SqlService::new(store.clone(), config.sql_limits.clone()));
    let dav = Arc::new(
        dav_server::DavHandler::builder()
            .locksystem(Box::new(locks.clone()))
            .strip_prefix(DAV_PREFIX)
            // dav-server's default of 16 KiB makes many small body frames
            .read_buf_size(256 << 10)
            .build_handler(),
    );
    let (dav_store, dav_accounts) = (store.clone(), accounts.clone());
    let scratch = (!config.macos_metadata.keep).then(|| Arc::new(finder::Scratch::new(config.macos_metadata.clone())));
    let placeholders = Arc::new(placeholders::Placeholders::new(config.placeholder_window));
    let handler = move |req: axum::extract::Request| {
        let (dav, store, accounts, locks) = (dav.clone(), dav_store.clone(), dav_accounts.clone(), locks.clone());
        let (scratch, placeholders) = (scratch.clone(), placeholders.clone());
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
            if dav::copies_the_top(&req, DAV_PREFIX) {
                return dav::status(http::StatusCode::FORBIDDEN);
            }
            let request = Arc::new(dav::request(&req, DAV_PREFIX));
            let fs = dav::AmqhoraFs { store, who, request: request.clone(), scratch, placeholders };
            if fs.moves_a_folder_across().await {
                return dav::status(http::StatusCode::FORBIDDEN);
            }
            for bucket in dav::buckets(&req, DAV_PREFIX) {
                fs.cut_locks(&locks, &bucket).await;
            }
            let mut config = dav_server::DavConfig::new();
            if req.method().as_str() == "LOCK" {
                // read before the wait: the request's body is not Sync
                let path = dav::request_path(&req, DAV_PREFIX);
                let max = match path {
                    Some(path) => fs.lock_max(&path).await.map_err(dav::fs_status),
                    None => Err(http::StatusCode::BAD_REQUEST),
                };
                match max {
                    Ok(max) => config = config.locksystem(Box::new(locks.with_max(max))),
                    Err(code) => return dav::status(code),
                }
            }
            let res = dav.handle_with(config.filesystem(Box::new(fs)), req).await;
            if request.precondition_failed.load(std::sync::atomic::Ordering::Relaxed) {
                return dav::status(http::StatusCode::PRECONDITION_FAILED);
            }
            if request.refused.load(std::sync::atomic::Ordering::Relaxed) {
                return dav::status(http::StatusCode::FORBIDDEN);
            }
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
                // closing connections and rolling back block
                let _ = tokio::task::spawn_blocking(move || sql.sweep()).await;
            }
        });
    }
    let pipeline = {
        let (sql, accounts) = (sql.clone(), accounts.clone());
        move |Path(bucket): Path<String>, req: axum::extract::Request| {
            let (sql, accounts) = (sql.clone(), accounts.clone());
            async move {
                let (who, body) = match sql_request(&accounts, &bucket, req).await {
                    Ok(r) => r,
                    Err(res) => return res,
                };
                let permit = match sql.permit(&bucket).await {
                    Ok(p) => p,
                    Err((status, message)) => return sql_failed(status, message),
                };
                let outcome = tokio::task::spawn_blocking(move || {
                    let _permit = permit;
                    sql.pipeline(&bucket, &body, &who)
                })
                .await;
                match outcome {
                    Ok(sql::Outcome::Ok(v)) => axum::Json(v).into_response(),
                    Ok(sql::Outcome::Failed(status, message)) => sql_failed(status, message),
                    Err(_) => http::StatusCode::INTERNAL_SERVER_ERROR.into_response(),
                }
            }
        }
    };
    let cursor = {
        let (sql, accounts) = (sql.clone(), accounts.clone());
        move |Path(bucket): Path<String>, req: axum::extract::Request| {
            let (sql, accounts) = (sql.clone(), accounts.clone());
            async move {
                let (who, body) = match sql_request(&accounts, &bucket, req).await {
                    Ok(r) => r,
                    Err(res) => return res,
                };
                let Some(ticket) = sql.cursor_ticket(&who) else {
                    let most = sql.limits().account_cursors;
                    return sql_failed(429, format!("this key has {most} open cursors, the most it may have"));
                };
                let permit = match sql.permit(&bucket).await {
                    Ok(p) => p,
                    Err((status, message)) => return sql_failed(status, message),
                };
                // the status is known once the stream is found; the lines
                // follow as the batch runs, a few ahead of the client
                let (started, start) = tokio::sync::oneshot::channel();
                let (tx, rx) = tokio::sync::mpsc::channel::<bytes::Bytes>(64);
                tokio::task::spawn_blocking(move || {
                    let (_permit, _ticket) = (permit, ticket);
                    match sql.cursor(&bucket, &body, &who) {
                        Err(failed) => {
                            let _ = started.send(Err(failed));
                        }
                        Ok(c) => {
                            let out = sql::Outbox::new(tx, line, sql.limits().cursor_wait);
                            let _ = started.send(Ok(out.failed()));
                            c.run(&sql, &out);
                        }
                    }
                });
                match start.await {
                    Ok(Ok(failed)) => {
                        // the lines, then the error that ended the cursor
                        // early, if one did
                        let lines = futures::stream::unfold(Some(rx), move |rx| {
                            let failed = failed.clone();
                            async move {
                                let mut rx = rx?;
                                match rx.recv().await {
                                    Some(b) => Some((Ok::<_, std::convert::Infallible>(b), Some(rx))),
                                    None => {
                                        let e =
                                            failed.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()?;
                                        Some((Ok(line(sql::failed_entry(e))), None))
                                    }
                                }
                            }
                        });
                        axum::response::Response::builder()
                            .header(http::header::CONTENT_TYPE, "text/plain")
                            .body(axum::body::Body::from_stream(lines))
                            .unwrap_or_default()
                    }
                    Ok(Err((status, message))) => sql_failed(status, message),
                    Err(_) => http::StatusCode::INTERNAL_SERVER_ERROR.into_response(),
                }
            }
        }
    };
    let socket = {
        let (sql, accounts) = (sql.clone(), accounts.clone());
        move |Path(bucket): Path<String>, headers: http::HeaderMap, upgrade: axum::extract::ws::WebSocketUpgrade| {
            let (sql, accounts) = (sql.clone(), accounts.clone());
            async move {
                // the token comes in the hello; a key in the upgrade already
                // lets the account's limit refuse the socket here
                let key = headers.get(http::header::AUTHORIZATION).and_then(|v| v.to_str().ok());
                let ticket = match accounts.who(key) {
                    Some(who) => match sql.socket_ticket(&who) {
                        Some(t) => Some(t),
                        None => {
                            let most = sql.limits().account_sockets;
                            let message = format!("this key has {most} WebSockets open, the most it may have");
                            return (http::StatusCode::TOO_MANY_REQUESTS, message).into_response();
                        }
                    },
                    None => None,
                };
                upgrade
                    .protocols(sql::ws::PROTOCOLS)
                    .on_upgrade(move |ws| sql::ws::serve(ws, sql, accounts, bucket, ticket))
                    .into_response()
            }
        }
    };
    let version = || async { http::StatusCode::OK };
    router
        .route(&format!("{SQL_PREFIX}/{{bucket}}"), axum::routing::get(socket))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v2"), axum::routing::get(version))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v3"), axum::routing::get(version))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v2/pipeline"), axum::routing::post(pipeline.clone()))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v3/pipeline"), axum::routing::post(pipeline))
        .route(&format!("{SQL_PREFIX}/{{bucket}}/v3/cursor"), axum::routing::post(cursor))
}

/// A cursor's entry as a line of the body.
fn line(entry: serde_json::Value) -> bytes::Bytes {
    let mut bytes = serde_json::to_vec(&entry).unwrap_or_default();
    bytes.push(b'\n');
    bytes.into()
}

/// The largest body an SQL request over HTTP may have.
const SQL_BODY_LIMIT: usize = 64 << 20;

/// What both SQL routes over HTTP check first: who calls, whether it may use
/// `bucket`, and the request's body. A refusal is the answer to send.
async fn sql_request(
    accounts: &Accounts,
    bucket: &str,
    req: axum::extract::Request,
) -> Result<(access::Who, bytes::Bytes), axum::response::Response> {
    use axum::response::IntoResponse;
    let Some(who) = accounts.who(header(&req)) else {
        return Err((http::StatusCode::UNAUTHORIZED, "the secret key is needed as a bearer token").into_response());
    };
    if !who.may_use(bucket) {
        return Err((http::StatusCode::FORBIDDEN, "this key may not use the bucket").into_response());
    }
    let body = axum::body::to_bytes(req.into_body(), SQL_BODY_LIMIT)
        .await
        .map_err(|_| (http::StatusCode::PAYLOAD_TOO_LARGE, "the request is too large").into_response())?;
    Ok((who, body))
}

/// The answer to an SQL request that failed with `status` and `message`.
fn sql_failed(status: u16, message: String) -> axum::response::Response {
    use axum::response::IntoResponse;
    let status = http::StatusCode::from_u16(status).unwrap_or(http::StatusCode::BAD_REQUEST);
    (status, axum::Json(serde_json::json!({ "message": message }))).into_response()
}

/// The `Authorization` header of a request, if it is text.
fn header(req: &axum::extract::Request) -> Option<&str> {
    req.headers().get(http::header::AUTHORIZATION).and_then(|v| v.to_str().ok())
}
