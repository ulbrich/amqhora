//! WebDAV dead properties: the properties a client sets with PROPPATCH,
//! kept as node properties of the container (SPECIFICATION 2.8).
//!
//! The key is [`PREFIX`] and the property's name in Clark notation:
//! `amqhorad.dav.{namespace}name`, with `{}` for a property without a
//! namespace, e.g. `amqhorad.dav.{http://example.com/ns}author`. The value
//! is the property's XML content as text: `Ada` for
//! `<x:author>Ada</x:author>`, and elements as XML, each with the namespace
//! declarations it needs. A value that is not well-formed XML content
//! (written by another program) reads as text. Keys and values keep the
//! format's limits ([`MAX_KEY_BYTES`], [`MAX_VALUE_BYTES`]).
//!
//! Node properties are not encrypted, so an encrypted bucket keeps no dead
//! properties: it refuses PROPPATCH and shows none.

use std::collections::{BTreeMap, BTreeSet};

use amqhora::Id;
use dav_server::fs::{DavProp, FsError, FsResult};
use xmltree::{Element, EmitterConfig, XMLNode};

use crate::store::Bucket;

/// The prefix of every key that holds a dead property.
pub const PREFIX: &str = "amqhorad.dav.";

/// The longest key of a property, in bytes (SPECIFICATION 2.8).
pub const MAX_KEY_BYTES: usize = 255;

/// The longest value of a property, in bytes (SPECIFICATION 2.8).
pub const MAX_VALUE_BYTES: usize = 64 << 10;

/// The prefix the namespace of a property gets when it is read back.
const NS_PREFIX: &str = "p";

/// The key of the property `name` in `namespace` (`None` or empty: none).
pub fn key(namespace: Option<&str>, name: &str) -> String {
    format!("{PREFIX}{{{}}}{name}", namespace.unwrap_or(""))
}

/// The namespace (empty for none) and name of a dead property's key;
/// `None` for any other key. A name holds no `}`, a namespace may.
pub fn parse_key(key: &str) -> Option<(&str, &str)> {
    let rest = key.strip_prefix(PREFIX)?.strip_prefix('{')?;
    let (namespace, name) = rest.rsplit_once('}')?;
    (!name.is_empty()).then_some((namespace, name))
}

fn escape(text: &str, quotes: bool) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' if quotes => out.push_str("&quot;"),
            c => out.push(c),
        }
    }
    out
}

/// The first element of `xml`, if it is well-formed.
fn parse(xml: &[u8]) -> Option<Element> {
    Element::parse_all(xml).ok()?.into_iter().find_map(|n| match n {
        XMLNode::Element(e) => Some(e),
        _ => None,
    })
}

/// Keeps in `e` and below only the namespace declarations that their
/// names use, so that an element written on its own declares what it
/// needs and nothing of the request around it. Returns the prefixes used
/// (`""` for the default namespace).
fn prune(e: &mut Element) -> BTreeSet<String> {
    let mut used = BTreeSet::from([e.prefix.clone().unwrap_or_default()]);
    for child in &mut e.children {
        if let XMLNode::Element(c) = child {
            used.extend(prune(c));
        }
    }
    if let Some(ns) = &mut e.namespaces {
        ns.0.retain(|prefix, _| used.contains(prefix));
    }
    used
}

/// The content of a property's element, given as XML (as dav-server hands
/// it over): its text escaped, its elements with the namespace declarations
/// they use. Comments and processing instructions are left out.
pub fn content(xml: &[u8]) -> Option<String> {
    let mut elem = parse(xml)?;
    for child in &mut elem.children {
        if let XMLNode::Element(c) = child {
            prune(c);
        }
    }
    let mut out = String::new();
    for child in &elem.children {
        match child {
            XMLNode::Text(t) => out.push_str(&escape(t, false)),
            XMLNode::CData(t) => {
                out.push_str("<![CDATA[");
                out.push_str(t);
                out.push_str("]]>");
            }
            XMLNode::Element(e) => {
                let mut buf = Vec::new();
                e.write_with_config(&mut buf, EmitterConfig::new().write_document_declaration(false)).ok()?;
                out.push_str(std::str::from_utf8(&buf).ok()?);
            }
            XMLNode::Comment(_) | XMLNode::ProcessingInstruction(..) => {}
        }
    }
    Some(out)
}

/// The XML of the property `name` in `namespace` with the stored `value`;
/// a value that is not well-formed content reads as text. `None` if not
/// even that is XML (a name that is no XML name).
fn element(namespace: &str, name: &str, value: &str) -> Option<Vec<u8>> {
    let wrap = |content: &str| {
        if namespace.is_empty() {
            format!("<{name}>{content}</{name}>")
        } else {
            let ns = escape(namespace, true);
            format!("<{NS_PREFIX}:{name} xmlns:{NS_PREFIX}=\"{ns}\">{content}</{NS_PREFIX}:{name}>")
        }
    };
    [wrap(value), wrap(&escape(value, false))]
        .into_iter()
        .find(|xml| parse(xml.as_bytes()).is_some())
        .map(String::into_bytes)
}

/// A property as dav-server takes it, with its XML when `content` is set.
fn prop(namespace: &str, name: &str, value: &str, content: bool) -> Option<DavProp> {
    let xml = element(namespace, name, value)?;
    Some(DavProp {
        name: name.to_string(),
        prefix: (!namespace.is_empty()).then(|| NS_PREFIX.to_string()),
        namespace: (!namespace.is_empty()).then(|| namespace.to_string()),
        xml: content.then_some(xml),
    })
}

