//! Previews (SPECIFICATION 2.9): images of a node that file managers and apps can
//! show without opening the app. The checks, and their order, follow
//! `spec/Amqhora/Previews.lean`.

use crate::container::Inner;
use crate::encryption::{CIPHER, DataKey, key_if, seal_context};
use crate::error::{Code, Db, Result};
use crate::groups::Previews;
use crate::id::Id;
use crate::rows::{RowExt, blob, check_preview, sealed_col};

/// The smallest size of a preview's longest side, in pixels.
pub const MIN_PREVIEW_PX: u32 = 16;
/// The largest size of a preview's longest side, in pixels.
pub const MAX_PREVIEW_PX: u32 = 4096;

/// An image of a node. The root's previews stand for the container.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct Preview {
    /// The node it shows.
    pub node: Id,
    /// The longest side in pixels, as the app said.
    pub max_px: u32,
    /// `image/png`, `image/jpeg` or `image/webp`.
    pub media_type: String,
    /// The image; while it is read from the database, sealed if `sealed`.
    pub image: Vec<u8>,
    /// Unix milliseconds, UTC.
    pub created_at: i64,
    /// Stored encrypted, as every preview of a file with sealed content.
    pub sealed: bool,
}

/// The media type of an image from its magic number: `image/png`,
/// `image/jpeg` or `image/webp`, or `None` for anything else. Images are
/// never decoded.
pub fn preview_media_type(image: &[u8]) -> Option<&'static str> {
    if image.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("image/png")
    } else if image.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("image/jpeg")
    } else if image.len() >= 12 && image.starts_with(b"RIFF") && &image[8..12] == b"WEBP" {
        Some("image/webp")
    } else {
        None
    }
}

impl Previews<'_> {
    /// Stores an image of a node whose longest side is `max_px` pixels (16 to
    /// 4,096), replacing the one of that size. The image must be PNG, JPEG or
    /// WebP; otherwise, or for another size, it fails with
    /// `INVALID_PREVIEW`. The app decides what gets a preview and renders it;
    /// this library never decodes images. Previews are not part of the trash
    /// or of a file's versions: a node in the trash or a read-only file can
    /// get them too. A file with sealed content gets sealed previews, which
    /// needs the container unlocked.
    pub fn set(&self, node: Id, image: &[u8], max_px: u32) -> Result<()> {
        self.c.change(|i, now| {
            let Some((media_type, key)) = i.check_set_preview(node, image, max_px)? else {
                return Ok(());
            };
            i.insert_preview(node, max_px, media_type, image, key, now)
        })
    }

    /// The preview of a node to show at `min_px` pixels: the smallest one at
    /// least that large, else the largest there is; `None` if the node has
    /// none. A sealed one needs the container unlocked (`LOCKED`).
    pub fn get(&self, node: Id, min_px: u32) -> Result<Option<Preview>> {
        self.c.view(|i| {
            let mut all = i.node_previews(node)?;
            let at = all.iter().position(|p| p.max_px >= min_px).or(all.len().checked_sub(1));
            Ok(at.map(|at| all.swap_remove(at)))
        })
    }

    /// The previews of a node, smallest first. Sealed previews need the
    /// container unlocked (`LOCKED`).
    pub fn all(&self, node: Id) -> Result<Vec<Preview>> {
        self.c.view(|i| i.node_previews(node))
    }

    /// Removes every preview of a node.
    pub fn remove(&self, node: Id) -> Result<()> {
        self.c.change(|i, _| {
            i.check_remove_previews(node)?;
            i.conn.prepare_cached("DELETE FROM previews WHERE node_id = ?").db()?.execute([node.sql()]).db()?;
            Ok(())
        })
    }

    /// [`Previews::set`] for the container: the root's preview.
    pub fn set_container(&self, image: &[u8], max_px: u32) -> Result<()> {
        self.set(Id::ROOT, image, max_px)
    }

    /// [`Previews::get`] for the container: the root's preview.
    pub fn container(&self, min_px: u32) -> Result<Option<Preview>> {
        self.get(Id::ROOT, min_px)
    }

    /// Makes a node's previews the container's: the root's previews become
    /// copies of them (none, if the node has none). `IS_ROOT` for the root.
    /// Sealed previews stay sealed, which needs the container unlocked.
    pub fn use_as_container(&self, node: Id) -> Result<()> {
        self.c.change(|i, now| {
            let Some((theirs, key)) = i.check_use_as_container(node)? else {
                return Ok(());
            };
            i.conn.prepare_cached("DELETE FROM previews WHERE node_id = ?").db()?.execute([Id::ROOT.sql()]).db()?;
            for (p, plain) in &theirs {
                i.insert_preview(Id::ROOT, p.max_px, &p.media_type, plain, key_if(key, p.sealed)?, now)?;
            }
            Ok(())
        })
    }
}

