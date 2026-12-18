//! The files macOS writes next to what Finder copies to a WebDAV volume:
//! AppleDouble files `._NAME` (extended attributes such as Finder tags,
//! the quarantine flag and the download address, rarely a resource fork),
//! `.DS_Store` (the window's view settings) and other housekeeping of a
//! volume. With [`MacosMetadata::keep`] off, WebDAV keeps them here, in
//! memory, instead of in the container: per account, for a short time
//! after each write, so that Finder reads back what it wrote. S3, SQL,
//! other programs and other accounts never see them.
//!
//! What lies where is the business of `dav.rs`: a path is held here when
//! one of its names is a housekeeping name ([`is_housekeeping`]) that is
//! not stored in the container at that place. A name stored there, from
//! before or from another program, stays a normal file or folder.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime};

use bytes::Bytes;
use dav_server::fs::FsError;

/// The names macOS writes on a volume for itself, besides `._NAME`:
/// `.DS_Store` (view settings of a folder), `.TemporaryItems` (where apps
/// save before they replace a file), `.Trashes`, `.fseventsd` and
/// `.Spotlight-V100` (the volume's trash, event log and search index),
/// `.apdisk` (the volume's description) and `Icon\r` (a folder's custom
/// icon, which itself lives in `._Icon\r`).
pub const NAMES: [&str; 7] =
    [".DS_Store", ".TemporaryItems", ".Trashes", ".fseventsd", ".Spotlight-V100", ".apdisk", "Icon\r"];

/// Whether `name` is one macOS writes for itself: `._` and anything after
/// it, or one of [`NAMES`].
pub fn is_housekeeping(name: &str) -> bool {
    name.starts_with("._") || NAMES.contains(&name)
}

/// What WebDAV does with macOS's housekeeping files.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MacosMetadata {
    /// Store them in the container like any file.
    pub keep: bool,
    /// How long one stays after its last write.
    pub window: Duration,
    /// The most files and folders an account holds at once.
    pub max_files: usize,
    /// The most bytes of content an account holds at once; a larger file
    /// is refused (507).
    pub max_bytes: u64,
}

impl Default for MacosMetadata {
    /// Discarded, after five minutes; at most 1,000 files and folders and
    /// 16 MiB per account.
    fn default() -> MacosMetadata {
        MacosMetadata { keep: false, window: Duration::from_secs(300), max_files: 1000, max_bytes: 16 << 20 }
    }
}

/// A file or folder held here, as WebDAV sees it.
#[derive(Clone, Debug)]
pub struct Item {
    /// `None` for a folder.
    pub content: Option<Bytes>,
    pub created: SystemTime,
    pub modified: SystemTime,
    /// Changes with each write: the ETag.
    pub tag: u64,
}

struct Held {
    item: Item,
    written: Instant,
}

/// Where an item is: a bucket and the path in it, without slashes at
/// either end.
type Key = (String, String);

/// What one account holds.
#[derive(Default)]
struct Space {
    items: BTreeMap<Key, Held>,
    bytes: u64,
}

/// The paths of `space` at `key` and below it.
fn subtree(space: &Space, (bucket, path): &Key) -> Vec<Key> {
    // `a.b` sorts between `a` and `a/`
    let below = format!("{path}/");
    let key = (bucket.clone(), path.clone());
    let under = space.items.range((bucket.clone(), below.clone())..).map(|(k, _)| k);
    let under = under.take_while(|(b, p)| b == bucket && p.starts_with(&below));
    space.items.contains_key(&key).then_some(key.clone()).into_iter().chain(under.cloned()).collect()
}

impl Space {
    fn remove(&mut self, key: &Key) -> bool {
        let found = self.items.contains_key(key);
        for k in subtree(self, key) {
            if let Some(h) = self.items.remove(&k) {
                self.bytes -= h.item.content.map_or(0, |c| c.len() as u64);
            }
        }
        found
    }

    /// Notes a write at `key` in it and the folders it lies in.
    fn written(&mut self, key: &Key, now: Instant) {
        let (bucket, path) = key;
        let mut p = path.as_str();
        loop {
            if let Some(h) = self.items.get_mut(&(bucket.clone(), p.to_string())) {
                h.written = now;
            }
            match p.rsplit_once('/') {
                Some((parent, _)) => p = parent,
                None => break,
            }
        }
    }

    /// Whether the folder that holds `key` is here; `top`: the container
    /// holds it, and the caller has checked that.
    fn has_parent(&self, (bucket, path): &Key, top: bool) -> bool {
        if top {
            return true;
        }
        let Some((parent, _)) = path.rsplit_once('/') else { return false };
        matches!(self.items.get(&(bucket.clone(), parent.to_string())), Some(h) if h.item.content.is_none())
    }

