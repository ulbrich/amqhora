//! `/sync`: keeps copies of a container on several computers in step with
//! the bucket. Each side says what it has (`state.rs`), sends what the other
//! lacks as a pack (`pack.rs`), and the library's `merge` joins them. See
//! `amqhorad/README.md`, "Sync". A client in Rust uses [`Prints`] and
//! [`build`] for its side.

mod pack;
mod state;

use std::collections::{BTreeSet, HashMap};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use amqhora::Id;
use axum::body::Body;
use axum::extract::Request;
use axum::response::{IntoResponse, Response};
use flate2::Compression;
use flate2::read::MultiGzDecoder;
use flate2::write::GzEncoder;
use futures::StreamExt;
use http::{HeaderMap, Method, StatusCode, header};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;

use crate::access::{Accounts, Who};
use crate::locks::Locks;
use crate::store::{Bucket, Store, StoreError};
use pack::Rights;
pub use pack::{Want, build};
pub use state::Prints;
pub(crate) use state::Watch;

/// The version of the protocol.
const PROTOCOL: u32 = 1;

/// The largest body of a request for a pack: IDs and hashes.
const FETCH_LIMIT: usize = 64 << 20;

/// How often a waiting request looks whether the state changed.
const LOOK_EVERY: Duration = Duration::from_millis(250);

/// The limits of `/sync`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SyncLimits {
    /// The longest a request for the state may wait for a change.
    pub wait: Duration,
    /// The largest pack or container a client may send, in bytes, before
    /// and after decompression.
    pub max_pack: u64,
}

impl Default for SyncLimits {
    fn default() -> Self {
        SyncLimits { wait: Duration::from_secs(50), max_pack: 1024 << 20 }
    }
}

/// Tells the requests that wait for a change that the server stops; without
/// it a shutdown would wait for them.
#[derive(Clone)]
pub(crate) struct Stopping(pub tokio::sync::watch::Receiver<bool>);

/// Why a request was refused: a status, a code for programs, and the nodes,
/// versions or contents it is about.
#[derive(Debug)]
pub(crate) struct Refusal {
    status: StatusCode,
    code: String,
    message: String,
    ids: Vec<String>,
}

impl Refusal {
    fn new(status: StatusCode, code: &str, message: &str) -> Refusal {
        Refusal { status, code: code.into(), message: message.into(), ids: Vec::new() }
    }

    fn about(mut self, ids: impl IntoIterator<Item = String>) -> Refusal {
        self.ids = ids.into_iter().collect();
        self
    }

    fn internal(what: impl std::fmt::Display) -> Refusal {
        tracing::error!(error = %what, "a sync request failed");
        Refusal::new(StatusCode::INTERNAL_SERVER_ERROR, "INTERNAL", "the server failed; its log says why")
    }

    fn bad(message: &str) -> Refusal {
        Refusal::new(StatusCode::BAD_REQUEST, "BAD_REQUEST", message)
    }

    fn no_bucket() -> Refusal {
        Refusal::new(StatusCode::NOT_FOUND, "NO_SUCH_BUCKET", "there is no such bucket for this account")
    }

    fn too_large() -> Refusal {
        Refusal::new(StatusCode::PAYLOAD_TOO_LARGE, "TOO_LARGE", "the body is larger than the server takes")
    }
}

/// Whether SQLite gave up waiting for another writer.
fn busy(e: &amqhora::Error) -> bool {
    use amqhora::rusqlite::{Error as Sql, ErrorCode};
    match e {
        amqhora::Error::Sqlite(e) => e.code() == Some(5),
        amqhora::Error::Io(e) => matches!(
            e.get_ref().and_then(|e| e.downcast_ref::<Sql>()).and_then(Sql::sqlite_error_code),
            Some(ErrorCode::DatabaseBusy)
        ),
        _ => false,
    }
}

impl From<amqhora::Error> for Refusal {
    fn from(e: amqhora::Error) -> Refusal {
        match &e {
            _ if busy(&e) => Refusal::new(StatusCode::SERVICE_UNAVAILABLE, "BUSY", "the bucket is busy: try again"),
            amqhora::Error::Format { code, message, subject, .. } => {
                Refusal::new(StatusCode::UNPROCESSABLE_ENTITY, code.as_str(), message)
                    .about(subject.iter().map(std::string::ToString::to_string))
            }
            _ => Refusal::internal(e),
        }
    }
}

impl From<std::io::Error> for Refusal {
    fn from(e: std::io::Error) -> Refusal {
        Refusal::internal(e)
    }
}

