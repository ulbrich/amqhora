//! Artefacts over HTTP: `/artefacts/<bucket>/<path>` serves the current
//! content of the files of the buckets listed in `[artefacts]`, read-only
//! and without keys, as a static web server would: build artefacts and
//! documentation that a CI job publishes over S3.
//!
//! A folder asked for without its slash is redirected to it with the slash;
//! with it, its `index.html` is served, never a listing. What is missing is
//! a 404, with the bucket's `/404.html` as its body if it has one. Encrypted
//! buckets are refused (403) whatever the path: the endpoint never unlocks,
//! and never serves what a key protects to someone without one.
//!
//! Every answer carries a sandbox Content-Security-Policy without
//! `allow-same-origin`: a page runs in an opaque origin, so it cannot use a
//! login the browser keeps for this origin (WebDAV's Basic authentication)
//! to reach S3, WebDAV or SQL on the same address.

use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use amqhora::{Id, Kind};
use axum::body::Body;
use http::{HeaderValue, Method, Response, StatusCode, header};

use crate::conditions::Tag;
use crate::store::{Bucket, Store, StoreError};

/// The sandbox of every answer: scripts, forms, pop-ups and downloads work;
/// the page's origin is opaque, so it gets neither the cookies nor the
/// stored logins of this origin.
pub const SANDBOX: &str = "sandbox allow-scripts allow-forms allow-popups allow-downloads";

/// Every answer is revalidated before a cache uses it: the paths are not
/// named after their content, so a new deploy must show at once, and the
/// ETag makes the check of a file that did not change a 304.
const CACHE_CONTROL: &str = "no-cache";

/// The page a folder shows.
const INDEX: &str = "index.html";

/// The page of what is missing, at the root of a bucket.
const NOT_FOUND_PAGE: &str = "404.html";

/// The endpoint: the buckets it serves, and those it refuses because the
/// server has their password.
pub struct Artefacts {
    store: Arc<Store>,
    /// Names, `prefix*` patterns, or `*` for all ([`crate::access::matches`]).
    buckets: Vec<String>,
    /// The buckets with a password in the configuration: encrypted.
    encrypted: Vec<String>,
}

/// A file to send: its current version.
struct Page {
    node: Id,
    version: Id,
    size: u64,
    media_type: String,
    /// The content hash in hex: the ETag.
    hash: String,
    /// Unix milliseconds: when the version became the current one.
    modified: i64,
}

/// What a path leads to.
enum Found {
    Page(Arc<Bucket>, Page),
    /// A folder without its slash.
    Folder,
    /// Nothing; the bucket's 404 page if it has one.
    Missing(Option<(Arc<Bucket>, Page)>),
    /// An encrypted bucket, or a sealed name or content.
    Refused,
}

impl Artefacts {
    pub fn new(store: Arc<Store>, buckets: Vec<String>, encrypted: Vec<String>) -> Artefacts {
        Artefacts { store, buckets, encrypted }
    }

    /// Answers `req`, whose path begins with `prefix`.
    pub async fn handle(self: Arc<Self>, req: http::Request<Body>, prefix: &str) -> Response<Body> {
        let head = match *req.method() {
            Method::GET => false,
            Method::HEAD => true,
            _ => {
                let mut res = text(StatusCode::METHOD_NOT_ALLOWED, "Method Not Allowed\n");
                res.headers_mut().insert(header::ALLOW, HeaderValue::from_static("GET, HEAD"));
                return res;
            }
        };
        let raw = req.uri().path().strip_prefix(prefix).unwrap_or("");
        let Some(path) = parse(raw) else {
            return text(StatusCode::BAD_REQUEST, "Bad Request\n");
        };
        let Target::In { bucket, names, folder } = path else { return not_found() };
        let listed = crate::valid_bucket_name(&bucket) && crate::access::matches(&self.buckets, &bucket);
        if !listed {
            return not_found();
        }
        if self.encrypted.contains(&bucket) {
            return forbidden();
        }
        let this = self.clone();
        let found = tokio::task::spawn_blocking(move || this.find(&bucket, &names, folder)).await;
        match found {
            Ok(Ok(Found::Page(b, page))) => send(&req, b, page, head),
            Ok(Ok(Found::Folder)) => {
                let mut location = format!("{}/", req.uri().path());
                if let Some(q) = req.uri().query() {
                    location.push('?');
                    location.push_str(q);
                }
                let mut res = text(StatusCode::MOVED_PERMANENTLY, "Moved Permanently\n");
                match HeaderValue::from_str(&location) {
                    Ok(v) => drop(res.headers_mut().insert(header::LOCATION, v)),
                    Err(_) => return text(StatusCode::BAD_REQUEST, "Bad Request\n"),
                }
                res
            }
            Ok(Ok(Found::Missing(None))) => not_found(),
            Ok(Ok(Found::Missing(Some((b, page))))) => not_found_page(b, page, head),
            Ok(Ok(Found::Refused)) => forbidden(),
            Ok(Err(e)) => {
                tracing::error!(error = %e, "artefacts: a read failed");
                text(StatusCode::INTERNAL_SERVER_ERROR, "Internal Server Error\n")
            }
            Err(e) => {
                tracing::error!(error = %e, "artefacts: the read task failed");
                text(StatusCode::INTERNAL_SERVER_ERROR, "Internal Server Error\n")
            }
        }
    }

