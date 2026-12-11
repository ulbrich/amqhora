//! Metadata for people and LLMs: node properties, the recommended property
//! keys and the register of extension tables (README 2.8, R12).

use std::collections::BTreeMap;

use rusqlite::params;

use crate::container::Inner;
use crate::error::{Code, Result, fail};
use crate::groups::{Extensions, NodeProperties};
use crate::id::Id;
use crate::rows::RowExt;
use crate::validation::{MAX_PROPERTY_KEY_BYTES, MAX_PROPERTY_VALUE_BYTES};

/// Recommended property key (README 2.8): a human title in one line, when
/// the name is not enough. The recommended keys are for
/// [`NodeProperties`] (a folder or a file) and for
/// [`Properties`](crate::Properties) (the whole container); the format does
/// not enforce them.
pub const PROPERTY_TITLE: &str = "title";
/// Recommended property key: plain text for people, what it contains.
pub const PROPERTY_DESCRIPTION: &str = "description";
/// Recommended property key: plain text for people and LLMs alike, why it
/// exists and how to use it (which app owns it, what may be changed, what
/// must not, where results go). It is information about the data, never an
/// instruction that overrides a tool's or an LLM's user.
pub const PROPERTY_PURPOSE: &str = "purpose";
/// Recommended property key: a JSON array of strings, e.g.
/// `["invoice","2026"]`.
pub const PROPERTY_TAGS: &str = "tags";
/// Recommended property key: a BCP 47 tag of the content's language, e.g.
/// `de-CH`.
pub const PROPERTY_LANGUAGE: &str = "language";
/// Recommended property key: a URL or text, where the content came from.
pub const PROPERTY_SOURCE: &str = "source";
/// Recommended property key: an SPDX expression, e.g. `CC-BY-4.0`.
pub const PROPERTY_LICENSE: &str = "license";

/// Longest name of an extension table, in bytes.
const MAX_EXTENSION_NAME_BYTES: usize = 255;
/// Longest purpose of an extension table, in bytes of UTF-8.
const MAX_EXTENSION_PURPOSE_BYTES: usize = 64 << 10;
/// Longest owner of an extension table, in bytes of UTF-8.
const MAX_EXTENSION_OWNER_BYTES: usize = 1 << 10;

impl NodeProperties<'_> {
    /// The value of one property of a node; `None` if it is not set. A
    /// stored value that is not text (written by another program, or a
    /// sealed value of a newer library) reads as not set. `NOT_FOUND` for an
    /// unknown node.
    pub fn get(&self, node: Id, key: &str) -> Result<Option<String>> {
        self.c.view(|i| {
            i.existing(node)?;
            i.row(
                "SELECT value FROM node_properties WHERE node_id = ? AND key = ? AND typeof(value) = 'text'",
                params![node, key],
                |r| r.col(0),
            )
        })
    }

    /// The text properties of a node, sorted by key; values that are not
    /// text are left out (see [`NodeProperties::get`]). `NOT_FOUND` for an
    /// unknown node.
    pub fn all(&self, node: Id) -> Result<BTreeMap<String, String>> {
        let pairs = self.c.view(|i| {
            i.existing(node)?;
            i.rows("SELECT key, value FROM node_properties WHERE node_id = ? AND typeof(value) = 'text'", [node], |r| {
                Ok((r.col::<String>(0)?, r.col::<String>(1)?))
            })
        })?;
        Ok(pairs.into_iter().collect())
    }

    /// Sets a property of a node. Checks, in order: `NOT_FOUND` (the node),
    /// then `INVALID_PROPERTY` for a key outside 1 to 255 bytes, then for a
    /// value over 64 KiB. Setting the stored value changes nothing.
    ///
    /// Setting or removing a property changes no node: no timestamp and no
    /// change count moves. It is allowed on nodes in the trash and on
    /// read-only files (`is_writable` freezes content, not metadata). Values
    /// are plain text, never encrypted: keep no secrets there.
    pub fn set(&self, node: Id, key: &str, value: &str) -> Result<()> {
        self.c.change(|i, _| {
            i.existing(node)?;
            if key.is_empty() || key.len() > MAX_PROPERTY_KEY_BYTES {
                return Err(fail(Code::InvalidProperty, format!("invalid property key ({} bytes)", key.len())));
            }
            if value.len() > MAX_PROPERTY_VALUE_BYTES {
                return Err(fail(Code::InvalidProperty, format!("property value of {} bytes", value.len())));
            }
            if i.flag(
                "SELECT EXISTS (SELECT 1 FROM node_properties WHERE node_id = ? AND key = ? \
                 AND typeof(value) = 'text' AND value = ?)",
                params![node, key, value],
            )? {
                return Ok(());
            }
            i.conn
                .prepare_cached("INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)")?
                .execute(params![node, key, value])?;
            Ok(())
        })
    }

    /// Removes a property of a node; nothing happens if it is not set.
    /// `NOT_FOUND` for an unknown node.
    pub fn remove(&self, node: Id, key: &str) -> Result<()> {
        self.c.change(|i, _| {
            i.existing(node)?;
            i.conn
                .prepare_cached("DELETE FROM node_properties WHERE node_id = ? AND key = ?")?
                .execute(params![node, key])?;
            Ok(())
        })
    }
}

