//! Listing objects as S3 does: every key under a prefix in byte order,
//! keys grouped into common prefixes at a delimiter, and pages.

use amqhora::{Container, Id, Kind, Node};

use crate::objects::{IMPLICIT, ObjectError, ObjectInfo, folder_info, info};
use crate::store::Bucket;

/// A key the walk found: a file, or the marker of a folder (`dir/`).
struct Found {
    key: String,
    node: Node,
}

/// One entry of a listing.
#[derive(Debug)]
pub enum Entry {
    Object(String, ObjectInfo),
    Prefix(String),
}

impl Entry {
    pub fn key(&self) -> &str {
        match self {
            Entry::Object(k, _) | Entry::Prefix(k) => k,
        }
    }
}

/// What to list.
#[derive(Debug, Default)]
pub struct Query<'a> {
    pub prefix: &'a str,
    pub delimiter: Option<&'a str>,
    /// List only what sorts after this: a key or a common prefix.
    pub after: Option<&'a str>,
    pub max: usize,
}

/// A page of a listing; `truncated` if more follows.
#[derive(Debug)]
pub struct Page {
    pub entries: Vec<Entry>,
    pub truncated: bool,
}

/// Lists the bucket.
pub fn list(b: &Bucket, q: &Query<'_>) -> Result<Page, ObjectError> {
    let view = b.reader();
    let c = view.container;
    let mut found = Vec::new();
    let dir = match q.prefix.rfind('/') {
        Some(i) => &q.prefix[..i],
        None => "",
    };
    let start = if dir.is_empty() { Some(c.node(Id::ROOT)?) } else { crate::objects::find_folder(c, dir)? };
    if let Some(start) = start {
        let prune = q.delimiter == Some("/");
        let base = if dir.is_empty() { String::new() } else { format!("{dir}/") };
        if !base.is_empty() && base.starts_with(q.prefix) && c.node_properties().get(start.id, IMPLICIT)?.is_none() {
            found.push(Found { key: base.clone(), node: start.clone() });
        }
        walk(c, &start, &base, q.prefix, prune, &mut found)?;
    }
    found.sort_by(|a, b| a.key.cmp(&b.key));
    // group at the delimiter, then skip what came before
    let mut items: Vec<(String, Option<Node>)> = Vec::new();
    for f in found {
        let rest = &f.key[q.prefix.len()..];
        let group = q.delimiter.filter(|d| !d.is_empty()).and_then(|d| rest.find(d).map(|i| i + d.len()));
        match group {
            Some(end) => {
                let p = format!("{}{}", q.prefix, &rest[..end]);
                if items.last().map(|(k, n)| n.is_some() || *k != p).unwrap_or(true) {
                    items.push((p, None));
                }
            }
            None => items.push((f.key, Some(f.node))),
        }
    }
    let mut entries = Vec::new();
    let mut truncated = false;
    for (key, node) in items.into_iter().filter(|(k, _)| q.after.is_none_or(|a| k.as_str() > a)) {
        if entries.len() == q.max {
            truncated = true;
            break;
        }
        entries.push(match node {
            Some(n) if n.kind == Kind::File => Entry::Object(key, info(b, &n)?),
            Some(n) => Entry::Object(key, folder_info(&n)),
            None => Entry::Prefix(key),
        });
    }
    Ok(Page { entries, truncated })
}

/// Collects the keys under `folder`, whose path ends in `base` (empty or
/// ending in `/`), that may start with `prefix`. With `prune`, a folder
/// below is not entered but stands for all its keys with its marker.
fn walk(
    c: &Container,
    folder: &Node,
    base: &str,
    prefix: &str,
    prune: bool,
    out: &mut Vec<Found>,
) -> Result<(), ObjectError> {
    for child in c.children(folder.id)? {
        let Some(name) = &child.name else { continue }; // a sealed name: not reachable by key
        let path = format!("{base}{name}");
        match child.kind {
            Kind::File => {
                if path.starts_with(prefix) {
                    out.push(Found { key: path, node: child });
                }
            }
            _ => {
                let marker = format!("{path}/");
                if !(marker.starts_with(prefix) || prefix.starts_with(&marker)) {
                    continue;
                }
                if prune && marker.len() > prefix.len() {
                    out.push(Found { key: marker, node: child });
                    continue;
                }
                if marker.starts_with(prefix) && c.node_properties().get(child.id, IMPLICIT)?.is_none() {
                    out.push(Found { key: marker.clone(), node: child.clone() });
                }
                walk(c, &child, &marker, prefix, prune, out)?;
            }
        }
    }
    Ok(())
}

/// A key or prefix as `encoding-type=url` asks for it: every byte but
/// unreserved characters and `/` percent-encoded.
pub fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"-_.~/".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_encoding() {
        assert_eq!(url_encode("dir/a b+ü.txt"), "dir/a%20b%2B%C3%BC.txt");
        assert_eq!(url_encode("A-z_0.9~"), "A-z_0.9~");
    }
}