    /// What the path `names` of `bucket` leads to; `folder` if it ended in
    /// a slash. Blocks.
    fn find(&self, bucket: &str, names: &[String], folder: bool) -> amqhora::Result<Found> {
        let b = match self.store.get(bucket) {
            Ok(b) => b,
            Err(StoreError::NoSuchBucket) => return Ok(Found::Missing(None)),
            Err(StoreError::Library(e)) => return Err(e),
            Err(e) => return Err(amqhora::Error::Internal(format!("{e:?}"))),
        };
        // a container with a key holds what someone meant to protect, also
        // where its names and content are plain
        if b.sealed || !b.reader().container.encryption().keys()?.is_empty() {
            return Ok(Found::Refused);
        }
        let found = self.find_in(&b, names, folder)?;
        Ok(match found {
            Lookup::Page(page) => Found::Page(b, page),
            Lookup::Folder => Found::Folder,
            Lookup::Refused => Found::Refused,
            Lookup::Missing => match self.find_in(&b, &[NOT_FOUND_PAGE.to_string()], false)? {
                Lookup::Page(page) => Found::Missing(Some((b, page))),
                _ => Found::Missing(None),
            },
        })
    }

    fn find_in(&self, b: &Bucket, names: &[String], folder: bool) -> amqhora::Result<Lookup> {
        // a name the format refuses names nothing
        if names.iter().any(|n| !amqhora::valid_name(n)) {
            return Ok(Lookup::Missing);
        }
        let view = b.reader();
        let c = view.container;
        let node = match c.node_at(&names.join("/")) {
            Ok(n) => n,
            Err(e) => return not_there(e),
        };
        if node.name_sealed {
            return Ok(Lookup::Refused);
        }
        let file = match (node.kind, folder) {
            (Kind::File, false) => node,
            (Kind::File, true) => return Ok(Lookup::Missing),
            (Kind::Folder | Kind::Root, false) => return Ok(Lookup::Folder),
            (Kind::Folder | Kind::Root, true) => {
                let mut path = names.to_vec();
                path.push(INDEX.to_string());
                match c.node_at(&path.join("/")) {
                    Ok(n) if n.name_sealed => return Ok(Lookup::Refused),
                    Ok(n) if n.kind == Kind::File => n,
                    Ok(_) => return Ok(Lookup::Missing),
                    Err(e) => return not_there(e),
                }
            }
        };
        let Some(head) = file.head else { return Ok(Lookup::Missing) };
        let v = c.version(head)?;
        if v.sealed {
            return Ok(Lookup::Refused);
        }
        Ok(Lookup::Page(Page {
            node: file.id,
            version: v.id,
            size: v.size,
            media_type: v.media_type,
            hash: v.hash.to_string(),
            // the head moves back when the current version is deleted, to
            // an older version: its time alone would answer If-Modified-Since
            // with a 304 for content the client never had
            modified: v.created_at.max(file.updated_at),
        }))
    }
}

/// What a path in a bucket leads to.
enum Lookup {
    Page(Page),
    Folder,
    Missing,
    Refused,
}

/// What a failed lookup of a path means: nothing there (only nodes outside
/// the trash are found; a path through a file leads nowhere), or a path
/// through sealed names that only the key can compare (`LOCKED`), which is
/// refused. A container with keys, the only kind that can hold sealed
/// names, is refused before any lookup.
fn not_there(e: amqhora::Error) -> amqhora::Result<Lookup> {
    match e.code() {
        Some(amqhora::Code::NotFound | amqhora::Code::NotAFolder) => Ok(Lookup::Missing),
        Some(amqhora::Code::Locked) => Ok(Lookup::Refused),
        _ => Err(e),
    }
}

