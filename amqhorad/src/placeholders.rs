//! The empty file a WebDAV client makes before it sends the content. Finder
//! (and Windows' WebDAV redirector) copy a file in two PUTs: the first
//! makes it empty, the second, milliseconds to seconds later, writes the
//! content. Kept as they come, every file copied this way would begin with
//! an empty version 1, and a revert to version 1 would empty it.
//!
//! So the server notes, in memory and per account, each new file that a
//! WebDAV PUT made empty. When the same account's next WebDAV write of
//! content to that file comes within [`Placeholders::window`], and the empty
//! version is still the file's only one (no comment, no author, not signed),
//! the new version is written as usual and the empty one then goes to the
//! version trash, where it can be restored. A file emptied on purpose
//! later, a write from another account, a write after the window and any
//! S3 or SQL write keep every version. A restart forgets the notes; an
//! empty version then simply stays.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use amqhora::Id;

use crate::objects::ObjectInfo;
use crate::store::Bucket;

/// The most notes held at once; past it, new files are not noted.
const MAX_NOTES: usize = 10_000;

/// The account (access key, `""` without keys), the bucket and the file.
type Key = (String, String, Id);

/// The empty versions WebDAV PUTs made, by account, bucket and file.
pub struct Placeholders {
    window: Duration,
    notes: Mutex<HashMap<Key, (Id, Instant)>>,
}

impl Placeholders {
    /// Notes kept for `window`; a zero `window` notes nothing, so every
    /// empty version stays.
    pub fn new(window: Duration) -> Placeholders {
        Placeholders { window, notes: Mutex::new(HashMap::new()) }
    }

    fn notes(&self) -> std::sync::MutexGuard<'_, HashMap<Key, (Id, Instant)>> {
        self.notes.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Notes that a PUT of `owner` made `file` in `b` with the one empty
    /// version `version`.
    fn note(&self, owner: &str, b: &Bucket, file: Id, version: Id) {
        if self.window.is_zero() {
            return;
        }
        let now = Instant::now();
        let mut notes = self.notes();
        notes.retain(|_, (_, at)| now.duration_since(*at) < self.window);
        if notes.len() < MAX_NOTES {
            notes.insert((owner.to_string(), b.name.clone(), file), (version, now));
        }
    }

    /// The empty version noted for `file`, if it was noted for `owner`
    /// within the window.
    fn noted(&self, owner: &str, b: &Bucket, file: Id) -> Option<Id> {
        let key = (owner.to_string(), b.name.clone(), file);
        let notes = self.notes();
        notes.get(&key).filter(|(_, at)| at.elapsed() < self.window).map(|(v, _)| *v)
    }

    fn forget(&self, owner: &str, b: &Bucket, file: Id) {
        self.notes().remove(&(owner.to_string(), b.name.clone(), file));
    }

    /// What a PUT of `owner` to `file` (`None`: a new file) must do once its
    /// version is written: the empty version to move to the trash, if it
    /// is still the file's only one. The caller holds the key.
    pub fn before(&self, owner: &str, b: &Bucket, file: Option<Id>) -> Option<(Id, Id)> {
        let file = file?;
        let version = self.noted(owner, b, file)?;
        only_empty(b, file, version).then_some((file, version))
    }

    /// After a PUT of `owner` wrote `info`: moves the empty version that
    /// [`Placeholders::before`] found to the trash, or notes a new file
    /// that the PUT made empty (`created`). A failure here leaves the empty
    /// version where it is and the upload succeeds; it is logged.
    pub fn after(&self, owner: &str, b: &Bucket, created: bool, found: Option<(Id, Id)>, info: &ObjectInfo) {
        let Some(version) = info.version else { return };
        if created {
            if info.size == 0 && only_empty(b, info.node, version) {
                self.note(owner, b, info.node, version);
            }
            return;
        }
        let Some((file, empty)) = found else { return };
        self.forget(owner, b, file);
        // a second empty PUT replaces nothing
        if info.node != file || version == empty || info.size == 0 {
            return;
        }
        match b.container.trash().delete_version(file, empty) {
            Ok(()) => {
                tracing::debug!(bucket = %b.name, %file, version = %empty, "the empty first version went to the trash")
            }
            Err(e) => {
                tracing::warn!(bucket = %b.name, %file, version = %empty, error = %e, "the empty first version stays")
            }
        }
    }
}

/// Whether `version` is the only version of `file`, its current one, empty,
/// without comment or author, outside the trash and not signed.
fn only_empty(b: &Bucket, file: Id, version: Id) -> bool {
    let view = b.reader();
    let c = view.container;
    let Ok(node) = c.node(file) else { return false };
    let Ok(versions) = c.versions(file) else { return false };
    let [v] = versions.as_slice() else { return false };
    node.head == Some(version)
        && v.id == version
        && v.size == 0
        && v.comment.is_none()
        && v.created_by.is_none()
        && !v.is_deleted()
        && c.signatures().of_version(version).is_ok_and(|s| s.is_empty())
}
