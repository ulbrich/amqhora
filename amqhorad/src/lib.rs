//! `amqhorad`: serves Amqhora containers over S3, WebDAV and SQL (Hrana
//! over HTTP and WebSocket), one bucket per container file in a data folder,
//! copies of them on other computers (`/sync/`), and the buckets listed for
//! it as static pages without keys (`/artefacts/`).
//! See `amqhorad/README.md`.

mod access;
mod artefacts;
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
pub mod sync;
mod versions;

use std::path::PathBuf;
use std::sync::Arc;

use axum::error_handling::HandleError;
use s3s::service::S3ServiceBuilder;

pub use access::Account;
pub use finder::MacosMetadata;
pub use sql::SqlLimits;
pub use store::valid_bucket_name;
pub use sync::SyncLimits;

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
    /// Whether to serve S3 at every path the other endpoints leave.
    pub s3: bool,
    /// Whether to serve WebDAV at `/dav/`.
    pub dav: bool,
    /// Whether to serve SQL (Hrana) at `/sql/<bucket>`.
    pub sql: bool,
    /// Whether to serve `/sync/<bucket>`, for copies of the containers on
    /// other computers.
    pub sync: bool,
    /// The limits of `/sync`.
    pub sync_limits: SyncLimits,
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
    /// The buckets the artefacts endpoint serves at `/artefacts/<bucket>/`,
    /// read-only and without keys: names, `prefix*` patterns, or `*` for
    /// all. Empty, it serves nothing.
    pub artefacts: Vec<String>,
}

impl Config {
    /// Serves `data` over S3 and WebDAV, without keys and without SQL,
    /// sync or artefacts, in WAL mode, with four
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
            s3: true,
            dav: true,
            sql: false,
            sync: false,
            sync_limits: SyncLimits::default(),
            wal: true,
            readers: 4,
            sql_limits: SqlLimits::default(),
            full_sync: cfg!(target_vendor = "apple"),
            allow_plain: false,
            macos_metadata: MacosMetadata::default(),
            placeholder_window: std::time::Duration::from_secs(60),
            artefacts: Vec::new(),
        }
    }

    /// Whether it serves anything: S3, WebDAV, SQL, sync, or at least one
    /// bucket as artefacts. [`app`] refuses a configuration that does not.
    pub fn serves_something(&self) -> bool {
        self.s3 || self.dav || self.sql || self.sync || !self.artefacts.is_empty()
    }

    /// Whether it serves anything that needs keys: S3, WebDAV, SQL or sync. The
    /// artefacts endpoint never does.
    pub fn needs_keys(&self) -> bool {
        self.s3 || self.dav || self.sql || self.sync
    }

    /// The access key of an account that shares its access key or its secret
    /// key with an earlier one (the keys in `credentials` first, then
    /// `accounts`), if any. [`app`] refuses such a configuration: a request
    /// signed with a shared key could not tell the accounts apart.
    pub fn shared_key(&self) -> Option<&str> {
        let accounts: Vec<(&str, &str)> = (self.credentials.iter().map(|(a, s)| (a.as_str(), s.as_str())))
            .chain(self.accounts.iter().map(|a| (a.access_key.as_str(), a.secret_key.as_str())))
            .collect();
        accounts
            .iter()
            .enumerate()
            .find(|(i, (a, s))| accounts[..*i].iter().any(|(b, t)| b == a || t == s))
            .map(|(_, (a, _))| *a)
    }
}

/// Why [`app`] refuses a configuration in which two accounts share a key
/// ([`Config::shared_key`]).
pub fn shared_key_message(access_key: &str) -> String {
    format!("two accounts share the access key or the secret key of {access_key}")
}

/// Why [`app`] refuses a configuration that serves nothing.
pub const NOTHING_TO_SERVE: &str = "nothing to serve: S3 and WebDAV are off (--s3 false, --dav false), SQL and sync are \
     off (--sql, --sync), and no bucket is served as artefacts ([artefacts] buckets)";

/// The prefix of the SQL personality; no bucket may have its name.
pub const SQL_PREFIX: &str = "/sql";

/// The prefix of the sync endpoint; no bucket may have its name.
pub const SYNC_PREFIX: &str = "/sync";

/// The prefix of the WebDAV personality; no bucket may have its name.
pub const DAV_PREFIX: &str = "/dav";