/// A path after the prefix, taken apart.
#[derive(Debug, PartialEq, Eq)]
enum Target {
    /// `""` or `/`, which lists nothing.
    Top,
    /// A bucket, the names below it, and whether the path ends in a slash.
    In { bucket: String, names: Vec<String>, folder: bool },
}

/// The path after the prefix taken apart; `None` for a path that is
/// refused: an empty part (`a//b`), `.` or `..` (also percent-encoded), an
/// encoded slash or NUL, or a broken percent escape. Names are
/// percent-decoded and kept as bytes; one that is not UTF-8 names nothing.
fn parse(raw: &str) -> Option<Target> {
    if raw.is_empty() || raw == "/" {
        return Some(Target::Top);
    }
    let rest = raw.strip_prefix('/')?;
    let (rest, folder) = match rest.strip_suffix('/') {
        Some(r) => (r, true),
        None => (rest, false),
    };
    let mut parts = Vec::new();
    for part in rest.split('/') {
        let bytes = decode(part)?;
        if bytes.is_empty() || bytes == b"." || bytes == b".." || bytes.iter().any(|&c| c == b'/' || c == 0) {
            return None;
        }
        parts.push(bytes);
    }
    let mut names = Vec::with_capacity(parts.len());
    for p in parts {
        match String::from_utf8(p) {
            Ok(s) => names.push(s),
            // no name of the format: a name that cannot be there
            Err(_) => names.push(String::new()),
        }
    }
    let bucket = names.remove(0);
    Some(Target::In { bucket, names, folder })
}

/// `part` percent-decoded; `None` for a `%` without two hex digits.
fn decode(part: &str) -> Option<Vec<u8>> {
    let b = part.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' {
            let hex = b.get(i + 1..i + 3)?;
            let hex = std::str::from_utf8(hex).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok().filter(|_| hex.bytes().all(|c| c.is_ascii_hexdigit()))?);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    Some(out)
}

/// An answer with the headers every answer of the endpoint carries.
fn guarded(status: StatusCode, body: Body) -> Response<Body> {
    let mut res = Response::new(body);
    *res.status_mut() = status;
    let h = res.headers_mut();
    h.insert(header::CONTENT_SECURITY_POLICY, HeaderValue::from_static(SANDBOX));
    h.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    // a sandboxed page has an opaque origin: it fetches its own files
    // across origins. No credentials are ever allowed.
    h.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, HeaderValue::from_static("*"));
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static(CACHE_CONTROL));
    res
}

/// A short plain-text answer.
fn text(status: StatusCode, body: &'static str) -> Response<Body> {
    let mut res = guarded(status, Body::from(body));
    res.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("text/plain; charset=utf-8"));
    res
}

/// The 404 of a path that leads nowhere, of a bucket that is not listed and
/// of one that does not exist alike.
fn not_found() -> Response<Body> {
    text(StatusCode::NOT_FOUND, "Not Found\n")
}

fn forbidden() -> Response<Body> {
    text(StatusCode::FORBIDDEN, "Forbidden\n")
}

/// Unix milliseconds as an HTTP date.
fn http_date(ms: i64) -> String {
    httpdate::fmt_http_date(UNIX_EPOCH + Duration::from_millis(ms.max(0) as u64))
}

/// An HTTP date in Unix seconds.
fn parse_date(value: &str) -> Option<i64> {
    let t = httpdate::parse_http_date(value.trim()).ok()?;
    let secs = t.duration_since(UNIX_EPOCH).ok()?.as_secs();
    i64::try_from(secs).ok()
}

/// The value of header `name`, if it is text.
fn header_text(req: &http::Request<Body>, name: header::HeaderName) -> Option<&str> {
    req.headers().get(name).and_then(|v| v.to_str().ok())
}

/// A byte range `start..end` of content of `size` bytes, or why there is
/// none.
#[derive(Debug, PartialEq, Eq)]
enum Range {
    /// No range, or one to ignore (several, another unit, broken): all.
    Whole,
    Part(u64, u64),
    /// 416.
    Unsatisfiable,
}

