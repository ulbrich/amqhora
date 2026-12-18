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
    let markers = Markers {
        prefix: q.prefix,
        delimiter: q.delimiter,
        key_marker: q.after,
        id_marker: None,
        max: q.max,
        skip_prefix_of_marker: true,
    };
    let page = page_by_key(found, |f| f.key.as_str(), |_| String::new(), &markers);
    let mut entries = Vec::with_capacity(page.items.len());
    for item in page.items {
        entries.push(match item {
            Item::Entry(Found { key, node }) if node.kind == Kind::File => Entry::Object(key, info(b, &node)?),
            Item::Entry(Found { key, node }) => Entry::Object(key, folder_info(&node)),
            Item::Prefix(p) => Entry::Prefix(p),
        });
    }
    Ok(Page { entries, truncated: page.truncated })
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

/// One item of a page of entries that each have a key and an ID, such as
/// versions or multipart uploads.
#[derive(Debug, PartialEq, Eq)]
pub enum Item<T> {
    Entry(T),
    Prefix(String),
}

/// A page of [`Item`]s, and where the next one starts if more follow.
#[derive(Debug, PartialEq, Eq)]
pub struct Paged<T> {
    pub items: Vec<Item<T>>,
    pub truncated: bool,
    /// The key marker of the next page: the last entry's key, or the last
    /// common prefix.
    pub next_key: Option<String>,
    /// The ID marker of the next page: the last entry's ID; `None` after a
    /// common prefix.
    pub next_id: Option<String>,
}

/// Where a listing with key and ID markers starts, and how it groups.
#[derive(Debug, Default)]
pub struct Markers<'a> {
    pub prefix: &'a str,
    pub delimiter: Option<&'a str>,
    /// Start after this key: after all of its entries, or with `id_marker`
    /// after that entry of it. A common prefix skips every key below it.
    pub key_marker: Option<&'a str>,
    pub id_marker: Option<&'a str>,
    pub max: usize,
    /// Whether a common prefix that sorts before the key marker is left out
    /// even when keys after the marker roll into it: ListObjects compares
    /// the prefix itself with its marker, while versions and uploads list
    /// it again.
    pub skip_prefix_of_marker: bool,
}

