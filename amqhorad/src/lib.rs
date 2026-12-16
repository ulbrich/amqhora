//! `amqhorad`: serves Amqhora containers over S3, WebDAV and SQL (Hrana
//! over HTTP and WebSocket), one bucket per container file in a data folder.
//! See `amqhorad/README.md`.

mod access;
mod conditions;
pub mod config;
mod dav;
mod listing;
mod locks;
mod multipart;
mod objects;
mod s3;
mod sealed_spool;
mod sql;
mod store;
mod streams;
mod versions;

use std::path::{Path, PathBuf};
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

/// The TLS configuration of a certificate chain and its private key, PEM
/// files both (as a certificate authority such as Let's Encrypt issues
/// them). HTTP/1.1 only: S3 and WebDAV clients speak it, and the server
/// answers nothing over HTTP/2 that HTTP/1.1 would not.
pub fn tls_config(cert: &Path, key: &Path) -> std::io::Result<Arc<rustls::ServerConfig>> {
    use rustls::pki_types::pem::PemObject;
    use rustls::pki_types::{CertificateDer, PrivateKeyDer};
    let named = |file: &Path, what: &str, e: &dyn std::fmt::Display| {
        std::io::Error::new(std::io::ErrorKind::InvalidData, format!("{}: {what}: {e}", file.display()))
    };
    let chain: Vec<CertificateDer<'static>> = CertificateDer::pem_file_iter(cert)
        .map_err(|e| named(cert, "no certificate", &e))?
        .collect::<Result<_, _>>()
        .map_err(|e| named(cert, "no certificate", &e))?;
    if chain.is_empty() {
        return Err(named(cert, "no certificate", &"the file holds none"));
    }
    let key = PrivateKeyDer::from_pem_file(key).map_err(|e| named(key, "no private key", &e))?;
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let mut config = rustls::ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(std::io::Error::other)?
        .with_no_client_auth()
        .with_single_cert(chain, key)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(Arc::new(config))
}

/// Serves `app` over TLS on `listener` until `shutdown` completes. Each
/// handshake runs in a task of its own with a time limit, so that a client
/// that stalls in it keeps no one else waiting.
pub async fn serve_tls(
    listener: tokio::net::TcpListener,
    app: axum::Router,
    tls: Arc<rustls::ServerConfig>,
    shutdown: impl std::future::Future<Output = ()> + Send + 'static,
) -> std::io::Result<()> {
    let listener = TlsListener::new(listener, tls)?;
    axum::serve(listener, app).with_graceful_shutdown(shutdown).await
}

/// TCP connections after their TLS handshake.
struct TlsListener {
    addr: std::net::SocketAddr,
    ready: tokio::sync::mpsc::Receiver<(tokio_rustls::server::TlsStream<tokio::net::TcpStream>, std::net::SocketAddr)>,
    accepting: tokio::task::JoinHandle<()>,
}

/// How long a client has to finish its handshake.
const HANDSHAKE_TIME: Duration = Duration::from_secs(10);

impl TlsListener {
    fn new(listener: tokio::net::TcpListener, tls: Arc<rustls::ServerConfig>) -> std::io::Result<TlsListener> {
        let addr = listener.local_addr()?;
        let (tx, ready) = tokio::sync::mpsc::channel(64);
        let acceptor = tokio_rustls::TlsAcceptor::from(tls);
        let accepting = tokio::spawn(async move {
            loop {
                let (tcp, peer) = match listener.accept().await {
                    Ok(c) => c,
                    Err(e) => {
                        // too many open files and the like: wait, as axum does
                        tracing::warn!(error = %e, "cannot accept a connection");
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        continue;
                    }
                };
                let _ = tcp.set_nodelay(true);
                let (acceptor, tx) = (acceptor.clone(), tx.clone());
                tokio::spawn(async move {
                    match tokio::time::timeout(HANDSHAKE_TIME, acceptor.accept(tcp)).await {
                        Ok(Ok(tls)) => {
                            let _ = tx.send((tls, peer)).await;
                        }
                        Ok(Err(e)) => tracing::debug!(%peer, error = %e, "TLS handshake failed"),
                        Err(_) => tracing::debug!(%peer, "TLS handshake took too long"),
                    }
                });
            }
        });
        Ok(TlsListener { addr, ready, accepting })
    }
}

impl Drop for TlsListener {
    fn drop(&mut self) {
        self.accepting.abort();
    }
}