    /// Drops what has not been written for `window`.
    fn sweep(&mut self, window: Duration, now: Instant) {
        let old: Vec<Key> = self
            .items
            .iter()
            .filter(|(_, h)| now.duration_since(h.written) >= window)
            .map(|(k, _)| k.clone())
            .collect();
        for k in old {
            self.remove(&k);
        }
    }

    /// Drops what was written longest ago, never `key` or a folder it lies
    /// in, until the space is within its limits. Refuses (507) when it
    /// cannot get there.
    fn evict(&mut self, key: &Key, limits: &MacosMetadata) -> Result<(), FsError> {
        while self.items.len() > limits.max_files || self.bytes > limits.max_bytes {
            let (bucket, path) = key;
            let keeps = |k: &Key| {
                k.0 == *bucket && (k.1 == *path || path.strip_prefix(k.1.as_str()).is_some_and(|r| r.starts_with('/')))
            };
            let oldest = self.items.iter().filter(|(k, _)| !keeps(k)).min_by_key(|(_, h)| h.written).map(|(k, _)| k);
            match oldest.cloned() {
                Some(k) => {
                    self.remove(&k);
                }
                None => {
                    self.remove(key);
                    return Err(FsError::InsufficientStorage);
                }
            }
        }
        Ok(())
    }
}

/// The housekeeping files of every account, in memory.
pub struct Scratch {
    limits: MacosMetadata,
    inner: Mutex<Inner>,
}

#[derive(Default)]
struct Inner {
    spaces: HashMap<String, Space>,
    next_tag: u64,
    swept: Option<Instant>,
}

impl Scratch {
    pub fn new(limits: MacosMetadata) -> Scratch {
        Scratch { limits, inner: Mutex::new(Inner::default()) }
    }

    pub fn limits(&self) -> &MacosMetadata {
        &self.limits
    }

    /// The state, with what has run out dropped: the account's own items
    /// on each call, every account's once per window.
    fn space(&self, owner: &str) -> (MutexGuard<'_, Inner>, Instant) {
        let now = Instant::now();
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let window = self.limits.window;
        if inner.swept.is_none_or(|t| now.duration_since(t) >= window) {
            inner.swept = Some(now);
            for space in inner.spaces.values_mut() {
                space.sweep(window, now);
            }
            inner.spaces.retain(|_, s| !s.items.is_empty());
        } else if let Some(space) = inner.spaces.get_mut(owner) {
            space.sweep(window, now);
        }
        (inner, now)
    }

    /// The item at `bucket`/`path` of `owner`.
    pub fn get(&self, owner: &str, bucket: &str, path: &str) -> Option<Item> {
        let (inner, _) = self.space(owner);
        Some(inner.spaces.get(owner)?.items.get(&(bucket.into(), path.into()))?.item.clone())
    }

    /// The names and items of `owner` directly in the folder `path`.
    pub fn children(&self, owner: &str, bucket: &str, path: &str) -> Vec<(String, Item)> {
        let (inner, _) = self.space(owner);
        let Some(space) = inner.spaces.get(owner) else { return Vec::new() };
        let prefix = if path.is_empty() { String::new() } else { format!("{path}/") };
        space
            .items
            .range((bucket.to_string(), prefix.clone())..)
            .take_while(|((b, p), _)| b == bucket && p.starts_with(&prefix))
            .filter_map(|((_, p), h)| {
                let name = &p[prefix.len()..];
                (!name.is_empty() && !name.contains('/')).then(|| (name.to_string(), h.item.clone()))
            })
            .collect()
    }

    /// Writes the file at `bucket`/`path`, a new one or over one held:
    /// `NotFound` if its folder is missing (`top`: it is the container's,
    /// which the caller has checked), `Exists` for a folder there,
    /// `InsufficientStorage` beyond the limits.
    pub fn put_file(&self, owner: &str, bucket: &str, path: &str, top: bool, content: Bytes) -> Result<Item, FsError> {
        if content.len() as u64 > self.limits.max_bytes {
            return Err(FsError::InsufficientStorage);
        }
        self.put(owner, (bucket.into(), path.into()), top, Some(content), false)
    }

    /// Makes the folder at `bucket`/`path`, with the errors of
    /// [`Scratch::put_file`]; `Exists` also for one there.
    pub fn make_folder(&self, owner: &str, bucket: &str, path: &str, top: bool) -> Result<(), FsError> {
        self.put(owner, (bucket.into(), path.into()), top, None, true).map(|_| ())
    }