/// The associated data of a sealed preview.
pub(crate) fn preview_context(node: Id, max_px: u32) -> Vec<u8> {
    seal_context("previews.data", &[&node.0, &max_px.to_be_bytes()])
}

impl Inner {
    /// The checks of [`Previews::set`], in the order of SPECIFICATION 3.3,
    /// `set_preview`; returns the media type and, if the preview is sealed,
    /// the data key; or `None` if the node has that preview already.
    fn check_set_preview(
        &self,
        node: Id,
        image: &[u8],
        max_px: u32,
    ) -> Result<Option<(&'static str, Option<&DataKey>)>> {
        need!(self.find(node)?, Code::NotFound, @node, "no node {node}");
        let px = MIN_PREVIEW_PX..=MAX_PREVIEW_PX;
        ensure!(
            px.contains(&max_px),
            Code::InvalidPreview,
            "a preview has {MIN_PREVIEW_PX} to {MAX_PREVIEW_PX} pixels, not {max_px}"
        );
        let media_type =
            need!(preview_media_type(image), Code::InvalidPreview, "a preview is a PNG, JPEG or WebP image");
        let sealed = self.flag(
            "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash \
             WHERE v.node_id = ? AND b.encryption IS NOT NULL)",
            [node.sql()],
        )?;
        let key = if sealed { Some(self.require_key()?) } else { None }; // NOT_ENCRYPTED, LOCKED
        for p in self.preview_rows(node)? {
            if p.max_px == max_px && p.sealed == sealed && self.preview_image(&p)? == image {
                return Ok(None);
            }
        }
        Ok(Some((media_type, key)))
    }

    /// The checks of [`Previews::remove`], in the order of SPECIFICATION
    /// 3.3, `remove_previews`.
    fn check_remove_previews(&self, node: Id) -> Result<()> {
        need!(self.find(node)?, Code::NotFound, @node, "no node {node}");
        Ok(())
    }

    /// The checks of [`Previews::use_as_container`], in the order of
    /// SPECIFICATION 3.3, `use_as_container_preview`; returns the node's
    /// previews with their plain images and the data key if one is sealed,
    /// or `None` if the root has the same.
    #[allow(clippy::type_complexity)]
    fn check_use_as_container(&self, node: Id) -> Result<Option<(Vec<(Preview, Vec<u8>)>, Option<&DataKey>)>> {
        let n = need!(self.find(node)?, Code::NotFound, @node, "no node {node}");
        ensure!(!n.is_root(), Code::IsRoot, @node, "the root's previews are the container's already");
        let theirs = self.preview_rows(node)?;
        let key = if theirs.iter().any(|p| p.sealed) {
            Some(self.require_key()?) // NOT_ENCRYPTED, LOCKED
        } else {
            None
        };
        let ours = self.preview_rows(Id::ROOT)?;
        if self.same_previews(&theirs, &ours)? {
            return Ok(None);
        }
        let mut opened = Vec::with_capacity(theirs.len());
        for p in theirs {
            let plain = self.preview_image(&p)?;
            opened.push((p, plain));
        }
        Ok(Some((opened, key)))
    }

    /// The previews of an existing node with their images opened.
    fn node_previews(&self, node: Id) -> Result<Vec<Preview>> {
        self.existing(node)?;
        let mut found = self.preview_rows(node)?;
        for p in &mut found {
            p.image = self.preview_image(p)?;
        }
        Ok(found)
    }

