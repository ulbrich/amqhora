//! keep: how many earlier versions files keep, shown or set, for one file
//! or every file below a folder.

mod common;

use common::*;
use serde_json::{Value, json};

/// The labels of the versions of `path` outside the trash.
fn labels(e: &Env, path: &str) -> Vec<String> {
    let log = e.json(&["log", path]);
    log["versions"].as_array().unwrap().iter().map(|v| v["label"].as_str().unwrap().to_string()).collect()
}

/// Writes `n` versions of `path`, keeping every one.
fn versions(e: &Env, path: &str, n: usize) {
    e.ok(&["cp", "-p", &host(e.local("v", b"1")), path]);
    e.ok(&["keep", path, "all"]);
    for i in 2..=n {
        e.ok(&["cp", &host(e.local("v", i.to_string().as_bytes())), path]);
    }
}

#[test]
fn shows_and_sets_a_file() {
    let e = Env::init();
    versions(&e, "/a.txt", 4);
    let shown = e.json(&["keep", "/a.txt"]);
    assert_eq!(shown["files"], json!([{"path": "/a.txt", "keep_copies": null}]), "{shown}");
    assert!(e.ok(&["keep", "/a.txt"]).contains("all"));
    assert_eq!(labels(&e, "/a.txt"), ["1", "2", "3", "4"]);

    // lowering prunes at once: the current version and one before it stay
    let set = e.json(&["keep", "/a.txt", "1"]);
    assert_eq!(set["keep_copies"], 1, "{set}");
    assert_eq!(set["changed"], 1, "{set}");
    assert_eq!(set["pruned"], 2, "{set}");
    assert_eq!(set["files"], json!([{"path": "/a.txt", "keep_copies": 1, "changed": true}]), "{set}");
    assert_eq!(labels(&e, "/a.txt"), ["3", "4"]);
    assert_eq!(e.json(&["stat", "/a.txt"])["keep_copies"], 1);

    // the same value again changes nothing
    let again = e.json(&["keep", "/a.txt", "1"]);
    assert_eq!((again["changed"].clone(), again["pruned"].clone()), (json!(0), json!(0)), "{again}");
    let text = e.ok(&["keep", "/a.txt", "0"]);
    assert!(text.contains("/a.txt") && text.contains("1 of 1"), "{text}");
    assert_eq!(labels(&e, "/a.txt"), ["4"]);
}

#[test]
fn a_folder_sets_every_file_below() {
    let e = Env::init();
    versions(&e, "/Docs/a.txt", 3);
    versions(&e, "/Docs/Sub/b.txt", 3);
    versions(&e, "/Other/c.txt", 3);
    e.ok(&["keep", "/Docs/Sub/b.txt", "0"]);
    let set = e.json(&["keep", "/Docs", "0"]);
    assert_eq!((set["changed"].clone(), set["pruned"].clone()), (json!(1), json!(2)), "{set}");
    let paths: Vec<&str> = set["files"].as_array().unwrap().iter().map(|f| f["path"].as_str().unwrap()).collect();
    assert_eq!(paths, ["/Docs/Sub/b.txt", "/Docs/a.txt"]);
    assert_eq!(labels(&e, "/Docs/a.txt"), ["3"]);
    // outside the folder nothing changes
    assert_eq!(labels(&e, "/Other/c.txt"), ["1", "2", "3"]);
    let shown = e.json(&["keep", "/"]);
    let values: Vec<(&str, Value)> = shown["files"]
        .as_array()
        .unwrap()
        .iter()
        .map(|f| (f["path"].as_str().unwrap(), f["keep_copies"].clone()))
        .collect();
    assert_eq!(values, [("/Docs/Sub/b.txt", json!(0)), ("/Docs/a.txt", json!(0)), ("/Other/c.txt", Value::Null)]);
    // an empty folder has nothing to change
    e.ok(&["mkdir", "/Empty"]);
    assert_eq!(e.json(&["keep", "/Empty", "all"])["changed"], 0);
}

#[test]
fn a_read_only_file_below_changes_nothing() {
    let e = Env::init();
    versions(&e, "/Docs/a.txt", 3);
    versions(&e, "/Docs/b.txt", 3);
    let c = e.container();
    c.set_writable(c.node_at("Docs/b.txt").unwrap().id, false).unwrap();
    drop(c);
    let err = e.fails(&["keep", "/Docs", "0"], "NOT_WRITABLE");
    assert!(err.contains("/Docs/b.txt"), "{err}");
    assert_eq!(labels(&e, "/Docs/a.txt"), ["1", "2", "3"]);
}

#[test]
fn wrong_values_are_usage_errors() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("a", b"a")), "/a.txt"]);
    for wrong in [&["keep", "/a.txt", "--", "-1"][..], &["keep", "/a.txt", "some"], &["keep", "host:/tmp", "1"]] {
        let out = e.run(wrong);
        assert_eq!(out.status.code(), Some(2), "{wrong:?}: {}", String::from_utf8_lossy(&out.stderr));
    }
    e.fails(&["keep", "/nothing", "1"], "NOT_FOUND");
}
