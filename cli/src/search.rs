//! `search`: the library's full-text search over names, the properties
//! title, description, purpose and tags, and the content of text files.
//!
//! The index is the table `cache_search`, plain text in the file, which a
//! query brings up to date first. Sealed names and content, and nodes in the
//! trash, are never indexed. `--drop` removes the index again, for example
//! before passing the file on (`clean-copy` leaves it out by itself).

use serde::Serialize;

use amqhora::Container;

use crate::args::SearchArgs;
use crate::output::{Failure, Report};

#[derive(Serialize)]
struct Hit {
    id: String,
    version: Option<String>,
    path: String,
    snippet: String,
}

#[derive(Serialize)]
struct SearchReport {
    query: String,
    hits: Vec<Hit>,
}

#[derive(Serialize)]
struct DroppedReport {
    dropped: bool,
}

pub fn search(c: &Container, a: SearchArgs) -> Result<Report, Failure> {
    let Some(query) = a.query else {
        c.search().drop()?;
        return Report::new("", &DroppedReport { dropped: true });
    };
    let hits: Vec<Hit> = c
        .search()
        .query(&query, a.limit)?
        .into_iter()
        .map(|h| Hit {
            id: h.node.to_string(),
            version: h.version.map(|v| v.to_string()),
            path: format!("/{}", h.path.trim_start_matches('/')),
            snippet: h.snippet,
        })
        .collect();
    let text: String = hits.iter().map(|h| format!("{}\n  {}\n", h.path, h.snippet.replace('\n', " "))).collect();
    Report::new(text, &SearchReport { query, hits })
}
