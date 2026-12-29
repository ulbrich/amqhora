//! WebDAV locks, kept in `<data>/.amqhorad/locks.json` so that they survive
//! a restart: a client that took a lock before the restart still holds it
//! after, and a client that did not still cannot write. S3 writes check the
//! same locks ([`Locks::locked`]); S3 has no lock tokens, so a lock refuses
//! every S3 write to what it covers.
//!
//! The file is rewritten on each change. Locks are few and short-lived
//! (an editor holds one per open document), so the cost is small, and a
//! whole file read at start is simpler to keep correct than a log.
//!
//! What a lock covers follows RFC 4918: its own path, and with depth
//! infinity (`deep`) everything below. A check with `deep` (a DELETE or
//! MOVE of a folder) also meets the locks below the path. A lock whose
//! timeout has run out no longer counts and is dropped.
//!
//! Every lock runs out after at most [`MAX_LOCK`], whatever timeout the
//! client asks for, so that a client that forgets its lock, or crashes,
//! blocks writes for a limited time only. A bucket's container may lower
//! the maximum with its property [`MAX_LOCK_PROPERTY`] ([`max_lock`]).

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use dav_server::davpath::DavPath;
use dav_server::ls::{DavLock, DavLockSystem, LsFuture};
use futures::FutureExt;
use serde::{Deserialize, Serialize};
use xmltree::Element;

use crate::store::Bucket;

/// The longest a lock lasts: two hours, long enough for an editor that
/// refreshes its lock now and then, short enough that a forgotten one
/// does not block a document for a day.
pub const MAX_LOCK: Duration = Duration::from_secs(2 * 60 * 60);

/// The container property by which a bucket lowers [`MAX_LOCK`], in
/// seconds.
pub const MAX_LOCK_PROPERTY: &str = "amqhorad.max_lock_seconds";

/// The longest a lock lasts in a bucket whose container has `value` as its
/// [`MAX_LOCK_PROPERTY`]: the value if it is a positive integer below
/// [`MAX_LOCK`], otherwise [`MAX_LOCK`]. A value that is not a positive
/// integer is ignored.
pub fn max_lock(value: Option<&str>) -> Duration {
    lowered(value, MAX_LOCK)
}

/// `max`, or less if `value` (of a container property) is a positive
/// integer of seconds below it. Anything else is ignored: a property can
/// lower a server's limit, never raise it.
pub fn lowered(value: Option<&str>, max: Duration) -> Duration {
    value
        .filter(|v| !v.is_empty() && v.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&s| s > 0)
        .map_or(max, |s| Duration::from_secs(s).min(max))
}

/// The longest a lock lasts in bucket `b`: [`max_lock`] of its container's
/// [`MAX_LOCK_PROPERTY`].
pub fn bucket_max(b: &Bucket) -> Duration {
    max_lock(b.reader().container.properties().get(MAX_LOCK_PROPERTY).ok().flatten().as_deref())
}

/// The timeout a `Timeout` header asks for (RFC 4918, section 10.7): its
/// first entry, `Second-N`; `None` for `Infinite`, for no header and for
/// one that cannot be read, which all get the maximum.
pub fn asked_timeout(header: Option<&str>) -> Option<Duration> {
    let first = header?.split(',').next()?.trim();
    let seconds = first.strip_prefix("Second-")?;
    if seconds.is_empty() || !seconds.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    // more seconds than a u64 holds is longer than any maximum
    Some(seconds.parse::<u64>().map_or(Duration::MAX, Duration::from_secs))
}

/// Cuts the locks of bucket `b` to its maximum ([`Locks::cut_to`]), if it
/// has any: before a request looks at them, since a program may lower the
/// maximum in the container while the server runs.
pub fn enforce(locks: &Locks, b: &Bucket) {
    if locks.any_in(&b.name) {
        locks.cut_to(&b.name, bucket_max(b));
    }
}

/// The locks of a data folder, with the longest a lock taken or refreshed
/// through it may last.
#[derive(Debug, Clone)]
pub struct Locks {
    inner: Arc<Inner>,
    max: Duration,
    /// The timeout the request asks for, read from its `Timeout` header
    /// ([`Locks::asking`]), in place of the one dav-server passes: that one
    /// is cut to 600 seconds for an exclusive lock. `None`: dav-server's.
    asked: Option<Option<Duration>>,
}

#[derive(Debug)]
struct Inner {
    /// `locks.json`.
    file: PathBuf,
    locks: Mutex<Vec<DavLock>>,
}

