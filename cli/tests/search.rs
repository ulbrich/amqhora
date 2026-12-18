//! search: names, properties and text content.

mod common;

use amqhora::{FileOptions, Id, VersionOptions};
use common::*;
use serde_json::Value;

fn sample() -> Env {
    let e = Env::init();
    let c = e.container();
    let v = VersionOptions::new;
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    c.create_file(
        docs,
        "minutes.txt",
        FileOptions::new().content(b"The board agreed on the budget.").version(v().media_type("text/plain")),
    )
    .unwrap();
    let r = c
        .create_file(docs, "report.pdf", FileOptions::new().content(b"%PDF").version(v().media_type("application/pdf")))
        .unwrap();
    c.node_properties().set(r, "title", "Annual budget report").unwrap();
    c.create_file(Id::ROOT, "budget.csv", FileOptions::new().content(b"a,b").version(v().media_type("text/csv")))
        .unwrap();
    e
}

fn paths(hits: &Value) -> Vec<String> {
    let mut p: Vec<String> =
        hits["hits"].as_array().unwrap().iter().map(|h| h["path"].as_str().unwrap().to_string()).collect();
    p.sort();
    p
}

#[test]
fn finds_names_properties_and_content() {
    let e = sample();
    let hits = e.json(&["search", "budget"]);
    assert_eq!(paths(&hits), ["/Docs/minutes.txt", "/Docs/report.pdf", "/budget.csv"]);
    let h = hits["hits"].as_array().unwrap().iter().find(|h| h["path"] == "/Docs/minutes.txt").unwrap().clone();
    assert!(h["snippet"].as_str().unwrap().contains("[budget]"), "{h}");
    assert!(h["id"].as_str().is_some() && h["version"].as_str().is_some());
    let text = e.ok(&["search", "board"]);
    assert!(text.starts_with("/Docs/minutes.txt\n  "), "{text}");
    assert_eq!(e.json(&["search", "-n", "1", "budget"])["hits"].as_array().unwrap().len(), 1);
    assert_eq!(e.ok(&["search", "nothinglikethis"]), "");
}

#[test]
fn bad_queries() {
    let e = sample();
    e.fails(&["search", " "], "INVALID_QUERY");
    e.fails(&["search", "\"unclosed"], "INVALID_QUERY");
    e.fails(&["search", "-n", "0", "budget"], "INVALID_QUERY");
}

/// Whether the file holds the index.
fn indexed(e: &Env) -> bool {
    let conn = rusqlite::Connection::open(&e.file).unwrap();
    conn.query_row("SELECT count(*) FROM sqlite_schema WHERE name = 'cache_search'", [], |r| r.get::<_, i64>(0))
        .unwrap()
        > 0
}

#[test]
fn drop_removes_the_index() {
    let e = sample();
    e.ok(&["search", "budget"]);
    assert!(indexed(&e));
    e.ok(&["search", "--drop"]);
    assert!(!indexed(&e));
    // a query builds it again
    assert_eq!(e.json(&["search", "board"])["hits"].as_array().unwrap().len(), 1);
    // a query and --drop exclude each other
    assert_eq!(e.run(&["search", "--drop", "x"]).status.code(), Some(2));
}
