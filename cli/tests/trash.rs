//! The trash: trash list, restore, purge and empty; rm --version.

mod common;

use amqhora::{FileOptions, Id, VersionOptions};
use common::*;
use serde_json::Value;

/// /Docs/a.txt (versions 1 and 2, all kept), /Docs/b.txt, /Old/inner.txt;
/// then /Old and /Docs/b.txt in the trash.
fn sample() -> Env {
    let e = Env::init();
    let c = e.container();
    let v = VersionOptions::new;
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    let a =
        c.create_file(docs, "a.txt", FileOptions::new().content(b"a1").version(v().media_type("text/plain"))).unwrap();
    c.set_keep_copies(a, None).unwrap();
    c.write(a, b"a2", v().media_type("text/plain")).unwrap();
    let b =
        c.create_file(docs, "b.txt", FileOptions::new().content(b"b").version(v().media_type("text/plain"))).unwrap();
    let old = c.create_folder(Id::ROOT, "Old").unwrap();
    c.create_file(old, "inner.txt", FileOptions::new().content(b"i").version(v().media_type("text/plain"))).unwrap();
    c.trash().delete(old).unwrap();
    c.trash().delete(b).unwrap();
    e
}

fn items(list: &Value) -> Vec<String> {
    list["nodes"].as_array().unwrap().iter().map(|n| n["path"].as_str().unwrap().to_string()).collect()
}

#[test]
fn list_shows_what_went_to_the_trash() {
    let e = sample();
    let list = e.json(&["trash"]);
    // only what went there itself, by path; what is inside a folder there
    // comes back with it
    assert_eq!(items(&list), ["/Docs/b.txt", "/Old"]);
    assert_eq!(list["nodes"][1]["type"], "folder");
    assert!(list["nodes"][0]["deleted_at"].as_str().unwrap().ends_with('Z'));
    assert_eq!(list["versions"], serde_json::json!([]));
    let text = e.ok(&["trash", "list"]);
    assert!(text.contains("/Docs/b.txt") && text.contains("/Old/"), "{text}");
    // an empty trash
    assert_eq!(Env::init().ok(&["trash"]), "");
}

#[test]
fn restore_by_path_id_or_under_a_new_name() {
    let e = sample();
    e.ok(&["trash", "restore", "/Old"]);
    assert_eq!(e.ok(&["cat", "/Old/inner.txt"]), "i");
    // a live file now holds the name: restore under another
    e.ok(&["cp", &host(e.local("b.txt", b"new")), "/Docs/b.txt"]);
    e.fails(&["trash", "restore", "/Docs/b.txt"], "NAME_TAKEN");
    e.ok(&["trash", "restore", "/Docs/b.txt", "--as", "b-old.txt"]);
    assert_eq!(e.ok(&["cat", "/Docs/b-old.txt"]), "b");
    assert_eq!(e.ok(&["cat", "/Docs/b.txt"]), "new");
    e.fails(&["trash", "restore", "/Docs/nothing"], "NOT_FOUND");
    // a node that is not in the trash
    e.fails(&["trash", "restore", "/Docs/b.txt"], "NOT_IN_TRASH");
}

