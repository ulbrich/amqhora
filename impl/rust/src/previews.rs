//! Previews (README 2.9): images of a node that file managers and apps can
//! show without opening the app. The checks, and their order, follow
//! `spec/Amqhora/Previews.lean`.

use rusqlite::params;

use crate::container::{Container, Inner};
use crate::encryption::{CIPHER, seal_context};
use crate::error::{Code, Result, fail};
use crate::id::Id;
use crate::rows::{RowExt, blob};

/// The smallest size of a preview's longest side, in pixels.
pub const MIN_PREVIEW_PX: u32 = 16;
/// The largest size of a preview's longest side, in pixels.
pub const MAX_PREVIEW_PX: u32 = 4096;

/// An image of a node. The root's previews stand for the container.
#[derive(Clone, Debug, PartialEq, Eq)]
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

impl Container {
    /// Stores an image of a node whose longest side is `max_px` pixels (16 to
    /// 4,096), replacing the one of that size. The image must be PNG, JPEG or
    /// WebP; otherwise, or for another size, it fails with
    /// `INVALID_PREVIEW`. The app decides what gets a preview and renders it;
    /// this library never decodes images. Previews are not part of the trash
    /// or of a file's versions: a node in the trash or a read-only file can
    /// get them too. A file with sealed content gets sealed previews, which
    /// needs the container unlocked.
    pub fn set_preview(&self, node: Id, image: &[u8], max_px: u32) -> Result<()> {
        self.change(|i, now| {
            i.existing(node)?;
            if !(MIN_PREVIEW_PX..=MAX_PREVIEW_PX).contains(&max_px) {
                return Err(fail(
                    Code::InvalidPreview,
                    format!("a preview has {MIN_PREVIEW_PX} to {MAX_PREVIEW_PX} pixels, not {max_px}"),
                ));
            }
            let Some(media_type) = preview_media_type(image) else {
                return Err(fail(Code::InvalidPreview, "a preview is a PNG, JPEG or WebP image"));
            };
            let sealed = i.flag(
                "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash \
                 WHERE v.node_id = ? AND b.encryption IS NOT NULL)",
                [node],
            )?;
            if sealed {
                i.require_key()?;
            }
            for p in i.preview_rows(node)? {
                if p.max_px == max_px && p.sealed == sealed && i.preview_image(&p)? == image {
                    return Ok(());
                }
            }
            i.insert_preview(node, max_px, media_type, image, sealed, now)
        })
    }

    /// [`Container::set_preview`] for the container: the root's preview.
    pub fn set_container_preview(&self, image: &[u8], max_px: u32) -> Result<()> {
        self.set_preview(Id::ROOT, image, max_px)
    }

    /// Makes a node's previews the container's: the root's previews become
    /// copies of them (none, if the node has none). `IS_ROOT` for the root.
    /// Sealed previews stay sealed, which needs the container unlocked.
    pub fn use_as_container_preview(&self, node: Id) -> Result<()> {
        self.change(|i, now| {
            let n = i.existing(node)?;
            if n.is_root() {
                return Err(fail(Code::IsRoot, "the root's previews are the container's already"));
            }
            let theirs = i.preview_rows(node)?;
            if theirs.iter().any(|p| p.sealed) {
                i.require_key()?;
            }
            let ours = i.preview_rows(Id::ROOT)?;
            if i.same_previews(&theirs, &ours)? {
                return Ok(());
            }
            i.conn.prepare_cached("DELETE FROM previews WHERE node_id = ?")?.execute([Id::ROOT])?;
            for p in &theirs {
                let plain = i.preview_image(p)?;
                i.insert_preview(Id::ROOT, p.max_px, &p.media_type, &plain, p.sealed, now)?;
            }
            Ok(())
        })
    }

    /// The preview of a node to show at `min_px` pixels: the smallest one at
    /// least that large, else the largest there is; `None` if the node has
    /// none. A sealed one needs the container unlocked (`LOCKED`).
    pub fn preview(&self, node: Id, min_px: u32) -> Result<Option<Preview>> {
        self.view(|i| {
            let mut all = i.node_previews(node)?;
            let at = all.iter().position(|p| p.max_px >= min_px).or(all.len().checked_sub(1));
            Ok(at.map(|at| all.swap_remove(at)))
        })
    }

    /// [`Container::preview`] for the container: the root's preview.
    pub fn container_preview(&self, min_px: u32) -> Result<Option<Preview>> {
        self.preview(Id::ROOT, min_px)
    }

    /// The previews of a node, smallest first. Sealed previews need the
    /// container unlocked (`LOCKED`).
    pub fn previews(&self, node: Id) -> Result<Vec<Preview>> {
        self.view(|i| i.node_previews(node))
    }

    /// Removes every preview of a node.
    pub fn remove_previews(&self, node: Id) -> Result<()> {
        self.change(|i, _| {
            i.existing(node)?;
            i.conn.prepare_cached("DELETE FROM previews WHERE node_id = ?")?.execute([node])?;
            Ok(())
        })
    }
}

/// The associated data of a sealed preview.
pub(crate) fn preview_context(node: Id, max_px: u32) -> Vec<u8> {
    seal_context("previews.data", &[&node.0, &max_px.to_be_bytes()])
}

impl Inner {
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
        sealed: bool,
        now: i64,
    ) -> Result<()> {
        let (data, encryption) = if sealed {
            (self.seal(&preview_context(node, max_px), image)?, Some(CIPHER))
        } else {
            (image.to_vec(), None)
        };
        self.conn
            .prepare_cached(
                "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) \
                 VALUES (?, ?, ?, ?, ?, ?)",
            )?
            .execute(params![node, max_px, media_type, encryption, data, now])?;
        Ok(())
    }

    /// Seals the previews of a node that are not sealed yet.
    pub(crate) fn seal_previews(&self, node: Id) -> Result<()> {
        for p in self.preview_rows(node)? {
            if p.sealed {
                continue;
            }
            let data = self.seal(&preview_context(node, p.max_px), &p.image)?;
            self.conn
                .prepare_cached("UPDATE previews SET data = ?, encryption = ? WHERE node_id = ? AND max_px = ?")?
                .execute(params![data, CIPHER, node, p.max_px])?;
        }
        Ok(())
    }

    /// A node's previews as stored, sorted by size: sealed images sealed.
    pub(crate) fn preview_rows(&self, node: Id) -> Result<Vec<Preview>> {
        self.previews_where("WHERE node_id = ? ORDER BY max_px", [node])
    }

    /// The previews a query selects, as stored.
    pub(crate) fn previews_where(&self, filter: &str, args: impl rusqlite::Params) -> Result<Vec<Preview>> {
        let sql = format!(
            "SELECT node_id, max_px, media_type, encryption IS NOT NULL, data, created_at FROM previews {filter}"
        );
        self.rows(&sql, args, |r| {
            Ok(Preview {
                node: r.col(0)?,
                max_px: r.col(1)?,
                media_type: r.col(2)?,
                image: blob(r.get_ref(4)?)?.to_vec(),
                created_at: r.col(5)?,
                sealed: r.col(3)?,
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