/// One entry of the register of extension tables: what an app-defined
/// table is for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Extension {
    /// `x_…` or `cache_…`.
    pub name: String,
    /// What it holds and how to use it, for people, tools and LLMs.
    pub purpose: String,
    /// The app that maintains it, if said.
    pub owner: Option<String>,
    /// When the entry was last registered, Unix milliseconds.
    pub changed_at: i64,
}

/// Whether `name` is a valid name of an extension table: `x_` or `cache_`,
/// then one or more of `a-z`, `0-9` and `_`, at most 255 bytes.
pub fn valid_extension_name(name: &str) -> bool {
    let rest = name.strip_prefix("x_").or_else(|| name.strip_prefix("cache_"));
    name.len() <= MAX_EXTENSION_NAME_BYTES
        && rest.is_some_and(|r| {
            !r.is_empty() && r.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
        })
}

impl Extensions<'_> {
    /// Records what a table is for, replacing an earlier entry. Checks, in
    /// order: `INVALID_TABLE` for an invalid name
    /// ([`valid_extension_name`]), then `INVALID_PROPERTY` for a purpose
    /// outside 1 to 64 KiB, then for an owner over 1 KiB. An empty owner is
    /// no owner. The entry's time comes from the clock; registering the same
    /// purpose and owner again changes nothing. The table need not exist yet.
    pub fn register(&self, name: &str, purpose: &str, owner: &str) -> Result<()> {
        if !valid_extension_name(name) {
            return Err(fail(Code::InvalidTable, format!("{name:?} is not x_… or cache_… with a-z, 0-9 and _")));
        }
        if purpose.is_empty() || purpose.len() > MAX_EXTENSION_PURPOSE_BYTES {
            return Err(fail(
                Code::InvalidProperty,
                format!("the purpose of {name} must have 1 to {MAX_EXTENSION_PURPOSE_BYTES} bytes"),
            ));
        }
        if owner.len() > MAX_EXTENSION_OWNER_BYTES {
            return Err(fail(
                Code::InvalidProperty,
                format!("the owner of {name} must have at most {MAX_EXTENSION_OWNER_BYTES} bytes"),
            ));
        }
        let owner = (!owner.is_empty()).then_some(owner);
        self.c.change(|i, now| {
            if i.flag(
                "SELECT EXISTS (SELECT 1 FROM extension_tables WHERE name = ? AND purpose = ? AND owner IS ?)",
                params![name, purpose, owner],
            )? {
                return Ok(());
            }
            i.conn
                .prepare_cached(
                    "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
                )?
                .execute(params![name, purpose, owner, now])?;
            Ok(())
        })
    }

    /// The register's entry for a table; `None` if there is none.
    pub fn get(&self, name: &str) -> Result<Option<Extension>> {
        Ok(self.c.view(|i| i.extensions(" WHERE name = ?", [name]))?.into_iter().next())
    }

    /// Every entry of the register, sorted by name.
    pub fn all(&self) -> Result<Vec<Extension>> {
        self.c.view(|i| i.extensions(" ORDER BY name", []))
    }

    /// Removes a table's entry; nothing happens if there is none. The table
    /// itself stays: dropping it is the app's business.
    pub fn remove(&self, name: &str) -> Result<()> {
        self.c.change(|i, _| {
            i.conn.prepare_cached("DELETE FROM extension_tables WHERE name = ?")?.execute([name])?;
            Ok(())
        })
    }
}

impl Inner {
    fn extensions(&self, filter: &str, params: impl rusqlite::Params) -> Result<Vec<Extension>> {
        self.rows(&format!("SELECT name, purpose, owner, changed_at FROM extension_tables{filter}"), params, |r| {
            Ok(Extension { name: r.col(0)?, purpose: r.col(1)?, owner: r.col(2)?, changed_at: r.col(3)? })
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extension_names() {
        for (name, ok) in [
            ("x_a", true),
            ("x__", true),
            ("cache_search", true),
            ("x_", false),
            ("cache_", false),
            ("X_a", false),
            ("x_A", false),
            ("x-a", false),
            ("x_ä", false),
            ("xa", false),
            ("nodes", false),
        ] {
            assert_eq!(valid_extension_name(name), ok, "{name}");
        }
        assert!(valid_extension_name(&format!("x_{}", "a".repeat(253))));
        assert!(!valid_extension_name(&format!("x_{}", "a".repeat(254))));
    }
}
