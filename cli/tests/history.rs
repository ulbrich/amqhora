//! log, show, diff, revert and checkout: the versions of a file.

mod common;

use amqhora::{FileOptions, Id, VersionOptions};
use common::*;
use serde_json::Value;

/// /a.txt keeping every version: 1 "one\ntwo\n", 2 "one\n2\nthree\n" by
/// ann ("second"); then back to 1 and a branch 1.1.1 "branch\n". Also
/// /bin with bytes that are not text, and the folder /Docs.
fn sample() -> (Env, Id) {
    let e = Env::init();
    let c = e.container();
    let v = VersionOptions::new;
    let a = c
        .create_file(Id::ROOT, "a.txt", FileOptions::new().content(b"one\ntwo\n").version(v().media_type("text/plain")))
        .unwrap();
    c.set_keep_copies(a, None).unwrap();
    c.write(a, b"one\n2\nthree\n", v().comment("second").author("ann").media_type("text/plain")).unwrap();
    let first = c.versions(a).unwrap()[0].id;
    c.set_head(a, first).unwrap();
    c.write(a, b"branch\n", v().media_type("text/plain")).unwrap();
    let b = c
        .create_file(
            Id::ROOT,
            "bin",
            FileOptions::new().content(b"\x00\x01").version(v().media_type("application/octet-stream")),
        )
        .unwrap();
    c.set_keep_copies(b, None).unwrap();
    c.write(b, b"\x00\x02", v().media_type("application/octet-stream")).unwrap();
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

/// /s.txt keeping every version: 1 "plain" written plain, then a password
/// (the file `pw`) and 2 "sealed", sealed.
fn sealed_on_plain() -> (Env, String) {
    let e = Env::init();
    let pw = e.local("pw", b"correct horse battery staple\n").display().to_string();
    e.ok(&["cp", &host(e.local("one", b"plain")), "/s.txt"]);
    e.ok(&["keep", "/s.txt", "all"]);
    e.ok(&["keys", "add", "--new-password-file", &pw]);
    e.ok(&["--password-file", &pw, "cp", "--seal-content", &host(e.local("two", b"sealed")), "/s.txt"]);
    (e, pw)
}

// Sealing is sticky, as in cp: a revert over a sealed current version is
// sealed, also to a plain old version, which needs the key.
#[test]
fn revert_over_a_sealed_version_is_sealed_with_the_key() {
    let (e, pw) = sealed_on_plain();
    let r = e.json(&["--password-file", &pw, "revert", "/s.txt", "1"]);
    assert_eq!(r["sealed"], true, "{r}");
    assert!(r.get("unsealed").is_none(), "{r}");
    assert_eq!(r["label"], "3");
    assert_eq!(e.json(&["show", "/s.txt", "3"])["sealed"], true);
    assert_eq!(e.ok(&["--password-file", &pw, "cat", "/s.txt"]), "plain");
    let log = e.json(&["log", "/s.txt"]);
    assert_eq!(log["versions"][2]["media_type"], log["versions"][0]["media_type"]);
}

// Without the key it fails with LOCKED and changes nothing; --allow-plain
// writes the plain old version plain without the key.
#[test]
fn revert_over_a_sealed_version_without_the_key_is_locked_unless_allow_plain() {
    let (e, pw) = sealed_on_plain();
    let err = e.fails(&["revert", "/s.txt", "1"], "LOCKED");
    assert!(err.contains("--allow-plain"), "{err}");
    let out = e.run(&["--json", "revert", "/s.txt", "1"]);
    assert_eq!(out.status.code(), Some(1));
    let j: Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(j["error"]["code"], "LOCKED", "{j}");
    assert_eq!(e.json(&["log", "/s.txt"])["versions"].as_array().unwrap().len(), 2);
    let r = e.json(&["revert", "--allow-plain", "/s.txt", "1"]);
    assert_eq!(r["sealed"], false, "{r}");
    assert_eq!(e.ok(&["cat", "/s.txt"]), "plain");
    // a plain revert over a plain version needs nothing
    let r = e.json(&["revert", "/s.txt", "1"]);
    assert_eq!(r["sealed"], false, "{r}");
    // a sealed old version needs the key to be read, also with --allow-plain
    e.fails(&["revert", "/s.txt", "2"], "LOCKED");
    e.fails(&["revert", "--allow-plain", "/s.txt", "2"], "LOCKED");
    let r = e.json(&["--password-file", &pw, "revert", "--allow-plain", "/s.txt", "2"]);
    assert_eq!(r["sealed"], false, "{r}");
    assert_eq!(e.ok(&["cat", "/s.txt"]), "sealed");
    // --seal seals the copy of a plain version over a plain one
    e.fails(&["revert", "--seal", "/s.txt", "1"], "LOCKED");
    let r = e.json(&["--password-file", &pw, "revert", "--seal", "/s.txt", "1"]);
    assert_eq!(r["sealed"], true, "{r}");
    assert_eq!(e.run(&["revert", "--seal", "--allow-plain", "/s.txt", "1"]).status.code(), Some(2));
}

// A revert to the content the file has already writes nothing: on a file
// that keeps few copies, a new version would push a real one out for good.
#[test]
fn revert_to_the_current_content_writes_nothing() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("one", b"one")), "/a.txt"]);
    e.ok(&["cp", &host(e.local("two", b"two")), "/a.txt"]);
    e.ok(&["revert", "/a.txt", "1"]);
    let before = e.json(&["stat", "/a.txt"]);
    for version in ["1", "3"] {
        let r = e.json(&["revert", "/a.txt", version, "-m", "again"]);
        assert_eq!((r["changed"].as_bool(), r["label"].as_str()), (Some(false), Some("3")), "{r}");
    }
    assert!(e.ok(&["revert", "/a.txt", "1"]).contains("already has the content of version 1"));
    assert_eq!(e.json(&["stat", "/a.txt"]), before);
    // another media type is a change
    e.ok(&["cp", "--type", "text/markdown", &host(e.local("one", b"one")), "/a.txt"]);
    assert_eq!(e.json(&["revert", "/a.txt", "1"])["changed"], true);
}

// Reverting to an empty version over content needs --allow-empty: an
// empty first version is often only how a client created the file.
#[test]
fn revert_to_an_empty_version_needs_allow_empty() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("empty", b"")), "/a.txt"]);
    e.ok(&["cp", &host(e.local("one", b"content")), "/a.txt"]);
    let err = e.fails(&["revert", "/a.txt", "1"], "INVALID_ARGUMENT");
    assert!(err.contains("version 1 is empty") && err.contains("7 bytes") && err.contains("--allow-empty"), "{err}");
    assert_eq!(e.json(&["log", "/a.txt"])["versions"].as_array().unwrap().len(), 2);
    let r = e.json(&["revert", "--allow-empty", "/a.txt", "1"]);
    assert_eq!((r["changed"].as_bool(), r["label"].as_str()), (Some(true), Some("3")), "{r}");
    assert_eq!(e.ok(&["cat", "/a.txt"]), "");
    // empty over empty: nothing to write, nothing to refuse
    assert_eq!(e.json(&["revert", "/a.txt", "1"])["changed"], false);
}