/// The prefix of the artefacts endpoint; no bucket may have its name.
pub const ARTEFACTS_PREFIX: &str = "/artefacts";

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
    let (stop, stopping) = tokio::sync::watch::channel(false);
    let app = app.layer(axum::Extension(sync::Stopping(stopping)));
    let shutdown = async move {
        shutdown.await;
        let _ = stop.send(true);
    };
    axum::serve(listener, app).with_graceful_shutdown(shutdown).await
}

/// The HTTP application: WebDAV under `/dav`, SQL under `/sql`,
/// copies of containers under `/sync`, the artefacts endpoint under `/artefacts`, S3 everywhere else; each of them
/// only if `config` turns it on, and 404 where it is off.
pub fn app(config: Config) -> std::io::Result<axum::Router> {
    app_with_closer(config).map(|(router, _)| router)
}

/// Closes the buckets of an [`app`] once the server has stopped
/// ([`app_with_closer`]).
pub struct Closer(Arc<store::Store>);

impl Closer {
    /// Closes every open bucket, waiting up to `wait` for each one's
    /// requests to end, so that each container goes back to the rollback
    /// journal (R6) and leaves no `-wal` or `-shm` file. Blocks: call it
    /// after [`serve`] has returned, outside the runtime's threads.
    pub fn close(self, wait: std::time::Duration) {
        self.0.close_all(wait);
    }
}

/// [`app`], and what closes its buckets when the server stops.
pub fn app_with_closer(config: Config) -> std::io::Result<(axum::Router, Closer)> {
    if !config.serves_something() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, NOTHING_TO_SERVE));
    }
    let store = Arc::new(
        store::Store::new(&config.data, config.wal)?
            .readers(config.readers)
            .full_sync(config.full_sync)
            .allow_plain(config.allow_plain)
            .sql_tasks(config.sql_limits.bucket_tasks)
            .passwords(config.passwords.clone()),
    );
    if let Some(a) = config.shared_key() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, shared_key_message(a)));
    }
    let mut accounts: Vec<Account> = config.credentials.iter().map(|(a, s)| Account::full(a, s)).collect();
    accounts.extend(config.accounts.iter().cloned());
    let accounts = Accounts::new(accounts);
    let locks = locks::Locks::open(&config.data, DAV_PREFIX)?;
    let service = if !config.s3 {
        None
    } else {
        let uploads = Arc::new(multipart::Uploads::new(&config.data, config.passwords.clone())?);
        let mut b = S3ServiceBuilder::new(s3::AmqhoraS3 { store: store.clone(), uploads, locks: locks.clone() });
        if !accounts.anonymous() {
            b.set_auth(accounts.clone());
            b.set_access(accounts.clone());
        }
        Some(HandleError::new(b.build(), |e: s3s::HttpError| async move {
            tracing::error!(?e, "S3 service error");
            (http::StatusCode::INTERNAL_SERVER_ERROR, "internal error")
        }))
    };
    let sql = config.sql.then(|| sql::SqlService::new(store.clone(), config.sql_limits.clone()));
    let dav = Arc::new(
        dav_server::DavHandler::builder()
            .locksystem(Box::new(locks.clone()))
            .strip_prefix(DAV_PREFIX)
            // dav-server's default of 16 KiB makes many small body frames
            .read_buf_size(256 << 10)
            .build_handler(),
    );
    let sync = if config.sync {
        let (passwords, limits) = (config.passwords.clone(), config.sync_limits.clone());
        let (store, accounts) = (store.clone(), accounts.clone());
        Some(Arc::new(sync::Sync::new(&config.data, store, accounts, locks.clone(), passwords, limits)?))
    } else {
        None
    };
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
                // the timeout as asked: dav-server cuts an exclusive lock's
                // to 600 seconds, below the maximum every lock follows
                let asked = req.headers().get("timeout").and_then(|v| v.to_str().ok());
                match max {
                    Ok(max) => config = config.locksystem(Box::new(locks.with_max(max).asking(asked))),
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
    // always routed, so that the prefix never reaches S3; with no buckets
    // listed every path is a 404
    let artefacts = {
        let encrypted = config.passwords.keys().cloned().collect();
        let endpoint = Arc::new(artefacts::Artefacts::new(store.clone(), config.artefacts.clone(), encrypted));
        move |req: axum::extract::Request| endpoint.clone().handle(req, ARTEFACTS_PREFIX)
    };
    let router = router
        .route(ARTEFACTS_PREFIX, axum::routing::any(artefacts.clone()))
        .route(&format!("{ARTEFACTS_PREFIX}/"), axum::routing::any(artefacts.clone()))
        .route(&format!("{ARTEFACTS_PREFIX}/{{*path}}"), axum::routing::any(artefacts));
    // routed when off too, so that the prefix never reaches S3
    let guard = axum::middleware::from_fn(refuse_cross_site_writes);
    let router = if config.dav {
        let dav = axum::routing::any(handler).layer(guard.clone());
        router
            .route(DAV_PREFIX, dav.clone())
            .route(&format!("{DAV_PREFIX}/"), dav.clone())
            .route(&format!("{DAV_PREFIX}/{{*path}}"), dav)
    } else {
        router
            .route(DAV_PREFIX, axum::routing::any(not_found))
            .route(&format!("{DAV_PREFIX}/"), axum::routing::any(not_found))
            .route(&format!("{DAV_PREFIX}/{{*path}}"), axum::routing::any(not_found))
    };
    let sync = match sync {
        Some(sync) => axum::routing::any(move |req: axum::extract::Request| sync.clone().handle(req, SYNC_PREFIX))
            .layer(guard.clone()),
        None => axum::routing::any(not_found),
    };
    let router = router
        .route(SYNC_PREFIX, sync.clone())
        .route(&format!("{SYNC_PREFIX}/"), sync.clone())
        .route(&format!("{SYNC_PREFIX}/{{*path}}"), sync);
    let closer = Closer(store);
    Ok((
        match service {
            Some(service) => router.fallback_service(axum::Router::new().fallback_service(service).layer(guard)),
            None => router.fallback(not_found),
        },
        closer,
    ))
}