/// A `Range` header with one byte range (RFC 9110, section 14.1.2); several
/// ranges are answered with all of the content, as the RFC allows.
fn range(header: Option<&str>, size: u64) -> Range {
    let Some(spec) = header.and_then(|h| h.trim().strip_prefix("bytes=")) else { return Range::Whole };
    let spec = spec.trim();
    if spec.contains(',') {
        return Range::Whole;
    }
    let Some((first, last)) = spec.split_once('-') else { return Range::Whole };
    let num = |s: &str| (!s.is_empty() && s.bytes().all(|c| c.is_ascii_digit())).then(|| s.parse::<u64>().ok());
    match (num(first), num(last)) {
        // the last n bytes
        (None, Some(Some(n))) if first.is_empty() => {
            if n == 0 || size == 0 {
                Range::Unsatisfiable
            } else {
                Range::Part(size.saturating_sub(n), size)
            }
        }
        (Some(Some(a)), None) if last.is_empty() => {
            if a >= size {
                Range::Unsatisfiable
            } else {
                Range::Part(a, size)
            }
        }
        (Some(Some(a)), Some(Some(b))) if a <= b => {
            if a >= size {
                Range::Unsatisfiable
            } else {
                Range::Part(a, b.saturating_add(1).min(size))
            }
        }
        _ => Range::Whole,
    }
}

/// Whether the entity tags of an `If-None-Match` header match `etag`
/// (quotes taken off), as the weak comparison has it.
fn none_match(header: &str, etag: &str) -> bool {
    match Tag::parse(header, false) {
        Tag::Any => true,
        Tag::Value(v) => v == etag,
        Tag::Values(vs) => vs.iter().any(|v| v == etag),
    }
}

/// Whether an `If-Range` header allows the range: the strong tag of the
/// content, or its exact time.
fn if_range(value: &str, etag: &str, modified_secs: i64) -> bool {
    let value = value.trim();
    if value.starts_with('"') {
        return value.trim_matches('"') == etag;
    }
    if value.starts_with("W/") {
        return false;
    }
    parse_date(value) == Some(modified_secs)
}

/// The headers that describe `page`'s version, for 200, 206 and 304.
fn describe(res: &mut Response<Body>, page: &Page) {
    let h = res.headers_mut();
    if let Ok(v) = HeaderValue::from_str(&format!("\"{}\"", page.hash)) {
        h.insert(header::ETAG, v);
    }
    if let Ok(v) = HeaderValue::from_str(&http_date(page.modified)) {
        h.insert(header::LAST_MODIFIED, v);
    }
}

fn content_type(res: &mut Response<Body>, media_type: &str) {
    let v = HeaderValue::from_str(media_type)
        .unwrap_or_else(|_| HeaderValue::from_static(crate::objects::DEFAULT_MEDIA_TYPE));
    res.headers_mut().insert(header::CONTENT_TYPE, v);
}

/// The content of `page`, `start..end` of it, streamed in chunks; nothing
/// for HEAD or an empty range.
fn body(b: Arc<Bucket>, page: &Page, part: Option<(u64, u64)>, head: bool) -> Body {
    let (start, end) = part.unwrap_or((0, page.size));
    if head || end <= start {
        return Body::empty();
    }
    Body::from_stream(crate::streams::download(b, page.node, Some(page.version), part))
}

/// Sends `page` as the answer to `req`: 304 if the client's copy is
/// current, 206 for a range, 416 for one beyond the content, else 200.
fn send(req: &http::Request<Body>, b: Arc<Bucket>, page: Page, head: bool) -> Response<Body> {
    let modified_secs = page.modified.div_euclid(1000);
    // If-None-Match decides when it is given, else If-Modified-Since
    // (RFC 9110, section 13.2.2)
    let not_modified = match header_text(req, header::IF_NONE_MATCH) {
        Some(tags) => none_match(tags, &page.hash),
        None => {
            header_text(req, header::IF_MODIFIED_SINCE).and_then(parse_date).is_some_and(|since| modified_secs <= since)
        }
    };
    if not_modified {
        let mut res = guarded(StatusCode::NOT_MODIFIED, Body::empty());
        describe(&mut res, &page);
        return res;
    }
    // only GET has ranges; If-Range with another tag or time asks for all
    let asked = if head { None } else { header_text(req, header::RANGE) };
    let asked = match header_text(req, header::IF_RANGE) {
        Some(v) if !if_range(v, &page.hash, modified_secs) => None,
        _ => asked,
    };
    let (status, part) = match range(asked, page.size) {
        Range::Whole => (StatusCode::OK, None),
        Range::Part(start, end) => (StatusCode::PARTIAL_CONTENT, Some((start, end))),
        Range::Unsatisfiable => {
            let mut res = text(StatusCode::RANGE_NOT_SATISFIABLE, "Range Not Satisfiable\n");
            if let Ok(v) = HeaderValue::from_str(&format!("bytes */{}", page.size)) {
                res.headers_mut().insert(header::CONTENT_RANGE, v);
            }
            describe(&mut res, &page);
            return res;
        }
    };
    let (start, end) = part.unwrap_or((0, page.size));
    let mut res = guarded(status, body(b, &page, part, head));
    describe(&mut res, &page);
    content_type(&mut res, &page.media_type);
    let h = res.headers_mut();
    h.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    h.insert(header::CONTENT_LENGTH, HeaderValue::from(end - start));
    if part.is_some()
        && let Ok(v) = HeaderValue::from_str(&format!("bytes {start}-{}/{}", end - 1, page.size))
    {
        h.insert(header::CONTENT_RANGE, v);
    }
    res
}