#[test]
fn two_in_the_trash_under_one_name_need_the_id() {
    let e = sample();
    e.ok(&["cp", &host(e.local("b.txt", b"second")), "/Docs/b.txt"]);
    e.ok(&["rm", "/Docs/b.txt"]);
    let list = e.json(&["trash"]);
    let ids: Vec<String> = list["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|n| n["path"] == "/Docs/b.txt")
        .map(|n| n["id"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(ids.len(), 2);
    // the text list shows each one's ID, to restore by
    let text = e.ok(&["trash", "list"]);
    let shown: Vec<&str> =
        text.lines().filter(|l| l.starts_with("/Docs/b.txt  ")).map(|l| l.rsplit("  ").next().unwrap()).collect();
    assert_eq!(shown, ids, "{text}");
    e.fails(&["trash", "restore", "/Docs/b.txt"], "AMBIGUOUS");
    e.ok(&["trash", "restore", shown[1]]);
    assert_eq!(e.ok(&["cat", "/Docs/b.txt"]), "second");
}

#[test]
fn purge_and_empty_ask_first() {
    let e = sample();
    // no terminal to ask on: a usage error
    for args in [&["trash", "purge", "/Old"][..], &["trash", "empty"]] {
        let out = e.run(args);
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(String::from_utf8_lossy(&out.stderr).contains("--yes"), "{args:?}");
    }
    assert_eq!(items(&e.json(&["trash"])), ["/Docs/b.txt", "/Old"], "nothing changed");
    e.ok(&["trash", "purge", "/Old", "--yes"]);
    assert_eq!(items(&e.json(&["trash"])), ["/Docs/b.txt"]);
    e.ok(&["trash", "empty", "--yes"]);
    assert_eq!(items(&e.json(&["trash"])), Vec::<String>::new());
    e.fails(&["stat", "/Docs/b.txt"], "NOT_FOUND");
}

#[test]
fn single_versions() {
    let e = sample();
    e.fails(&["rm", "--version", "2", "/Docs/a.txt"], "IS_HEAD");
    e.ok(&["rm", "--version", "1", "/Docs/a.txt"]);
    let list = e.json(&["trash"]);
    assert_eq!(list["versions"][0]["path"], "/Docs/a.txt");
    assert_eq!(list["versions"][0]["label"], "1");
    assert!(e.ok(&["trash"]).contains("/Docs/a.txt 1"));
    e.ok(&["trash", "restore", "/Docs/a.txt", "1"]);
    assert_eq!(e.json(&["trash"])["versions"], serde_json::json!([]));
    e.ok(&["rm", "--version", "1", "/Docs/a.txt"]);
    e.ok(&["trash", "empty", "--yes"]);
    assert_eq!(e.json(&["log", "-a", "/Docs/a.txt"])["versions"].as_array().unwrap().len(), 1);
    // --version takes one file, and no -r
    let out = e.run(&["rm", "--version", "1", "/Docs/a.txt", "/Docs/x"]);
    assert_eq!(out.status.code(), Some(2));
}

// log, show and diff take a file's ID, which also names one in the trash:
// how to find the version to bring back when two files there had one path
#[test]
fn history_of_a_file_in_the_trash_by_its_id() {
    let e = sample();
    let list = e.json(&["trash"]);
    let b = list["nodes"][0]["id"].as_str().unwrap().to_string();
    assert_eq!(list["nodes"][0]["path"], "/Docs/b.txt");
    let log = e.json(&["log", &b]);
    assert_eq!(log["path"], "/Docs/b.txt");
    assert_eq!(log["in_trash"], true);
    assert_eq!(log["versions"][0]["label"], "1");
    assert!(e.ok(&["log", &b]).starts_with("* 1 "));
    assert_eq!(e.json(&["show", &b, "1"])["size"], 1);
    assert_eq!(e.ok(&["show", "-c", &b, "1"]), "b");
    assert_eq!(e.json(&["diff", &b, "1"])["same"], true);
    // a file outside the trash by its ID, too
    let a = e.json(&["stat", "/Docs/a.txt"])["id"].as_str().unwrap().to_string();
    let log = e.json(&["log", &a]);
    assert_eq!((log["path"].as_str(), log["in_trash"].as_bool()), (Some("/Docs/a.txt"), Some(false)));
    assert!(e.json(&["diff", &a, "1", "2"])["diff"].as_str().unwrap().contains("+a2"));
    // a folder's ID: not a file, named by its path
    let old = list["nodes"][1]["id"].as_str().unwrap().to_string();
    let msg = e.fails(&["log", &old], "NOT_A_FILE");
    assert!(msg.contains("/Old: not a file") && !msg.contains("//"), "{msg}");
    // an ID that names nothing; writes still take only paths
    e.fails(&["log", &Id::ROOT.to_string().replace("00000000-", "11111111-")], "NOT_FOUND");
    e.fails(&["revert", &b, "1"], "NOT_FOUND");
}