impl From<StoreError> for Refusal {
    fn from(e: StoreError) -> Refusal {
        match e {
            StoreError::NoSuchBucket => Refusal::no_bucket(),
            StoreError::InvalidName => Refusal::new(StatusCode::BAD_REQUEST, "INVALID_NAME", "not a bucket name"),
            StoreError::Exists => Refusal::new(StatusCode::CONFLICT, "EXISTS", "there is a bucket of that name"),
            StoreError::NotEmpty => Refusal::internal("a bucket that is not empty"),
            StoreError::Library(e) => e.into(),
            StoreError::Io(e) => e.into(),
        }
    }
}

impl IntoResponse for Refusal {
    fn into_response(self) -> Response {
        let body = json!({ "code": self.code, "message": self.message, "ids": self.ids });
        let mut res = (self.status, axum::Json(body)).into_response();
        if self.status == StatusCode::UNAUTHORIZED {
            let basic = http::HeaderValue::from_static("Basic realm=\"amqhorad\", charset=\"UTF-8\"");
            res.headers_mut().insert(header::WWW_AUTHENTICATE, basic);
        }
        res
    }
}

/// The endpoint.
pub(crate) struct Sync {
    store: Arc<Store>,
    accounts: Accounts,
    locks: Locks,
    /// The passwords of encrypted buckets, by name.
    passwords: HashMap<String, String>,
    limits: SyncLimits,
    /// Where packs are made and received: in the data folder, so that a new
    /// bucket's file only needs a new name.
    spool: PathBuf,
}