    fn put(&self, owner: &str, key: Key, top: bool, content: Option<Bytes>, new: bool) -> Result<Item, FsError> {
        let (mut inner, now) = self.space(owner);
        inner.next_tag += 1;
        let tag = inner.next_tag;
        let space = inner.spaces.entry(owner.to_string()).or_default();
        if !space.has_parent(&key, top) {
            return Err(FsError::NotFound);
        }
        let created = match space.items.get(&key) {
            Some(h) if new || h.item.content.is_none() => return Err(FsError::Exists),
            Some(h) => h.item.created,
            None => SystemTime::now(),
        };
        let item = Item { content, created, modified: SystemTime::now(), tag };
        space.remove(&key);
        space.bytes += item.content.as_ref().map_or(0, |c| c.len() as u64);
        space.items.insert(key.clone(), Held { item: item.clone(), written: now });
        space.written(&key, now);
        space.evict(&key, &self.limits)?;
        Ok(item)
    }

    /// Removes the item at `bucket`/`path` and everything below it;
    /// whether there was one.
    pub fn remove(&self, owner: &str, bucket: &str, path: &str) -> bool {
        let (mut inner, _) = self.space(owner);
        inner.spaces.get_mut(owner).is_some_and(|s| s.remove(&(bucket.into(), path.into())))
    }

    /// Moves the item at `from` with everything below it to `to`, where
    /// nothing may be (`Exists`), into a folder that must be there
    /// (`NotFound`; `top` as for [`Scratch::put_file`]). `NotFound` also
    /// without an item at `from`, `Forbidden` for a move into itself.
    pub fn rename(&self, owner: &str, from: (&str, &str), to: (&str, &str), top: bool) -> Result<(), FsError> {
        let (from, to): (Key, Key) = ((from.0.into(), from.1.into()), (to.0.into(), to.1.into()));
        let (mut inner, now) = self.space(owner);
        let space = inner.spaces.get_mut(owner).ok_or(FsError::NotFound)?;
        if !space.items.contains_key(&from) {
            return Err(FsError::NotFound);
        }
        if from.0 == to.0 && (to.1 == from.1 || to.1.starts_with(&format!("{}/", from.1))) {
            return Err(FsError::Forbidden);
        }
        if space.items.contains_key(&to) {
            return Err(FsError::Exists);
        }
        if !space.has_parent(&to, top) {
            return Err(FsError::NotFound);
        }
        Self::carry(space, &from, &to, now);
        Ok(())
    }

    /// Moves what `owner` holds below the stored folder `from` along with
    /// it to `to`, after the container moved it.
    pub fn follow(&self, owner: &str, from: (&str, &str), to: (&str, &str)) {
        let (from, to): (Key, Key) = ((from.0.into(), from.1.into()), (to.0.into(), to.1.into()));
        let (mut inner, now) = self.space(owner);
        if let Some(space) = inner.spaces.get_mut(owner) {
            Self::carry(space, &from, &to, now);
        }
    }