impl axum::serve::Listener for TlsListener {
    type Io = tokio_rustls::server::TlsStream<tokio::net::TcpStream>;
    type Addr = std::net::SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        match self.ready.recv().await {
            Some(c) => c,
            // the accepting task holds the sender until it is aborted
            None => std::future::pending().await,
        }
    }

    fn local_addr(&self) -> std::io::Result<Self::Addr> {
        Ok(self.addr)
    }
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
    let sql = config.sql.then(|| sql::SqlService::new(store.clone(), config.sql_stream_timeout));
    let dav = Arc::new(
        dav_server::DavHandler::builder()
            .locksystem(Box::new(locks.clone()))
            .strip_prefix(DAV_PREFIX)
            // dav-server's default of 16 KiB makes many small body frames
            .read_buf_size(256 << 10)
            .build_handler(),
    );
    let (dav_store, dav_accounts) = (store.clone(), accounts.clone());
    let handler = move |req: axum::extract::Request| {
        let (dav, store, accounts, locks) = (dav.clone(), dav_store.clone(), dav_accounts.clone(), locks.clone());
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
            // read before the wait: the request's body is not Sync
            let overwrite = dav::overwrite_request(&req, DAV_PREFIX);
            if let Some(o) = overwrite
                && let Some(res) = dav::overwrite(&fs, &locks, o).await
            {
                return res;
            }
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
    let pipeline = {
        let (sql, accounts) = (sql.clone(), accounts.clone());
        move |Path(bucket): Path<String>, req: axum::extract::Request| {
            let (sql, accounts) = (sql.clone(), accounts.clone());
            async move {
                let Some(who) = accounts.who(header(&req)) else {
                    return (http::StatusCode::UNAUTHORIZED, "the secret key is needed as a bearer token")
                        .into_response();
                };
                if !who.may_use(&bucket) {
                    return (http::StatusCode::FORBIDDEN, "this key may not use the bucket").into_response();
                }
                let body = match axum::body::to_bytes(req.into_body(), 64 << 20).await {
                    Ok(b) => b,
                    Err(_) => {
                        return (http::StatusCode::PAYLOAD_TOO_LARGE, "the pipeline is too large").into_response();
                    }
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
        }
    };
    let cursor = {
        let (sql, accounts) = (sql.clone(), accounts.clone());
        move |Path(bucket): Path<String>, req: axum::extract::Request| {
            let (sql, accounts) = (sql.clone(), accounts.clone());
            async move {
                let Some(who) = accounts.who(header(&req)) else {
                    return (http::StatusCode::UNAUTHORIZED, "the secret key is needed as a bearer token")
                        .into_response();
                };
                if !who.may_use(&bucket) {
                    return (http::StatusCode::FORBIDDEN, "this key may not use the bucket").into_response();
                }
                let body = match axum::body::to_bytes(req.into_body(), 64 << 20).await {
                    Ok(b) => b,
                    Err(_) => return (http::StatusCode::PAYLOAD_TOO_LARGE, "the batch is too large").into_response(),
                };
                // the status is known once the stream is found; the lines
                // follow as the batch runs, a few ahead of the client
                let (started, start) = tokio::sync::oneshot::channel();
                let (tx, rx) = tokio::sync::mpsc::channel::<bytes::Bytes>(64);
                tokio::task::spawn_blocking(move || match sql.cursor(&bucket, &body, &who) {
                    Err(failed) => {
                        let _ = started.send(Err(failed));
                    }
                    Ok(c) => {
                        let _ = started.send(Ok(()));
                        c.run(&sql, &mut |line| {
                            let mut bytes = serde_json::to_vec(&line).unwrap_or_default();
                            bytes.push(b'\n');
                            tx.blocking_send(bytes.into()).is_ok()
                        });
                    }
                });
                match start.await {
                    Ok(Ok(())) => {
                        let lines = futures::stream::unfold(rx, |mut rx| async move {
                            rx.recv().await.map(|b| (Ok::<_, std::convert::Infallible>(b), rx))
                        });
                        axum::response::Response::builder()
                            .header(http::header::CONTENT_TYPE, "text/plain")
                            .body(axum::body::Body::from_stream(lines))
                            .unwrap_or_default()
                    }
                    Ok(Err((status, message))) => {
                        let status = http::StatusCode::from_u16(status).unwrap_or(http::StatusCode::BAD_REQUEST);
                        (status, axum::Json(serde_json::json!({ "message": message }))).into_response()
                    }
                    Err(_) => http::StatusCode::INTERNAL_SERVER_ERROR.into_response(),
                }
            }
        }
    };
    let socket = {
        let (sql, accounts) = (sql.clone(), accounts.clone());
        move |Path(bucket): Path<String>, upgrade: axum::extract::ws::WebSocketUpgrade| {
            let (sql, accounts) = (sql.clone(), accounts.clone());
            async move {
                // the token comes in the hello, not in the upgrade
                upgrade.protocols(sql::ws::PROTOCOLS).on_upgrade(move |ws| sql::ws::serve(ws, sql, accounts, bucket))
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

/// The `Authorization` header of a request, if it is text.
fn header(req: &axum::extract::Request) -> Option<&str> {
    req.headers().get(http::header::AUTHORIZATION).and_then(|v| v.to_str().ok())
}