    /// Whether two nodes' previews have the same images at the same sizes,
    /// sealed alike; both are sorted by size.
    fn same_previews(&self, a: &[Preview], b: &[Preview]) -> Result<bool> {
        if a.len() != b.len() {
            return Ok(false);
        }
        for (x, y) in a.iter().zip(b) {
            if x.max_px != y.max_px || x.sealed != y.sealed || self.preview_image(x)? != self.preview_image(y)? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// The image of a preview row: opened if sealed.
    pub(crate) fn preview_image(&self, p: &Preview) -> Result<Vec<u8>> {
        if !p.sealed {
            return Ok(p.image.clone());
        }
        self.open(&preview_context(p.node, p.max_px), &p.image)
    }

    pub(crate) fn insert_preview(
        &self,
        node: Id,
        max_px: u32,
        media_type: &str,
        image: &[u8],
        key: Option<&DataKey>,
        now: i64,
    ) -> Result<()> {
        let (data, encryption) = match key {
            Some(key) => (self.seal_for(key, &preview_context(node, max_px), image)?, Some(CIPHER)),
            None => (image.to_vec(), None),
        };
        self.conn
            .prepare_cached(
                "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) \
                 VALUES (?, ?, ?, ?, ?, ?)",
            )
            .db()?
            .execute(params![node, max_px, media_type, encryption, data, now])
            .db()?;
        Ok(())
    }

    /// Seals the previews of a node that are not sealed yet with `key`.
    ///
    /// It runs in the apply step of an operation and cannot fail with
    /// `CORRUPT`: `previews` is `STRICT` with `data BLOB NOT NULL`, so every
    /// image reads as bytes (the schema check and `quick_check` on open
    /// made sure of the table), and a plain image is sealed as it is, never
    /// opened or parsed. Only SQLite and the random source can fail.
    pub(crate) fn seal_previews(&self, node: Id, key: &DataKey) -> Result<()> {
        for p in self.preview_rows(node)? {
            if p.sealed {
                continue;
            }
            let data = self.seal_for(key, &preview_context(node, p.max_px), &p.image)?;
            self.conn
                .prepare_cached("UPDATE previews SET data = ?, encryption = ? WHERE node_id = ? AND max_px = ?")
                .db()?
                .execute(params![data, CIPHER, node, p.max_px])
                .db()?;
        }
        Ok(())
    }

    /// A node's previews as stored, sorted by size: sealed images sealed.
    pub(crate) fn preview_rows(&self, node: Id) -> Result<Vec<Preview>> {
        self.previews_where("WHERE node_id = ? ORDER BY max_px", [node.sql()])
    }

    /// The previews a query selects, as stored.
    pub(crate) fn previews_where(&self, filter: &str, args: impl rusqlite::Params) -> Result<Vec<Preview>> {
        let sql = format!("SELECT node_id, max_px, media_type, encryption, data, created_at FROM previews {filter}");
        self.rows(&sql, args, |r| {
            let media_type: String = r.col(2)?;
            check_preview(r.col(1)?, &media_type)?;
            Ok(Preview {
                node: r.col(0)?,
                max_px: r.col(1)?,
                media_type,
                image: blob(r.get_ref(4).db()?)?.to_vec(),
                created_at: r.col(5)?,
                sealed: sealed_col(r, 3)?,
            })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_types_from_magic_numbers() {
        assert_eq!(preview_media_type(b"\x89PNG\r\n\x1a\nrest"), Some("image/png"));
        assert_eq!(preview_media_type(&[0xFF, 0xD8, 0xFF, 0xE0]), Some("image/jpeg"));
        assert_eq!(preview_media_type(b"RIFF\0\0\0\0WEBPVP8 "), Some("image/webp"));
        assert_eq!(preview_media_type(b"RIFF\0\0\0\0WEB"), None);
        assert_eq!(preview_media_type(b"GIF89a"), None);
        assert_eq!(preview_media_type(b""), None);
    }
}