/// One lock as the file keeps it.
#[derive(Serialize, Deserialize)]
struct Record {
    token: String,
    /// URL-encoded, without the prefix: `/bucket/key`.
    path: String,
    principal: Option<String>,
    /// The `owner` element the client sent, as XML.
    owner: Option<String>,
    /// The timeout of the lock, in seconds; `None` (from older files) is
    /// read as the maximum.
    timeout: Option<u64>,
    /// When the lock runs out, in milliseconds since 1970; `None` (from
    /// older files) is read as the maximum from now.
    expires: Option<u64>,
    shared: bool,
    deep: bool,
}

fn millis(t: SystemTime) -> u64 {
    t.duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// `path` without a trailing slash; the root is empty.
fn trimmed(path: &[u8]) -> &[u8] {
    path.strip_suffix(b"/").unwrap_or(path)
}

/// Whether `a` is strictly below `b`.
fn below(a: &[u8], b: &[u8]) -> bool {
    let (a, b) = (trimmed(a), trimmed(b));
    a.len() > b.len() && a.starts_with(b) && a[b.len()] == b'/'
}

/// Whether lock `l` covers `path`: the same path, a deep lock above it, or
/// with `deep` any lock below it.
fn covers(l: &DavLock, path: &[u8], deep: bool) -> bool {
    let at = l.path.as_bytes();
    trimmed(at) == trimmed(path) || (l.deep && below(path, at)) || (deep && below(at, path))
}

fn live(l: &DavLock, now: SystemTime) -> bool {
    l.timeout_at.is_none_or(|t| t > now)
}

/// Whether lock `l` is on bucket `bucket` or something in it.
fn in_bucket(l: &DavLock, bucket: &str) -> bool {
    let at = l.path.as_bytes();
    let at = at.strip_prefix(b"/").unwrap_or(at);
    at.strip_prefix(bucket.as_bytes()).is_some_and(|rest| rest.is_empty() || rest[0] == b'/')
}

/// Cuts lock `l` to `max`, counted from when it was taken or last
/// refreshed (and never from later than `now`); whether it changed.
fn cut(l: &mut DavLock, max: Duration, now: SystemTime) -> bool {
    let timeout = l.timeout.unwrap_or(MAX_LOCK);
    let at = l.timeout_at.unwrap_or(now + timeout);
    let taken = at.checked_sub(timeout).unwrap_or(UNIX_EPOCH).min(now);
    let (timeout_at, timeout) = (at.min(taken + max), timeout.min(max));
    let changed = l.timeout_at != Some(timeout_at) || l.timeout != Some(timeout);
    l.timeout_at = Some(timeout_at);
    l.timeout = Some(timeout);
    changed
}

impl Locks {
    /// The locks of the data folder `data`, as the last run left them;
    /// `prefix` is where WebDAV is served.
    pub fn open(data: &Path, prefix: &str) -> io::Result<Locks> {
        let file = data.join(".amqhorad").join("locks.json");
        let records: Vec<Record> = match fs::read(&file) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|e| {
                io::Error::new(io::ErrorKind::InvalidData, format!("{} is damaged: {e}", file.display()))
            })?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => Vec::new(),
            Err(e) => return Err(e),
        };
        let now = SystemTime::now();
        let mut locks = Vec::new();
        for r in records {
            let mut path = DavPath::new(&format!("{prefix}{}", r.path))
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, format!("a lock on {}", r.path)))?;
            path.set_prefix(prefix)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, format!("a lock on {}", r.path)))?;
            let owner = match r.owner {
                Some(xml) => Some(Box::new(
                    Element::parse(xml.as_bytes()).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?,
                )),
                None => None,
            };
            let timeout = r.timeout.map_or(MAX_LOCK, Duration::from_secs);
            let mut lock = DavLock {
                token: r.token,
                path: Box::new(path),
                principal: r.principal,
                owner,
                timeout_at: Some(r.expires.map_or(now + timeout, |ms| UNIX_EPOCH + Duration::from_millis(ms))),
                timeout: Some(timeout),
                shared: r.shared,
                deep: r.deep,
            };
            // a lock from a file written with a longer maximum, or by hand,
            // runs out within the maximum from when it was taken; a
            // bucket's own maximum cuts it before a request looks at it
            // ([`Locks::cut_to`])
            cut(&mut lock, MAX_LOCK, now);
            if live(&lock, now) {
                locks.push(lock);
            }
        }
        Ok(Locks { inner: Arc::new(Inner { file, locks: Mutex::new(locks) }), max: MAX_LOCK, asked: None })
    }

    /// The same locks, through which a lock lasts at most `max` (never more
    /// than [`MAX_LOCK`]).
    pub fn with_max(&self, max: Duration) -> Locks {
        Locks { inner: self.inner.clone(), max: max.min(MAX_LOCK), asked: self.asked }
    }

    /// The same locks, through which a lock or refresh gets the timeout
    /// that `header`, the request's `Timeout` header, asks for
    /// ([`asked_timeout`]), whatever dav-server passes. dav-server cuts an
    /// exclusive lock's timeout to 600 seconds before the lock system sees
    /// it; read here, every lock follows the same maximum.
    pub fn asking(&self, header: Option<&str>) -> Locks {
        Locks { asked: Some(asked_timeout(header)), ..self.clone() }
    }

    /// The timeout of a lock for which dav-server passes `passed`: the one
    /// the request asks for if read ([`Locks::asking`]), else `passed`.
    /// `None` (no timeout, or infinite) and anything longer become the
    /// maximum.
    fn capped(&self, passed: Option<Duration>) -> Duration {
        self.asked.unwrap_or(passed).map_or(self.max, |t| t.min(self.max))
    }

    /// Whether a lock is on `bucket` or something in it.
    pub fn any_in(&self, bucket: &str) -> bool {
        self.held().iter().any(|l| in_bucket(l, bucket))
    }

    /// Cuts the locks of `bucket` to `max`, the bucket's maximum, counted
    /// from when each was taken or last refreshed: locks kept from an
    /// earlier run, and those taken before the bucket lowered its maximum.
    pub fn cut_to(&self, bucket: &str, max: Duration) {
        let mut locks = self.held();
        let now = SystemTime::now();
        let mut changed = false;
        for l in locks.iter_mut().filter(|l| in_bucket(l, bucket)) {
            changed |= cut(l, max, now);
        }
        locks.retain(|l| live(l, now));
        if changed {
            self.save(&locks);
        }
    }

    /// Drops every lock of `bucket`, which is gone.
    pub fn drop_bucket(&self, bucket: &str) {
        let mut locks = self.held();
        let before = locks.len();
        locks.retain(|l| !in_bucket(l, bucket));
        if locks.len() < before {
            self.save(&locks);
        }
    }

    /// Whether a lock covers `key` of `bucket`: an S3 write there is refused.
    pub fn locked(&self, bucket: &str, key: &str) -> bool {
        let path = format!("/{bucket}/{key}");
        let now = SystemTime::now();
        self.held().iter().any(|l| live(l, now) && covers(l, path.as_bytes(), false))
    }

    /// [`Locks::locked`], or a lock on something below `key`: for changes
    /// that move or delete a folder with all it holds.
    pub fn locked_with_below(&self, bucket: &str, key: &str) -> bool {
        let path = format!("/{bucket}/{key}");
        let now = SystemTime::now();
        self.held().iter().any(|l| live(l, now) && covers(l, path.as_bytes(), true))
    }

    /// The locks still live; the others are dropped.
    fn held(&self) -> MutexGuard<'_, Vec<DavLock>> {
        let mut locks = self.inner.locks.lock().unwrap_or_else(|e| e.into_inner());
        let now = SystemTime::now();
        locks.retain(|l| live(l, now));
        locks
    }

    /// Writes `locks` to the file: a temporary file renamed over it, so that
    /// a crash leaves the old or the new list, never half of one. A failure
    /// is logged; the locks hold in memory until the server stops.
    fn save(&self, locks: &[DavLock]) {
        if let Err(e) = self.write(locks) {
            tracing::error!(file = %self.inner.file.display(), error = %e, "cannot keep the WebDAV locks");
        }
    }

    fn write(&self, locks: &[DavLock]) -> io::Result<()> {
        let records: Vec<Record> = locks
            .iter()
            .map(|l| Record {
                token: l.token.clone(),
                path: l.path.as_url_string(),
                principal: l.principal.clone(),
                owner: l.owner.as_ref().and_then(|o| {
                    let mut xml = Vec::new();
                    o.write(&mut xml).ok()?;
                    String::from_utf8(xml).ok()
                }),
                timeout: l.timeout.map(|d| d.as_secs()),
                expires: l.timeout_at.map(millis),
                shared: l.shared,
                deep: l.deep,
            })
            .collect();
        let dir = self.inner.file.parent().unwrap_or(Path::new("."));
        fs::create_dir_all(dir)?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        serde_json::to_writer(&mut tmp, &records)?;
        tmp.as_file().sync_all()?;
        tmp.persist(&self.inner.file).map_err(|e| e.error)?;
        Ok(())
    }
}