/// Pages `entries`, in key order with each key's entries in listing order,
/// as S3 pages objects, versions and uploads: after the markers, keys outside the
/// prefix left out, keys with the delimiter after the prefix rolled into
/// one common prefix each, which counts once toward `max`.
pub fn page_by_key<T>(
    entries: Vec<T>,
    key: impl Fn(&T) -> &str,
    id: impl Fn(&T) -> String,
    m: &Markers<'_>,
) -> Paged<T> {
    let rolled = |k: &str| -> Option<String> {
        let d = m.delimiter.filter(|d| !d.is_empty())?;
        let rest = k.strip_prefix(m.prefix)?;
        rest.find(d).map(|i| format!("{}{}", m.prefix, &rest[..i + d.len()]))
    };
    // with an ID marker, entries of the marker's key wait until it passed
    let mut waiting = m.key_marker.is_some() && m.id_marker.is_some();
    let mut out = Paged { items: Vec::new(), truncated: false, next_key: None, next_id: None };
    let mut last_prefix: Option<String> = m.key_marker.filter(|k| rolled(k).as_deref() == Some(*k)).map(String::from);
    for e in entries {
        let k = key(&e);
        if !k.starts_with(m.prefix) {
            continue;
        }
        if let Some(marker) = m.key_marker {
            if k < marker {
                continue;
            }
            if k == marker {
                match m.id_marker {
                    None => continue,
                    Some(want) if waiting => {
                        if id(&e) == want {
                            waiting = false;
                        }
                        continue;
                    }
                    Some(_) => {}
                }
            }
        }
        let item = match rolled(k) {
            Some(p) if last_prefix.as_deref() == Some(p.as_str()) => continue,
            Some(p) if m.skip_prefix_of_marker && m.key_marker.is_some_and(|marker| p.as_str() < marker) => continue,
            Some(p) => Item::Prefix(p),
            None => Item::Entry(e),
        };
        if out.items.len() == m.max {
            out.truncated = true;
            break;
        }
        match &item {
            Item::Prefix(p) => {
                last_prefix = Some(p.clone());
                out.next_key = Some(p.clone());
                out.next_id = None;
            }
            Item::Entry(e) => {
                out.next_key = Some(key(e).to_string());
                out.next_id = Some(id(e));
            }
        }
        out.items.push(item);
    }
    if !out.truncated {
        out.next_key = None;
        out.next_id = None;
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

    fn keys(p: &Paged<(&str, &str)>) -> Vec<String> {
        p.items
            .iter()
            .map(|i| match i {
                Item::Entry((k, id)) => format!("{k}@{id}"),
                Item::Prefix(p) => format!("{p}*"),
            })
            .collect()
    }

    const ENTRIES: [(&str, &str); 6] = [("a", "3"), ("a", "2"), ("a", "1"), ("d/x", "1"), ("d/y", "1"), ("e", "1")];

    fn page(m: Markers<'_>) -> Paged<(&'static str, &'static str)> {
        page_by_key(ENTRIES.to_vec(), |e| e.0, |e| e.1.to_string(), &m)
    }

    #[test]
    fn pages_by_key_and_id() {
        let p = page(Markers { max: 2, ..Default::default() });
        assert_eq!(keys(&p), ["a@3", "a@2"]);
        assert!(p.truncated);
        assert_eq!((p.next_key.as_deref(), p.next_id.as_deref()), (Some("a"), Some("2")));
        let p = page(Markers { max: 2, key_marker: Some("a"), id_marker: Some("2"), ..Default::default() });
        assert_eq!(keys(&p), ["a@1", "d/x@1"]);
        let p = page(Markers { max: 9, key_marker: Some("a"), ..Default::default() });
        assert_eq!(keys(&p), ["d/x@1", "d/y@1", "e@1"]);
        assert!(!p.truncated);
        assert_eq!(p.next_key, None);
        // exactly full: not truncated
        let p = page(Markers { max: 6, ..Default::default() });
        assert!(!p.truncated);
        let p = page(Markers { max: 0, ..Default::default() });
        assert!(p.items.is_empty() && p.truncated);
    }

    #[test]
    fn rolls_keys_into_prefixes() {
        let p = page(Markers { max: 9, delimiter: Some("/"), ..Default::default() });
        assert_eq!(keys(&p), ["a@3", "a@2", "a@1", "d/*", "e@1"]);
        let p = page(Markers { max: 4, delimiter: Some("/"), ..Default::default() });
        assert_eq!(keys(&p), ["a@3", "a@2", "a@1", "d/*"]);
        assert_eq!((p.next_key.as_deref(), p.next_id.as_deref()), (Some("d/"), None));
        let p = page(Markers { max: 9, delimiter: Some("/"), key_marker: Some("d/"), ..Default::default() });
        assert_eq!(keys(&p), ["e@1"]);
        let p = page(Markers { max: 9, delimiter: Some("/"), prefix: "d/", ..Default::default() });
        assert_eq!(keys(&p), ["d/x@1", "d/y@1"]);
        // a marker inside a common prefix: versions and uploads list the
        // prefix again, objects leave it out
        let p = page(Markers { max: 9, delimiter: Some("/"), key_marker: Some("d/x"), ..Default::default() });
        assert_eq!(keys(&p), ["d/*", "e@1"]);
        let p = page(Markers {
            max: 9,
            delimiter: Some("/"),
            key_marker: Some("d/x"),
            skip_prefix_of_marker: true,
            ..Default::default()
        });
        assert_eq!(keys(&p), ["e@1"]);
    }
}