impl Sync {
    /// The endpoint for the buckets of `data`. It removes what an earlier
    /// run left behind when it was killed; files of the last day may belong
    /// to another server that still runs.
    pub fn new(
        data: &Path,
        store: Arc<Store>,
        accounts: Accounts,
        locks: Locks,
        passwords: HashMap<String, String>,
        limits: SyncLimits,
    ) -> std::io::Result<Sync> {
        let spool = data.join(".amqhorad").join("sync");
        std::fs::create_dir_all(&spool)?;
        for entry in std::fs::read_dir(&spool)?.filter_map(Result::ok) {
            let age = entry.metadata().and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok());
            if age.is_some_and(|a| a > Duration::from_secs(24 * 3600)) {
                let _ = std::fs::remove_dir_all(entry.path());
            }
        }
        Ok(Sync { store, accounts, locks, passwords, limits, spool })
    }

    pub async fn handle(self: Arc<Self>, req: Request, prefix: &str) -> Response {
        match self.answer(req, prefix).await {
            Ok(res) => res,
            Err(refusal) => refusal.into_response(),
        }
    }

    async fn answer(self: Arc<Self>, req: Request, prefix: &str) -> Result<Response, Refusal> {
        let key = req.headers().get(header::AUTHORIZATION).and_then(|v| v.to_str().ok());
        let Some(who) = self.accounts.who(key) else {
            return Err(Refusal::new(StatusCode::UNAUTHORIZED, "UNAUTHORIZED", "the account's keys are needed"));
        };
        let path = req.uri().path().strip_prefix(prefix).unwrap_or("").trim_start_matches('/').to_string();
        let (bucket, rest) = path.split_once('/').unwrap_or((&path, ""));
        if bucket.is_empty() {
            return match *req.method() {
                Method::GET => self.list(who, req.headers()).await,
                _ => Err(wrong_method()),
            };
        }
        if !who.may_use(bucket) {
            return Err(Refusal::no_bucket());
        }
        let writes = !matches!((req.method(), rest), (&Method::GET, _) | (&Method::POST, "fetch"));
        if writes && !who.may_write(bucket) {
            return Err(Refusal::new(StatusCode::FORBIDDEN, "READ_ONLY", "this account may only read"));
        }
        let bucket = bucket.to_string();
        match (req.method().clone(), rest) {
            (Method::GET, "") => self.whole(bucket, req.headers()).await,
            (Method::PUT, "") => self.create(bucket, who, req).await,
            (Method::POST, "") => self.push(bucket, who, req).await,
            (Method::GET, "state") => self.state(bucket, req).await,
            (Method::POST, "fetch") => self.fetch(bucket, req).await,
            (_, "" | "state" | "fetch") => Err(wrong_method()),
            _ => Err(Refusal::new(StatusCode::NOT_FOUND, "NOT_FOUND", "no such endpoint")),
        }
    }

    /// `GET /sync/`.
    async fn list(self: Arc<Self>, who: Who, headers: &HeaderMap) -> Result<Response, Refusal> {
        let gzip = accepts_gzip(headers);
        let body = blocking(move || {
            let mut buckets = Vec::new();
            for b in self.store.list().iter().filter(|b| who.may_use(&b.name)) {
                buckets.push(json!({
                    "name": b.name,
                    "container_id": b.container.info().container_id.to_string(),
                    "write": who.may_write(&b.name),
                    "purge": who.may_write(&b.name) && who.may_purge(),
                    "encrypted": !b.container.encryption().keys()?.is_empty(),
                }));
            }
            let time = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0);
            Ok(json!({ "protocol": PROTOCOL, "time": time, "author": who.author(), "buckets": buckets }))
        })
        .await?;
        json_answer(&body, None, gzip)
    }

    /// `GET /sync/BUCKET`.
    async fn whole(self: Arc<Self>, bucket: String, headers: &HeaderMap) -> Result<Response, Refusal> {
        self.send_pack(bucket, Want::All, accepts_gzip(headers)).await
    }

    /// `POST /sync/BUCKET/fetch`.
    async fn fetch(self: Arc<Self>, bucket: String, req: Request) -> Result<Response, Refusal> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Asked {
            #[serde(default)]
            nodes: Vec<String>,
            #[serde(default)]
            deleted: Vec<String>,
            #[serde(default)]
            contents: Vec<String>,
        }
        let gzip = accepts_gzip(req.headers());
        let packed = is_gzip(req.headers())?;
        let body = axum::body::to_bytes(req.into_body(), FETCH_LIMIT).await.map_err(|_| Refusal::too_large())?;
        let want = blocking(move || {
            let mut json = Vec::new();
            if packed {
                let mut limited = MultiGzDecoder::new(&body[..]).take(FETCH_LIMIT as u64 + 1);
                limited.read_to_end(&mut json).map_err(|_| Refusal::bad("the body is not gzip"))?;
                if json.len() > FETCH_LIMIT {
                    return Err(Refusal::too_large());
                }
            } else {
                json = body.into();
            }
            let asked: Asked = serde_json::from_slice(&json).map_err(|e| Refusal::bad(&e.to_string()))?;
            let ids = |list: Vec<String>| -> Result<BTreeSet<Id>, Refusal> {
                list.iter().map(|s| Id::parse(s).map_err(|e| Refusal::bad(&e.to_string()))).collect()
            };
            let hash = |s: &String| -> Result<[u8; 32], Refusal> {
                let mut h = [0; 32];
                hex::decode_to_slice(s, &mut h).map_err(|_| Refusal::bad("contents holds what is no hash"))?;
                Ok(h)
            };
            Ok(Want::Some {
                nodes: ids(asked.nodes)?,
                deleted: ids(asked.deleted)?,
                contents: asked.contents.iter().map(hash).collect::<Result<_, _>>()?,
            })
        })
        .await?;
        self.send_pack(bucket, want, gzip).await
    }

    /// Makes a pack and sends it, compressed if `gzip`.
    async fn send_pack(self: Arc<Self>, bucket: String, want: Want, gzip: bool) -> Result<Response, Refusal> {
        let (dir, path, etag) = blocking(move || {
            let b = self.store.get(&bucket)?;
            let dir = self.temporary()?;
            let mut path = dir.path().join("pack");
            let etag = pack::build(&b.path, &path, &want)?;
            if gzip {
                let to = dir.path().join("pack.gz");
                let mut out = GzEncoder::new(std::fs::File::create(&to)?, Compression::fast());
                std::io::copy(&mut std::fs::File::open(&path)?, &mut out)?;
                out.finish()?;
                std::fs::remove_file(&path)?;
                path = to;
            }
            Ok((dir, path, etag))
        })
        .await?;
        let file = tokio::fs::File::open(&path).await?;
        let length = file.metadata().await?.len();
        // the folder goes once the last byte is sent, or the client is gone
        let stream = tokio_util::io::ReaderStream::with_capacity(file, 256 << 10).map(move |part| {
            let _until_sent = &dir;
            part
        });
        let mut res = Response::builder()
            .header(header::CONTENT_TYPE, "application/vnd.sqlite3")
            .header(header::CONTENT_LENGTH, length)
            .header(header::VARY, "Accept-Encoding");
        if gzip {
            res = res.header(header::CONTENT_ENCODING, "gzip");
        }
        if let Some(etag) = etag {
            res = res.header(header::ETAG, etag);
        }
        res.body(Body::from_stream(stream)).map_err(Refusal::internal)
    }

    /// `GET /sync/BUCKET/state`.
    async fn state(self: Arc<Self>, bucket: String, req: Request) -> Result<Response, Refusal> {
        #[derive(Deserialize)]
        struct Query {
            since: Option<String>,
            wait: Option<u64>,
        }
        let axum::extract::Query(query) = axum::extract::Query::<Query>::try_from_uri(req.uri())
            .map_err(|_| Refusal::bad("wait is a number of seconds, since an ETag"))?;
        let since = query.since.map(|s| if s.starts_with('"') { s } else { format!("\"{s}\"") });
        let known: Vec<String> = req
            .headers()
            .get_all(header::IF_NONE_MATCH)
            .iter()
            .filter_map(|v| v.to_str().ok())
            .flat_map(|v| v.split(','))
            // a proxy that compresses may have made the tag a weak one
            .map(|v| v.trim().trim_start_matches("W/").to_string())
            .collect();
        let known = Arc::new(known);
        let gzip = accepts_gzip(req.headers());
        let mut stopping = req.extensions().get::<Stopping>().cloned();
        let until = tokio::time::Instant::now() + Duration::from_secs(query.wait.unwrap_or(0)).min(self.limits.wait);
        loop {
            let (this, name, since, known) = (self.clone(), bucket.clone(), since.clone(), known.clone());
            let seen = blocking(move || {
                // got anew each time, so that a waiting request never keeps a
                // deleted bucket open
                let b = this.store.get(&name)?;
                Ok(b.sync.look(&b.container, since.as_deref(), |etag| known.iter().any(|k| k == etag))?)
            })
            .await?;
            if let Some(state) = seen.state {
                return json_answer(&state, Some(&seen.etag), gzip);
            }
            // where reading the state is expensive, it is read less often
            let next = tokio::time::Instant::now() + LOOK_EVERY.max(seen.cost * 10);
            let stopped = async {
                match &mut stopping {
                    // an error means that the server is gone
                    Some(s) => drop(s.0.wait_for(|stop| *stop).await),
                    None => std::future::pending().await,
                }
            };
            let over = tokio::select! {
                () = tokio::time::sleep_until(next.min(until)) => next >= until,
                () = stopped => true,
            };
            if over {
                let res = Response::builder().status(StatusCode::NOT_MODIFIED).header(header::ETAG, seen.etag);
                return res.body(Body::empty()).map_err(Refusal::internal);
            }
        }
    }

    /// `POST /sync/BUCKET`.
    async fn push(self: Arc<Self>, bucket: String, who: Who, req: Request) -> Result<Response, Refusal> {
        let this = self.clone();
        let name = bucket.clone();
        // before the body, which may be large
        blocking(move || Ok(this.store.get(&name).map(drop)?)).await?;
        let (dir, path) = self.receive(req).await?;
        let body = blocking(move || {
            let b = self.store.get(&bucket)?;
            let password = self.passwords.get(&bucket).map(String::as_str);
            let conflicts = pack::merge(&b, &path, &rights(&who), password, &self.locks)?;
            drop(dir);
            let seen = b.sync.look(&b.container, None, |_| true)?;
            let conflicts: Vec<Value> =
                conflicts.iter().map(|c| json!({ "kind": c.kind.as_str(), "id": c.id.to_string() })).collect();
            Ok(json!({ "state": seen.etag, "conflicts": conflicts }))
        })
        .await?;
        json_answer(&body, None, false)
    }

    /// `PUT /sync/BUCKET`.
    async fn create(self: Arc<Self>, bucket: String, who: Who, req: Request) -> Result<Response, Refusal> {
        if !crate::valid_bucket_name(&bucket) {
            return Err(StoreError::InvalidName.into());
        }
        let (this, name) = (self.clone(), bucket.clone());
        blocking(move || match this.store.get(&name) {
            Err(StoreError::NoSuchBucket) => Ok(()),
            _ => Err(StoreError::Exists.into()),
        })
        .await?;
        let (dir, path) = self.receive(req).await?;
        let etag = blocking(move || {
            let password = self.passwords.get(&bucket).map(String::as_str);
            let id = pack::check_whole(&path, &rights(&who), password)?;
            // written anew, without the app's tables, as `GET` gives it
            let clean = dir.path().join("clean");
            pack::build(&path, &clean, &Want::All)?;
            let b: Arc<Bucket> = self.store.adopt(&bucket, &clean, id)?;
            Ok(b.sync.look(&b.container, None, |_| true)?.etag)
        })
        .await?;
        let res = Response::builder().status(StatusCode::CREATED).header(header::ETAG, etag);
        res.body(Body::empty()).map_err(Refusal::internal)
    }

    /// A folder for the files of one request, gone when it is dropped.
    fn temporary(&self) -> std::io::Result<tempfile::TempDir> {
        tempfile::tempdir_in(&self.spool)
    }

    /// Writes the body of `req`, decompressed, to a file.
    async fn receive(&self, req: Request) -> Result<(tempfile::TempDir, PathBuf), Refusal> {
        let max = self.limits.max_pack;
        let packed = is_gzip(req.headers())?;
        let dir = self.temporary()?;
        let path = dir.path().join("body");
        let mut file = tokio::fs::File::create(&path).await?;
        let mut body = req.into_body().into_data_stream();
        let mut size = 0;
        while let Some(part) = body.next().await {
            let part = part.map_err(|_| Refusal::bad("the body ended early"))?;
            size += part.len() as u64;
            if size > max {
                return Err(Refusal::too_large());
            }
            file.write_all(&part).await?;
        }
        file.flush().await?;
        drop(file);
        if !packed {
            return Ok((dir, path));
        }
        blocking(move || {
            let to = dir.path().join("pack");
            let mut input = MultiGzDecoder::new(std::io::BufReader::new(std::fs::File::open(&path)?));
            let mut out = std::fs::File::create(&to)?;
            let mut buffer = vec![0; 256 << 10];
            let mut size = 0;
            loop {
                let n = input.read(&mut buffer).map_err(|_| Refusal::bad("the body is not gzip"))?;
                if n == 0 {
                    break;
                }
                size += n as u64;
                if size > max {
                    return Err(Refusal::too_large());
                }
                out.write_all(&buffer[..n])?;
            }
            std::fs::remove_file(&path)?;
            Ok((dir, to))
        })
        .await
    }
}

