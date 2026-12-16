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

/// The locks of a data folder.
#[derive(Debug, Clone)]
pub struct Locks(Arc<Inner>);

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
    /// The timeout the client asked for, in seconds; `None` for infinite.
    timeout: Option<u64>,
    /// When the lock runs out, in milliseconds since 1970.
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
            let lock = DavLock {
                token: r.token,
                path: Box::new(path),
                principal: r.principal,
                owner,
                timeout_at: r.expires.map(|ms| UNIX_EPOCH + Duration::from_millis(ms)),
                timeout: r.timeout.map(Duration::from_secs),
                shared: r.shared,
                deep: r.deep,
            };
            if live(&lock, now) {
                locks.push(lock);
            }
        }
        Ok(Locks(Arc::new(Inner { file, locks: Mutex::new(locks) })))
    }

    /// Whether a lock covers `key` of `bucket`: an S3 write there is refused.
    pub fn locked(&self, bucket: &str, key: &str) -> bool {
        let path = format!("/{bucket}/{key}");
        let now = SystemTime::now();
        self.held().iter().any(|l| live(l, now) && covers(l, path.as_bytes(), false))
    }

    /// The locks still live; the others are dropped.
    fn held(&self) -> MutexGuard<'_, Vec<DavLock>> {
        let mut locks = self.0.locks.lock().unwrap_or_else(|e| e.into_inner());
        let now = SystemTime::now();
        locks.retain(|l| live(l, now));
        locks
    }

    /// Writes `locks` to the file: a temporary file renamed over it, so that
    /// a crash leaves the old or the new list, never half of one. A failure
    /// is logged; the locks hold in memory until the server stops.
    fn save(&self, locks: &[DavLock]) {
        if let Err(e) = self.write(locks) {
            tracing::error!(file = %self.0.file.display(), error = %e, "cannot keep the WebDAV locks");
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
        let dir = self.0.file.parent().unwrap_or(Path::new("."));
        fs::create_dir_all(dir)?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
        serde_json::to_writer(&mut tmp, &records)?;
        tmp.as_file().sync_all()?;
        tmp.persist(&self.0.file).map_err(|e| e.error)?;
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
            timeout_at: timeout.map(|d| SystemTime::now() + d),
            timeout,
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
        l.timeout = timeout;
        l.timeout_at = timeout.map(|d| SystemTime::now() + d);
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
}