/// The dead properties of `node`, by key; none in an encrypted bucket.
pub fn all(b: &Bucket, node: Id) -> FsResult<BTreeMap<String, String>> {
    if b.sealed {
        return Ok(BTreeMap::new());
    }
    let all = b.reader().container.node_properties().all(node).map_err(|_| FsError::GeneralFailure)?;
    Ok(all.into_iter().filter(|(k, _)| parse_key(k).is_some()).collect())
}

/// The dead properties of `node` for PROPFIND.
pub fn list(b: &Bucket, node: Id, content: bool) -> FsResult<Vec<DavProp>> {
    Ok(all(b, node)?
        .iter()
        .filter_map(|(k, v)| {
            let (namespace, name) = parse_key(k)?;
            prop(namespace, name, v, content)
        })
        .collect())
}

/// The XML of one dead property of `node`; `NotFound` if it is not set.
pub fn get(b: &Bucket, node: Id, namespace: Option<&str>, name: &str) -> FsResult<Vec<u8>> {
    if b.sealed {
        return Err(FsError::NotFound);
    }
    let value = b
        .reader()
        .container
        .node_properties()
        .get(node, &key(namespace, name))
        .map_err(|_| FsError::GeneralFailure)?
        .ok_or(FsError::NotFound)?;
    element(namespace.unwrap_or(""), name, &value).ok_or(FsError::NotFound)
}

/// Applies `changes` (a value to set, `None` to remove) to `node` in their
/// order, all or none: after a failed change the earlier ones are undone.
pub fn apply(b: &Bucket, node: Id, changes: &[(String, Option<String>)]) -> Result<(), amqhora::Error> {
    let props = b.container.node_properties();
    let mut before: BTreeMap<&str, Option<String>> = BTreeMap::new();
    for (k, _) in changes {
        if !before.contains_key(k.as_str()) {
            before.insert(k, props.get(node, k)?);
        }
    }
    let put = |k: &str, v: &Option<String>| match v {
        Some(v) => props.set(node, k, v),
        None => props.remove(node, k),
    };
    for (k, v) in changes {
        if let Err(e) = put(k, v) {
            for (k, v) in &before {
                let _ = put(k, v);
            }
            return Err(e);
        }
    }
    Ok(())
}

/// Gives `to` in `dst` the dead properties of `from` in `src`, and no
/// others, as a copy does. Nothing in an encrypted bucket.
pub fn copy(src: &Bucket, from: Id, dst: &Bucket, to: Id) -> FsResult<()> {
    if dst.sealed {
        return Ok(());
    }
    let wanted = all(src, from)?;
    let mut changes: Vec<(String, Option<String>)> =
        all(dst, to)?.into_keys().filter(|k| !wanted.contains_key(k)).map(|k| (k, None)).collect();
    changes.extend(wanted.into_iter().map(|(k, v)| (k, Some(v))));
    apply(dst, to, &changes).map_err(|_| FsError::GeneralFailure)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_in_clark_notation() {
        assert_eq!(key(Some("http://example.com/ns"), "author"), "amqhorad.dav.{http://example.com/ns}author");
        assert_eq!(key(None, "plain"), "amqhorad.dav.{}plain");
        assert_eq!(parse_key("amqhorad.dav.{http://example.com/ns}author"), Some(("http://example.com/ns", "author")));
        assert_eq!(parse_key("amqhorad.dav.{urn:a}b}c"), Some(("urn:a}b", "c")));
        assert_eq!(parse_key("amqhorad.dav.{}plain"), Some(("", "plain")));
        assert_eq!(parse_key("amqhorad.dav.{urn:a}"), None);
        assert_eq!(parse_key("amqhorad.implicit"), None);
        assert_eq!(parse_key("title"), None);
    }

    #[test]
    fn values_are_the_xml_content() {
        let xml = br#"<?xml version="1.0"?><x:a xmlns:x="urn:x">fish &amp; chips</x:a>"#;
        assert_eq!(content(xml).unwrap(), "fish &amp; chips");
        let xml = br#"<x:a xmlns:x="urn:x"><y:b xmlns:y="urn:y">1</y:b><c/></x:a>"#;
        let value = content(xml).unwrap();
        assert_eq!(value, r#"<y:b xmlns:y="urn:y">1</y:b><c />"#);
        let back = parse(&element("urn:x", "a", &value).unwrap()).unwrap();
        let b = back.get_child("b").unwrap();
        assert_eq!(b.namespace.as_deref(), Some("urn:y"));
        assert_eq!(b.get_text().as_deref(), Some("1"));
        assert_eq!(back.get_child("c").unwrap().namespace, None);
    }

    #[test]
    fn values_that_are_no_xml_read_as_text() {
        let back = parse(&element("urn:x", "a", "1 < 2 & so").unwrap()).unwrap();
        assert_eq!(back.namespace.as_deref(), Some("urn:x"));
        assert_eq!(back.get_text().as_deref(), Some("1 < 2 & so"));
        let back = parse(&element("", "plain", "v").unwrap()).unwrap();
        assert_eq!((back.namespace, back.name.as_str()), (None, "plain"));
        assert!(element("", "not a name", "v").is_none());
    }
}