/// The answer of an endpoint that is off.
async fn not_found() -> http::StatusCode {
    http::StatusCode::NOT_FOUND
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
                // a page of another website would send the saved login with
                // the upgrade, which takes a place among the account's
                // sockets, and on a server without accounts the socket is
                // open to anyone
                if !same_origin(&headers) {
                    return (http::StatusCode::FORBIDDEN, "WebSockets from another origin are refused").into_response();
                }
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

/// What both SQL routes over HTTP check first: that another website cannot
/// have sent the request ([`json_or_bearer`]), who calls, whether it may use
/// `bucket`, and the request's body. A refusal is the answer to send.
async fn sql_request(
    accounts: &Accounts,
    bucket: &str,
    req: axum::extract::Request,
) -> Result<(access::Who, bytes::Bytes), axum::response::Response> {
    use axum::response::IntoResponse;
    if !json_or_bearer(&req) {
        let message = "the body must be application/json, or the key a bearer token";
        return Err((http::StatusCode::UNSUPPORTED_MEDIA_TYPE, message).into_response());
    }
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

/// Whether an SQL request over HTTP is JSON or carries a bearer token, either
/// of which a page of another website can send only after a CORS preflight,
/// which the server never grants. A browser sends the Basic login it saved
/// for the server with every request, a form's POST included, so without
/// this any website could run SQL as its visitor. Forms send `text/plain`,
/// `application/x-www-form-urlencoded` or `multipart/form-data`, and a
/// `fetch` of bytes none. libSQL clients send a bearer token, some (the Rust
/// crate) without a content type.
fn json_or_bearer(req: &axum::extract::Request) -> bool {
    let json = req.headers().get(http::header::CONTENT_TYPE).and_then(|v| v.to_str().ok()).is_some_and(|v| {
        let media = v.split(';').next().unwrap_or("");
        media.trim().eq_ignore_ascii_case("application/json")
    });
    json || header(req).is_some_and(|h| h.starts_with("Bearer "))
}

/// Refuses (403) a request to S3 or WebDAV that may change something (any
/// method but GET, HEAD and OPTIONS) when a page of another website may have
/// made the visitor's browser send it ([`cross_site`]). A form's POST and a
/// `fetch` of a simple request reach the server without a CORS preflight,
/// and the browser adds the Basic login it saved for the server; on a server
/// without keys they need no login at all. S3 takes a form's upload (POST
/// Object) and XML in a `text/plain` POST (DeleteObjects), so either would
/// write. Other methods need a preflight, which neither S3 nor WebDAV
/// grants; they are refused all the same. S3 and WebDAV clients send neither
/// `Origin` nor `Sec-Fetch-Site`, so they are not affected.
async fn refuse_cross_site_writes(
    req: axum::extract::Request,
    next: axum::middleware::Next,
) -> axum::response::Response {
    use axum::response::IntoResponse;
    let reads = matches!(*req.method(), http::Method::GET | http::Method::HEAD | http::Method::OPTIONS);
    if !reads && cross_site(req.headers()) {
        let message = "changes from a page of another website are refused";
        return (http::StatusCode::FORBIDDEN, message).into_response();
    }
    next.run(req).await
}

/// Whether a browser sent the request for a page of another website: its
/// `Sec-Fetch-Site` says `cross-site` or `same-site`, or its `Origin` is not
/// the server's own ([`same_origin`]). A page cannot set or change either
/// header.
fn cross_site(headers: &http::HeaderMap) -> bool {
    let site = headers.get("sec-fetch-site").and_then(|v| v.to_str().ok()).unwrap_or("");
    site.eq_ignore_ascii_case("cross-site") || site.eq_ignore_ascii_case("same-site") || !same_origin(headers)
}

/// Whether a request's `Origin`, if it has one, is the server's own: one of
/// the addresses of [`hosts`], over HTTP or HTTPS (the server may sit behind
/// a proxy that adds TLS, so the scheme is not compared, and neither is the
/// proxy's `X-Forwarded-Proto` or `proto=`). Browsers send an `Origin` with
/// every WebSocket upgrade and every request other than GET and HEAD, and
/// the Basic login they saved for the server with it; programs send none.
fn same_origin(headers: &http::HeaderMap) -> bool {
    let Some(origin) = headers.get(http::header::ORIGIN) else { return true };
    let Ok(origin) = origin.to_str() else { return false };
    let Some((scheme, address)) = origin.split_once("://") else { return false };
    let default = match scheme.to_ascii_lowercase().as_str() {
        "http" => ":80",
        "https" => ":443",
        _ => return false,
    };
    let bare = |a: &str| a.strip_suffix(default).unwrap_or(a).to_ascii_lowercase();
    !address.is_empty() && !address.contains('/') && hosts(headers).iter().any(|h| bare(h) == bare(address))
}

/// The addresses a request was sent to: its `Host`, and the host a reverse
/// proxy in front of the server passes on when it puts another one in
/// `Host` (`127.0.0.1:9000`, say): the first value of `X-Forwarded-Host`,
/// and the `host=` of the first element of `Forwarded` (RFC 7239).
/// Trusting them opens nothing to other websites: a page in a browser
/// cannot put either header on a WebSocket upgrade, a form or a simple
/// `fetch`, and a `fetch` that sets them needs a CORS preflight, which
/// neither S3, WebDAV nor SQL grants. Programs can send any header, but they can send any
/// `Origin` too, or none.
fn hosts(headers: &http::HeaderMap) -> Vec<&str> {
    let text = |name| headers.get(name).and_then(|v: &http::HeaderValue| v.to_str().ok());
    let forwarded_host = text("x-forwarded-host").and_then(|v| v.split(',').next()).map(str::trim);
    let forwarded = text("forwarded").and_then(|v| forwarded_param(v, "host"));
    [text("host"), forwarded_host, forwarded].into_iter().flatten().filter(|h| !h.is_empty()).collect()
}

/// The value of the parameter `name` in the first element of a `Forwarded`
/// header (RFC 7239: elements separated by commas, pairs by semicolons,
/// values tokens or quoted strings), without its quotes.
fn forwarded_param<'a>(value: &'a str, name: &str) -> Option<&'a str> {
    let first = unquoted_split(value, ',').next()?;
    unquoted_split(first, ';').find_map(|pair| {
        let (key, value) = pair.split_once('=')?;
        key.trim().eq_ignore_ascii_case(name).then(|| value.trim().trim_matches('"'))
    })
}

/// The parts of `value` between the `separator`s outside quoted strings.
fn unquoted_split(value: &str, separator: char) -> impl Iterator<Item = &str> {
    let mut quoted = false;
    value.split(move |c| {
        quoted ^= c == '"';
        c == separator && !quoted
    })
}

/// The `Authorization` header of a request, if it is text.
fn header(req: &axum::extract::Request) -> Option<&str> {
    req.headers().get(http::header::AUTHORIZATION).and_then(|v| v.to_str().ok())
}
