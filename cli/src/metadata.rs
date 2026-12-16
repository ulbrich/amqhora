//! Metadata: `prop` (properties of a node or of the container), `describe`
//! (the recommended keys that make data explain itself) and `tables` (the
//! register of extension tables, rule R12).

use std::collections::BTreeMap;

use amqhora::{Code, Container, Id};
use serde::Serialize;

use crate::args::{DescribeArgs, PropArgs, TablesArgs, TablesCmd};
use crate::output::{Failure, Report, iso};
use crate::{paths, unlock};

/// The recommended keys `describe` shows, in this order (README, "Describing
/// your data for people and LLMs").
const DESCRIBED: [&str; 7] = [
    amqhora::PROPERTY_TITLE,
    amqhora::PROPERTY_DESCRIPTION,
    amqhora::PROPERTY_PURPOSE,
    amqhora::PROPERTY_TAGS,
    amqhora::PROPERTY_LANGUAGE,
    amqhora::PROPERTY_SOURCE,
    amqhora::PROPERTY_LICENSE,
];

/// Where properties go: a node, or the container as a whole.
enum Target {
    Node(Id, String),
    Container,
}

impl Target {
    fn all(&self, c: &Container) -> Result<BTreeMap<String, String>, Failure> {
        Ok(match self {
            Target::Node(id, _) => c.node_properties().all(*id)?,
            Target::Container => c.properties().all()?,
        })
    }

    fn get(&self, c: &Container, key: &str) -> Result<Option<String>, Failure> {
        Ok(match self {
            Target::Node(id, _) => c.node_properties().get(*id, key)?,
            Target::Container => c.properties().get(key)?,
        })
    }

    fn set(&self, c: &Container, key: &str, value: &str) -> Result<(), Failure> {
        match self {
            Target::Node(id, path) => c.node_properties().set(*id, key, value).map_err(|e| Failure::from(e).at(path)),
            Target::Container => c.properties().set(key, value).map_err(Failure::from),
        }
    }

    fn remove(&self, c: &Container, key: &str) -> Result<(), Failure> {
        match self {
            Target::Node(id, path) => c.node_properties().remove(*id, key).map_err(|e| Failure::from(e).at(path)),
            Target::Container => c.properties().remove(key).map_err(Failure::from),
        }
    }

    /// The node's path, or `None` for the container.
    fn path(&self) -> Option<String> {
        match self {
            Target::Node(_, path) => Some(path.clone()),
            Target::Container => None,
        }
    }
}

/// The node at `path`, or with `container` (or no path) the container.
fn target(c: &Container, path: Option<&str>) -> Result<Target, Failure> {
    // a sealed value reads as not set while locked: unlock if a secret is given
    unlock::want(c)?;
    match path {
        None => Ok(Target::Container),
        Some(p) => {
            let n = paths::lookup(c, p)?;
            Ok(Target::Node(n.id, paths::path_of(c, n.id)?))
        }
    }
}

#[derive(Serialize)]
struct PropsReport {
    path: Option<String>,
    properties: BTreeMap<String, String>,
}

#[derive(Serialize)]
struct PropReport {
    path: Option<String>,
    key: String,
    value: Option<String>,
}

pub fn prop(c: &Container, a: PropArgs) -> Result<Report, Failure> {
    // with --container every argument is a key or a value; else the first
    // is the path
    let (path, rest) = match (a.container, a.args.split_first()) {
        (true, _) => (None, a.args.as_slice()),
        (false, Some((p, rest))) => (Some(p.as_str()), rest),
        (false, None) => return Err(Failure::usage("prop needs a PATH, or --container")),
    };
    let t = target(c, path)?;
    match (rest, a.delete) {
        ([], false) => {
            let properties = t.all(c)?;
            let text: String = properties.iter().map(|(k, v)| format!("{k} = {v}\n")).collect();
            Report::new(text, &PropsReport { path: t.path(), properties })
        }
        ([key], false) => match t.get(c, key)? {
            Some(value) => {
                let text = format!("{value}\n");
                Report::new(text, &PropReport { path: t.path(), key: key.clone(), value: Some(value) })
            }
            None => {
                let report = PropReport { path: t.path(), key: key.clone(), value: None };
                let failure = Failure::new(Code::NotFound, format!("no property {key}"));
                let failure = match &t {
                    Target::Node(_, p) => failure.at(p),
                    Target::Container => failure,
                };
                Report::ending("", &report, Some(failure))
            }
        },
        ([key, value], false) => {
            t.set(c, key, value)?;
            Report::new("", &PropReport { path: t.path(), key: key.clone(), value: Some(value.clone()) })
        }
        ([key], true) => {
            t.remove(c, key)?;
            Report::new("", &PropReport { path: t.path(), key: key.clone(), value: None })
        }
        (_, true) => Err(Failure::usage("prop -d takes one KEY")),
        _ => Err(Failure::usage("prop takes at most a KEY and a VALUE")),
    }
}

