//! log, show, diff, revert and checkout: the versions of a file.

mod common;

use amqhora::{Id, NodeOptions, VersionOptions};
use common::*;
use serde_json::Value;

/// /a.txt keeping every version: 1 "one\ntwo\n", 2 "one\n2\nthree\n" by
/// ann ("second"); then back to 1 and a branch 1.1.1 "branch\n". Also
/// /bin with bytes that are not text, and the folder /Docs.
fn sample() -> (Env, Id) {
    let e = Env::init();
    let c = e.container();
    let (n, v) = (NodeOptions::new, VersionOptions::new);
    let a = c.create_file_with_content(Id::ROOT, "a.txt", b"one\ntwo\n", "text/plain", n(), v()).unwrap();
    c.set_keep_copies(a, None).unwrap();
    c.write(a, b"one\n2\nthree\n", "text/plain", v().comment("second").author("ann")).unwrap();
    let first = c.versions(a).unwrap()[0].id;
    c.set_head(a, first).unwrap();
    c.write(a, b"branch\n", "text/plain", v()).unwrap();
    let b = c.create_file_with_content(Id::ROOT, "bin", b"\x00\x01", "application/octet-stream", n(), v()).unwrap();
    c.set_keep_copies(b, None).unwrap();
    c.write(b, b"\x00\x02", "application/octet-stream", v()).unwrap();
    c.create_folder(Id::ROOT, "Docs").unwrap();
    (e, a)
}

fn labels(log: &Value) -> Vec<String> {
    log["versions"].as_array().unwrap().iter().map(|v| v["label"].as_str().unwrap().to_string()).collect()
}

#[test]
fn log_shows_the_tree() {
    let (e, _) = sample();
    let text = e.ok(&["log", "/a.txt"]);
    let lines: Vec<&str> = text.lines().collect();
    // oldest first; a branch is indented under the version it starts from,
    // and the current version is marked
    assert!(lines[0].starts_with("  1 "), "{text}");
    assert!(lines[1].starts_with("  2 ") && lines[1].contains("ann") && lines[1].contains("second"), "{text}");
    assert!(lines[2].starts_with("*   1.1.1 "), "{text}");
    let log = e.json(&["log", "/a.txt"]);
    assert_eq!(labels(&log), ["1", "2", "1.1.1"]);
    assert_eq!(log["head"], log["versions"][2]["id"]);
    assert_eq!(log["versions"][2]["parent"], log["versions"][0]["id"]);
    assert_eq!(log["versions"][1]["author"], "ann");
    assert_eq!(log["versions"][1]["size"], 12);
    e.fails(&["log", "/Docs"], "NOT_A_FILE");
    e.fails(&["log", "/nothing"], "NOT_FOUND");
}

#[test]
fn log_hides_versions_in_the_trash_unless_asked() {
    let (e, a) = sample();
    let c = e.container();
    let second = c.versions(a).unwrap()[1].id;
    c.trash().delete_version(a, second).unwrap();
    assert_eq!(labels(&e.json(&["log", "/a.txt"])), ["1", "1.1.1"]);
    let all = e.json(&["log", "-a", "/a.txt"]);
    assert_eq!(labels(&all), ["1", "2", "1.1.1"]);
    assert_eq!(all["versions"][1]["in_trash"], true);
    assert!(e.ok(&["log", "-a", "/a.txt"]).contains("(in trash)"));
}

#[test]
fn show_by_label_or_id() {
    let (e, _) = sample();
    let text = e.ok(&["show", "/a.txt", "2"]);
    assert!(text.contains("version:") && text.contains("2"), "{text}");
    assert!(text.contains("ann") && text.contains("second"), "{text}");
    let shown = e.json(&["show", "/a.txt", "2"]);
    let id = shown["id"].as_str().unwrap().to_string();
    assert_eq!(e.json(&["show", "/a.txt", &id])["label"], "2");
    assert_eq!(e.ok(&["show", "-c", "/a.txt", "1"]), "one\ntwo\n");
    e.fails(&["show", "/a.txt", "9"], "NOT_FOUND");
    // the ID of a version of another file
    let other = e.json(&["log", "/bin"])["versions"][0]["id"].as_str().unwrap().to_string();
    e.fails(&["show", "/a.txt", &other], "NOT_FOUND");
}

#[test]
fn diff_of_two_versions() {
    let (e, _) = sample();
    let text = e.ok(&["diff", "/a.txt", "1", "2"]);
    assert!(text.starts_with("--- /a.txt 1\n+++ /a.txt 2\n"), "{text}");
    for line in ["@@ ", " one", "-two", "+2", "+three"] {
        assert!(text.lines().any(|l| l.starts_with(line)), "{line} in {text}");
    }
    // against the current version
    let to_head = e.json(&["diff", "/a.txt", "2"]);
    assert_eq!(to_head["to"], "1.1.1");
    assert_eq!(to_head["same"], false);
    assert!(to_head["diff"].as_str().unwrap().contains("+branch"));
    let same = e.json(&["diff", "/a.txt", "1.1.1"]);
    assert_eq!(same["same"], true);
    assert_eq!(same["diff"], "");
    e.fails(&["diff", "/bin", "1"], "NOT_TEXT");
}

#[test]
fn checkout_and_revert() {
    let (e, _) = sample();
    let out = e.ok(&["checkout", "/a.txt", "2"]);
    assert!(out.contains("2"), "{out}");
    assert_eq!(e.ok(&["cat", "/a.txt"]), "one\n2\nthree\n");
    // nothing changes when it is current already
    let before = e.json(&["stat", "/a.txt"])["change_count"].clone();
    e.ok(&["checkout", "/a.txt", "2"]);
    assert_eq!(e.json(&["stat", "/a.txt"])["change_count"], before);

    let r = e.json(&["revert", "/a.txt", "1", "-m", "back to one", "--author", "bob"]);
    assert_eq!(r["label"], "3");
    assert_eq!(r["from"], "1");
    assert_eq!(e.ok(&["cat", "/a.txt"]), "one\ntwo\n");
    let log = e.json(&["log", "/a.txt"]);
    let last = log["versions"].as_array().unwrap().last().unwrap().clone();
    assert_eq!(last["comment"], "back to one");
    assert_eq!(last["author"], "bob");
    e.fails(&["checkout", "/a.txt", "7"], "NOT_FOUND");
}