    fn carry(space: &mut Space, from: &Key, to: &Key, now: Instant) {
        for k in subtree(space, from) {
            if let Some(mut h) = space.items.remove(&k) {
                h.written = now;
                space.items.insert((to.0.clone(), format!("{}{}", to.1, &k.1[from.1.len()..])), h);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(max_files: usize, max_bytes: u64) -> Scratch {
        Scratch::new(MacosMetadata { keep: false, window: Duration::from_secs(60), max_files, max_bytes })
    }

    #[test]
    fn names() {
        for name in ["._a.pdf", "._", "._.", ".DS_Store", ".TemporaryItems", ".apdisk", "Icon\r"] {
            assert!(is_housekeeping(name), "{name:?}");
        }
        for name in ["_a", ".a", "a._b", ".ds_store", ".DS_Store2", "Icon", "Icon\r\n", ".Trash"] {
            assert!(!is_housekeeping(name), "{name:?}");
        }
    }

    #[test]
    fn accounts_and_buckets_apart() {
        let s = scratch(10, 100);
        s.put_file("a", "box", "._x", true, Bytes::from_static(b"1")).unwrap();
        assert!(s.get("a", "box", "._x").is_some());
        assert!(s.get("b", "box", "._x").is_none());
        assert!(s.get("a", "other", "._x").is_none());
        assert_eq!(s.children("a", "box", "").len(), 1);
        assert!(s.children("b", "box", "").is_empty());
    }

    #[test]
    fn folders() {
        let s = scratch(10, 100);
        assert_eq!(s.put_file("a", "b", ".T/x", false, Bytes::new()).unwrap_err(), FsError::NotFound);
        s.make_folder("a", "b", ".T", true).unwrap();
        assert_eq!(s.make_folder("a", "b", ".T", true).unwrap_err(), FsError::Exists);
        s.make_folder("a", "b", ".T/d", false).unwrap();
        s.put_file("a", "b", ".T/d/f", false, Bytes::from_static(b"abc")).unwrap();
        assert_eq!(s.put_file("a", "b", ".T/d", false, Bytes::new()).unwrap_err(), FsError::Exists);
        let names: Vec<String> = s.children("a", "b", ".T").into_iter().map(|(n, _)| n).collect();
        assert_eq!(names, ["d"]);
        assert_eq!(s.rename("a", ("b", ".T"), ("b", ".T/d/e"), false).unwrap_err(), FsError::Forbidden);
        // `.T.x` sorts between `.T` and `.T/d`
        s.make_folder("a", "b", ".T.x", true).unwrap();
        s.rename("a", ("b", ".T"), ("c", ".U"), true).unwrap();
        assert_eq!(s.get("a", "c", ".U/d/f").unwrap().content.unwrap(), "abc");
        assert!(s.get("a", "b", ".T/d/f").is_none());
        assert!(s.get("a", "b", ".T.x").is_some());
        assert_eq!(s.rename("a", ("b", ".T"), ("b", ".V"), true).unwrap_err(), FsError::NotFound, "gone");
        assert_eq!(s.rename("a", ("c", ".U"), ("b", ".T.x"), true).unwrap_err(), FsError::Exists);
        assert_eq!(s.rename("a", ("c", ".U"), ("b", ".T/y"), false).unwrap_err(), FsError::NotFound, "no folder");
        assert_eq!(s.rename("b", ("c", ".U"), ("c", ".V"), true).unwrap_err(), FsError::NotFound, "not b's");
        assert!(s.remove("a", "c", ".U"));
        assert!(s.get("a", "c", ".U/d/f").is_none());
        assert_eq!(s.inner.lock().unwrap().spaces["a"].bytes, 0);
    }

    // Beyond the limits, what was written longest ago goes; a file larger
    // than all an account may hold is refused.
    #[test]
    fn limits() {
        let s = scratch(3, 10);
        for name in ["._1", "._2", "._3", "._4"] {
            s.put_file("a", "b", name, true, Bytes::from_static(b"xx")).unwrap();
        }
        assert!(s.get("a", "b", "._1").is_none());
        assert!(s.get("a", "b", "._4").is_some());
        s.put_file("a", "b", "._5", true, Bytes::from_static(b"12345678")).unwrap();
        assert!(s.get("a", "b", "._2").is_none() && s.get("a", "b", "._3").is_none());
        assert!(s.get("a", "b", "._4").is_some() && s.get("a", "b", "._5").is_some());
        let big = Bytes::from(vec![0; 11]);
        assert_eq!(s.put_file("a", "b", "._6", true, big).unwrap_err(), FsError::InsufficientStorage);
        assert!(s.get("a", "b", "._6").is_none());
        // a folder's files keep it
        let s = scratch(2, 10);
        s.make_folder("a", "b", ".T", true).unwrap();
        s.put_file("a", "b", ".T/1", false, Bytes::new()).unwrap();
        s.put_file("a", "b", ".T/2", false, Bytes::new()).unwrap();
        assert!(s.get("a", "b", ".T").is_some() && s.get("a", "b", ".T/2").is_some());
        assert!(s.get("a", "b", ".T/1").is_none());
        // a file whose folders alone fill the space is refused
        let s = scratch(1, 10);
        s.make_folder("a", "b", ".T", true).unwrap();
        assert_eq!(s.put_file("a", "b", ".T/1", false, Bytes::new()).unwrap_err(), FsError::InsufficientStorage);
        assert!(s.get("a", "b", ".T").is_some() && s.get("a", "b", ".T/1").is_none());
    }

    #[test]
    fn window() {
        let s = Scratch::new(MacosMetadata { window: Duration::from_millis(50), ..MacosMetadata::default() });
        s.put_file("a", "b", "._x", true, Bytes::new()).unwrap();
        assert!(s.get("a", "b", "._x").is_some());
        std::thread::sleep(Duration::from_millis(80));
        assert!(s.get("a", "b", "._x").is_none());
        assert!(s.inner.lock().unwrap().spaces.is_empty());
    }
}