pub fn describe(c: &Container, a: DescribeArgs) -> Result<Report, Failure> {
    let t = target(c, a.path.as_deref())?;
    let changes = [
        (amqhora::PROPERTY_TITLE, &a.title),
        (amqhora::PROPERTY_DESCRIPTION, &a.description),
        (amqhora::PROPERTY_PURPOSE, &a.purpose),
    ];
    for (key, value) in changes {
        match value.as_deref() {
            None => {}
            Some("") => t.remove(c, key)?,
            Some(v) => t.set(c, key, v)?,
        }
    }
    let mut report = serde_json::Map::new();
    report.insert("path".into(), t.path().into());
    let mut text = String::new();
    for key in DESCRIBED {
        let value = t.get(c, key)?;
        if let Some(v) = &value {
            // a value of several lines goes on under its key, indented
            let shown = v.replace('\n', &format!("\n{:16}", ""));
            text.push_str(&format!("{:<16}{shown}\n", format!("{key}:")));
        }
        report.insert(key.into(), value.into());
    }
    Report::new(text, &report)
}

#[derive(Serialize)]
struct TableReport {
    name: String,
    purpose: String,
    owner: Option<String>,
    changed_at: String,
    /// Whether the file has the table; the register may name one an app
    /// has not made yet, or dropped.
    exists: bool,
}

#[derive(Serialize)]
struct TablesReport {
    tables: Vec<TableReport>,
}

#[derive(Serialize)]
struct TableChanged {
    name: String,
    registered: bool,
}

/// The names of the tables in the file.
fn table_names(c: &Container) -> Result<std::collections::HashSet<String>, Failure> {
    let conn = c.open_app_connection()?;
    let mut st = conn
        .prepare("SELECT name FROM sqlite_schema WHERE type = 'table'")
        .map_err(|e| Failure::new(crate::output::ErrorCode::Sqlite, e.to_string()))?;
    let names = st
        .query_map([], |r| r.get::<_, String>(0))
        .and_then(|rows| rows.collect::<Result<_, _>>())
        .map_err(|e| Failure::new(crate::output::ErrorCode::Sqlite, e.to_string()))?;
    Ok(names)
}

pub fn tables(c: &Container, a: TablesArgs) -> Result<Report, Failure> {
    match a.command {
        None | Some(TablesCmd::List) => {
            let existing = table_names(c)?;
            let tables: Vec<TableReport> = c
                .extensions()
                .all()?
                .into_iter()
                .map(|e| TableReport {
                    exists: existing.contains(&e.name),
                    name: e.name,
                    purpose: e.purpose,
                    owner: e.owner,
                    changed_at: iso(e.changed_at),
                })
                .collect();
            let mut text = String::new();
            for t in &tables {
                let missing = if t.exists { "" } else { "  (no such table)" };
                let owner = t.owner.as_deref().map(|o| format!("  [{o}]")).unwrap_or_default();
                text.push_str(&format!("{}{owner}{missing}\n  {}\n", t.name, t.purpose.replace('\n', "\n  ")));
            }
            Report::new(text, &TablesReport { tables })
        }
        Some(TablesCmd::Register(r)) => {
            c.extensions().register(&r.name, &r.purpose, r.owner.as_deref().unwrap_or(""))?;
            Report::new("", &TableChanged { name: r.name, registered: true })
        }
        Some(TablesCmd::Remove(r)) => {
            if c.extensions().get(&r.name)?.is_none() {
                return Err(Failure::new(Code::NotFound, format!("{} is not registered", r.name)));
            }
            c.extensions().remove(&r.name)?;
            Report::new("", &TableChanged { name: r.name, registered: false })
        }
    }
}