impl DavLockSystem for Locks {
    fn lock(
        &'_ self,
        path: &DavPath,
        principal: Option<&str>,
        owner: Option<&Element>,
        timeout: Option<Duration>,
        shared: bool,
        deep: bool,
    ) -> LsFuture<'_, Result<DavLock, DavLock>> {
        let mut locks = self.held();
        // two shared locks can overlap; anything else conflicts
        if let Some(l) = locks.iter().find(|l| covers(l, path.as_bytes(), deep) && !(shared && l.shared)) {
            return futures::future::ready(Err(l.clone())).boxed();
        }
        let lock = DavLock {
            token: uuid::Uuid::new_v4().urn().to_string(),
            path: Box::new(path.clone()),
            principal: principal.map(String::from),
            owner: owner.map(|o| Box::new(o.clone())),
            timeout_at: Some(SystemTime::now() + self.capped(timeout)),
            timeout: Some(self.capped(timeout)),
            shared,
            deep,
        };
        locks.push(lock.clone());
        self.save(&locks);
        futures::future::ready(Ok(lock)).boxed()
    }

    fn unlock(&'_ self, path: &DavPath, token: &str) -> LsFuture<'_, Result<(), ()>> {
        let mut locks = self.held();
        let before = locks.len();
        locks.retain(|l| !(l.token == token && covers(l, path.as_bytes(), false)));
        let found = locks.len() < before;
        if found {
            self.save(&locks);
        }
        futures::future::ready(if found { Ok(()) } else { Err(()) }).boxed()
    }

    fn refresh(&'_ self, path: &DavPath, token: &str, timeout: Option<Duration>) -> LsFuture<'_, Result<DavLock, ()>> {
        let mut locks = self.held();
        let Some(l) = locks.iter_mut().find(|l| l.token == token && covers(l, path.as_bytes(), false)) else {
            return futures::future::ready(Err(())).boxed();
        };
        let timeout = self.capped(timeout);
        l.timeout = Some(timeout);
        l.timeout_at = Some(SystemTime::now() + timeout);
        let lock = l.clone();
        self.save(&locks);
        futures::future::ready(Ok(lock)).boxed()
    }

    fn check(
        &'_ self,
        path: &DavPath,
        principal: Option<&str>,
        ignore_principal: bool,
        deep: bool,
        submitted_tokens: &[String],
    ) -> LsFuture<'_, Result<(), DavLock>> {
        let locks = self.held();
        let mut holds = false;
        let mut shared = None;
        for l in locks.iter().filter(|l| covers(l, path.as_bytes(), deep)) {
            if submitted_tokens.contains(&l.token) && (ignore_principal || principal == l.principal.as_deref()) {
                holds = true;
            } else if !l.shared {
                return futures::future::ready(Err(l.clone())).boxed();
            } else {
                shared.get_or_insert(l);
            }
        }
        // a shared lock lets in whoever holds one of the shared locks
        let result = match shared {
            Some(l) if !holds => Err(l.clone()),
            _ => Ok(()),
        };
        futures::future::ready(result).boxed()
    }

    fn discover(&'_ self, path: &DavPath) -> LsFuture<'_, Vec<DavLock>> {
        let locks = self.held();
        let found = locks.iter().filter(|l| covers(l, path.as_bytes(), false)).cloned().collect();
        futures::future::ready(found).boxed()
    }

    fn delete(&'_ self, path: &DavPath) -> LsFuture<'_, Result<(), ()>> {
        let mut locks = self.held();
        let before = locks.len();
        let at = path.as_bytes();
        locks.retain(|l| !(trimmed(l.path.as_bytes()) == trimmed(at) || below(l.path.as_bytes(), at)));
        if locks.len() < before {
            self.save(&locks);
        }
        futures::future::ready(Ok(())).boxed()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paths_below() {
        assert!(below(b"/a/b", b"/a"));
        assert!(below(b"/a/b/", b"/a/"));
        assert!(below(b"/a", b"/"));
        assert!(!below(b"/ab", b"/a"));
        assert!(!below(b"/a", b"/a/"));
    }

    #[test]
    fn asked_timeouts() {
        let secs = |s| Some(Duration::from_secs(s));
        assert_eq!(asked_timeout(Some("Second-3600")), secs(3600));
        assert_eq!(asked_timeout(Some(" Second-30 , Infinite")), secs(30));
        assert_eq!(asked_timeout(Some("Second-99999999999999999999999")), Some(Duration::MAX));
        for none in [None, Some("Infinite"), Some("Infinite, Second-30"), Some("Second-"), Some("Second-x"), Some("")] {
            assert_eq!(asked_timeout(none), None, "{none:?}");
        }
    }

    #[test]
    fn maxima() {
        assert_eq!(max_lock(None), MAX_LOCK);
        assert_eq!(max_lock(Some("60")), Duration::from_secs(60));
        assert_eq!(max_lock(Some("0060")), Duration::from_secs(60));
        for ignored in ["0", "-5", "+5", "1.5", " 60", "", "an hour", "99999", "99999999999999999999999"] {
            assert_eq!(max_lock(Some(ignored)), MAX_LOCK, "{ignored:?}");
        }
    }

    // Locks kept by a run with a longer maximum, or without one, are cut
    // to the maximum from now when they are read.
    #[test]
    fn kept_locks_are_cut_to_the_maximum() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join(".amqhorad")).unwrap();
        let far = millis(SystemTime::now() + Duration::from_secs(10 * 24 * 60 * 60));
        let soon = millis(SystemTime::now() + Duration::from_secs(60));
        let file = format!(
            r#"[{{"token":"a","path":"/box/a","principal":null,"owner":null,"timeout":null,"expires":null,"shared":false,"deep":true}},
               {{"token":"b","path":"/box/b","principal":null,"owner":null,"timeout":864000,"expires":{far},"shared":false,"deep":false}},
               {{"token":"c","path":"/box/c","principal":null,"owner":null,"timeout":60,"expires":{soon},"shared":false,"deep":false}}]"#
        );
        std::fs::write(dir.path().join(".amqhorad/locks.json"), file).unwrap();
        let locks = Locks::open(dir.path(), "/dav").unwrap();
        let latest = SystemTime::now() + MAX_LOCK;
        let held = locks.held();
        assert_eq!(held.len(), 3);
        for l in held.iter() {
            assert!(l.timeout_at.unwrap() <= latest, "{}", l.token);
            assert!(l.timeout.unwrap() <= MAX_LOCK, "{}", l.token);
        }
        let c = held.iter().find(|l| l.token == "c").unwrap();
        assert_eq!(c.timeout, Some(Duration::from_secs(60)), "a shorter lock stays as it is");
    }

    // A bucket's maximum cuts its locks, counted from when each was taken;
    // other buckets' locks stay as they are.
    #[test]
    fn locks_are_cut_to_a_buckets_maximum() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join(".amqhorad")).unwrap();
        let hour = millis(SystemTime::now() + Duration::from_secs(3600));
        let file = format!(
            r#"[{{"token":"a","path":"/box/a","principal":null,"owner":null,"timeout":3600,"expires":{hour},"shared":false,"deep":false}},
               {{"token":"b","path":"/box2/b","principal":null,"owner":null,"timeout":3600,"expires":{hour},"shared":false,"deep":false}},
               {{"token":"c","path":"/box/","principal":null,"owner":null,"timeout":3600,"expires":{hour},"shared":false,"deep":true}}]"#
        );
        std::fs::write(dir.path().join(".amqhorad/locks.json"), file).unwrap();
        let locks = Locks::open(dir.path(), "/dav").unwrap();
        assert!(locks.any_in("box") && locks.any_in("box2") && !locks.any_in("bo"));
        locks.cut_to("box", Duration::from_secs(60));
        let soon = SystemTime::now() + Duration::from_secs(61);
        for l in locks.held().iter() {
            let cut = l.token != "b";
            assert_eq!(l.timeout_at.unwrap() <= soon, cut, "{}", l.token);
            assert_eq!(l.timeout == Some(Duration::from_secs(60)), cut, "{}", l.token);
        }
        // kept so
        let again = Locks::open(dir.path(), "/dav").unwrap();
        assert!(again.held().iter().all(|l| (l.timeout_at.unwrap() <= soon) == (l.token != "b")));
        again.drop_bucket("box");
        assert_eq!(again.held().len(), 1);
        assert_eq!(Locks::open(dir.path(), "/dav").unwrap().held().len(), 1);
        // a lock whose time is up under the new maximum is gone
        let old = millis(SystemTime::now() + Duration::from_secs(3000));
        let file = format!(
            r#"[{{"token":"d","path":"/box/d","principal":null,"owner":null,"timeout":3600,"expires":{old},"shared":false,"deep":false}}]"#
        );
        std::fs::write(dir.path().join(".amqhorad/locks.json"), file).unwrap();
        let locks = Locks::open(dir.path(), "/dav").unwrap();
        locks.cut_to("box", Duration::from_secs(60));
        assert!(!locks.locked("box", "d"));
    }
}