fn rights(who: &Who) -> Rights {
    Rights { author: who.author().map(str::to_string), purge: who.may_purge() }
}

fn wrong_method() -> Refusal {
    Refusal::new(StatusCode::METHOD_NOT_ALLOWED, "METHOD", "this path does not take the method")
}

/// Runs what blocks (SQLite, files) off the async threads.
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Result<T, Refusal> + Send + 'static) -> Result<T, Refusal> {
    tokio::task::spawn_blocking(f).await.map_err(Refusal::internal)?
}

/// Whether the client takes compressed answers.
fn accepts_gzip(headers: &HeaderMap) -> bool {
    let accepted = headers.get(header::ACCEPT_ENCODING).and_then(|v| v.to_str().ok()).unwrap_or("");
    accepted.split(',').any(|v| {
        let mut parts = v.split(';').map(str::trim);
        let gzip = parts.next().is_some_and(|name| name.eq_ignore_ascii_case("gzip"));
        gzip && !parts.any(|p| p.strip_prefix("q=").is_some_and(|q| q.parse() == Ok(0.0)))
    })
}

/// Whether the body is compressed; 415 for a coding other than gzip.
fn is_gzip(headers: &HeaderMap) -> Result<bool, Refusal> {
    match headers.get(header::CONTENT_ENCODING).map(|v| v.to_str().unwrap_or("?").to_ascii_lowercase()).as_deref() {
        None | Some("identity") => Ok(false),
        Some("gzip") => Ok(true),
        _ => Err(Refusal::new(StatusCode::UNSUPPORTED_MEDIA_TYPE, "ENCODING", "a body is plain or gzip")),
    }
}

fn json_answer(body: &Value, etag: Option<&str>, gzip: bool) -> Result<Response, Refusal> {
    let mut bytes = serde_json::to_vec(body).map_err(Refusal::internal)?;
    let mut res = Response::builder()
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::VARY, "Accept-Encoding")
        // a browser would keep the answer beyond the account's rights
        .header(header::CACHE_CONTROL, "no-store");
    // a packet holds this much anyway
    if gzip && bytes.len() > 1024 {
        let mut out = GzEncoder::new(Vec::new(), Compression::fast());
        out.write_all(&bytes)?;
        bytes = out.finish()?;
        res = res.header(header::CONTENT_ENCODING, "gzip");
    }
    if let Some(etag) = etag {
        res = res.header(header::ETAG, etag);
    }
    res.body(Body::from(bytes)).map_err(Refusal::internal)
}