/// The bucket's 404 page as the answer: status 404, its content and type,
/// no conditions or ranges.
fn not_found_page(b: Arc<Bucket>, page: Page, head: bool) -> Response<Body> {
    let mut res = guarded(StatusCode::NOT_FOUND, body(b, &page, None, head));
    content_type(&mut res, &page.media_type);
    res.headers_mut().insert(header::CONTENT_LENGTH, HeaderValue::from(page.size));
    res
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paths() {
        let p = |raw: &str| parse(raw);
        let at = |bucket: &str, names: &[&str], folder: bool| {
            Some(Target::In { bucket: bucket.into(), names: names.iter().map(|n| n.to_string()).collect(), folder })
        };
        assert_eq!(p(""), Some(Target::Top));
        assert_eq!(p("/"), Some(Target::Top));
        assert_eq!(p("/site"), at("site", &[], false));
        assert_eq!(p("/site/"), at("site", &[], true));
        assert_eq!(p("/site/a%20b/c.html"), at("site", &["a b", "c.html"], false));
        assert_eq!(p("/site/docs/"), at("site", &["docs"], true));
        assert_eq!(p("/site/%C3%A9"), at("site", &["\u{e9}"], false));
        // not UTF-8: a name that cannot be there
        assert_eq!(p("/site/%FF"), at("site", &[""], false));
        for bad in [
            "site",
            "//site",
            "/site//a",
            "/site/a//",
            "/site/..",
            "/site/%2e%2E",
            "/site/./a",
            "/site/%2e",
            "/site/a%2fb",
            "/site/a%00",
            "/site/%",
            "/site/%4",
            "/site/%zz",
            "/site/%+1",
            "/..",
        ] {
            assert_eq!(p(bad), None, "{bad}");
        }
    }

    #[test]
    fn ranges() {
        assert_eq!(range(None, 10), Range::Whole);
        assert_eq!(range(Some("bytes=0-4"), 10), Range::Part(0, 5));
        assert_eq!(range(Some("bytes=5-"), 10), Range::Part(5, 10));
        assert_eq!(range(Some("bytes=-3"), 10), Range::Part(7, 10));
        assert_eq!(range(Some("bytes=-30"), 10), Range::Part(0, 10));
        assert_eq!(range(Some("bytes=8-100"), 10), Range::Part(8, 10));
        assert_eq!(range(Some("bytes=9-9"), 10), Range::Part(9, 10));
        for bad in ["bytes=10-", "bytes=10-12", "bytes=-0"] {
            assert_eq!(range(Some(bad), 10), Range::Unsatisfiable, "{bad}");
        }
        assert_eq!(range(Some("bytes=0-"), 0), Range::Unsatisfiable);
        assert_eq!(range(Some("bytes=-1"), 0), Range::Unsatisfiable);
        for ignored in ["bytes=0-1,3-4", "items=0-1", "bytes=a-b", "bytes=5-2", "bytes=-", "bytes=+1-2", "bytes 0-1"] {
            assert_eq!(range(Some(ignored), 10), Range::Whole, "{ignored}");
        }
    }

    #[test]
    fn conditions() {
        assert!(none_match("\"abc\"", "abc"));
        assert!(none_match("W/\"abc\"", "abc"));
        assert!(none_match("\"x\", \"abc\"", "abc"));
        assert!(none_match("*", "abc"));
        assert!(!none_match("\"abd\"", "abc"));
        assert!(if_range("\"abc\"", "abc", 0));
        assert!(!if_range("W/\"abc\"", "abc", 0));
        assert!(!if_range("\"abd\"", "abc", 0));
        let date = http_date(1_700_000_000_123);
        assert_eq!(parse_date(&date), Some(1_700_000_000));
        assert!(if_range(&date, "abc", 1_700_000_000));
        assert!(!if_range(&date, "abc", 1_700_000_001));
        assert_eq!(parse_date("yesterday"), None);
    }
}
