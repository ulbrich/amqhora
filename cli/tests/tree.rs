//! mkdir, ls, tree and stat.

mod common;

use amqhora::{FileOptions, Id, VersionOptions};
use common::*;

/// /Docs/readme.md (2 versions), /Docs/Sub/, /a b ü.txt, /Old/ (in the trash).
fn sample() -> Env {
    let e = Env::init();
    let c = e.container();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    let readme = c
        .create_file(
            docs,
            "readme.md",
            FileOptions::new().content(b"# Hi").version(VersionOptions::new().media_type("text/markdown")),
        )
        .unwrap();
    c.set_keep_copies(readme, None).unwrap();
    c.write(readme, b"# Hello", VersionOptions::new().media_type("text/markdown").comment("Second").author("Ann"))
        .unwrap();
    c.create_folder(docs, "Sub").unwrap();
    let f = c.create_file(Id::ROOT, "a b ü.txt", FileOptions::new()).unwrap();
    c.set_writable(f, false).unwrap();
    c.set_deletable(f, false).unwrap();
    let old = c.create_folder(Id::ROOT, "Old").unwrap();
    c.trash().delete(old).unwrap();
    c.node_properties().set(readme, "title", "Read me").unwrap();
    e
}

#[test]
fn mkdir_creates_folders() {
    let e = Env::init();
    e.ok(&["mkdir", "/A", "B"]);
    assert_eq!(e.ok(&["ls"]), "A/\nB/\n");
    e.fails(&["mkdir", "/A"], "NAME_TAKEN");
    e.fails(&["mkdir", "/X/Y"], "NOT_FOUND");
    e.fails(&["mkdir", "/"], "IS_ROOT");
    e.fails(&["mkdir", "a\u{1}b"], "INVALID_NAME");
}

#[test]
fn mkdir_p_creates_parents_and_accepts_existing() {
    let e = Env::init();
    let v = e.json(&["mkdir", "-p", "/X/Y/Z", "/X"]);
    let created: Vec<&str> = v["created"].as_array().unwrap().iter().map(|c| c["path"].as_str().unwrap()).collect();
    assert_eq!(created, ["/X", "/X/Y", "/X/Y/Z"]);
    e.ok(&["mkdir", "-p", "/X/Y/Z"]);
    let c = e.container();
    c.create_file(c.node_at("X").unwrap().id, "f", FileOptions::new()).unwrap();
    drop(c);
    e.fails(&["mkdir", "-p", "/X/f/g"], "NOT_A_FOLDER");
    e.fails(&["mkdir", "-p", "/X/f"], "NOT_A_FOLDER");
}

#[test]
fn ls_lists_children_sorted_with_folders_marked() {
    let e = sample();
    assert_eq!(e.ok(&["ls"]), "Docs/\na b ü.txt\n");
    assert_eq!(e.ok(&["ls", "/"]), e.ok(&["ls", ""]));
    assert_eq!(e.ok(&["ls", "/Docs"]), "Sub/\nreadme.md\n");
    assert_eq!(e.ok(&["ls", "Docs/"]), "Sub/\nreadme.md\n");
    assert_eq!(e.ok(&["ls", "/Docs/readme.md"]), "readme.md\n");
    e.fails(&["ls", "/Nope"], "NOT_FOUND");
    e.fails(&["ls", "/Old"], "NOT_FOUND");
}

#[test]
fn ls_a_shows_the_trash() {
    let e = sample();
    let text = e.ok(&["ls", "-a"]);
    assert_eq!(text, "Docs/\nOld/ (in trash)\na b ü.txt\n");
    let v = e.json(&["ls", "-a"]);
    let old = &v["entries"][1];
    assert_eq!((old["name"].as_str(), old["in_trash"].as_bool()), (Some("Old"), Some(true)));
}

#[test]
fn ls_l_shows_details() {
    let e = sample();
    let text = e.ok(&["ls", "-l", "/Docs"]);
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 2, "{text}");
    assert!(lines[0].starts_with("folder") && lines[0].ends_with(" Sub/"), "{text}");
    let f: Vec<&str> = lines[1].split_whitespace().collect();
    assert_eq!(f[0], "file");
    assert_eq!(f[1], "7");
    assert_eq!(f[2], "2");
    assert!(f[3].ends_with('Z') && f[3].contains('T'), "{text}");
    assert_eq!(f[4], "----");
    assert_eq!(f[5], "readme.md");
    let root = e.ok(&["ls", "-l"]);
    assert!(root.lines().any(|l| l.contains("rp--") && l.ends_with(" a b ü.txt")), "{root}");
}

#[test]
fn ls_json_has_stable_fields() {
    let e = sample();
    let v = e.json(&["ls", "/Docs"]);
    assert_eq!(v["path"], "/Docs");
    let r = &v["entries"][1];
    assert_eq!(r["name"], "readme.md");
    assert_eq!(r["path"], "/Docs/readme.md");
    assert_eq!(r["type"], "file");
    assert_eq!(r["size"], 7);
    assert_eq!(r["version"], "2");
    assert_eq!(r["media_type"], "text/markdown");
    assert_eq!(r["read_only"], false);
    assert_eq!(r["protected"], false);
    assert_eq!(r["sealed"], false);
    assert_eq!(r["in_trash"], false);
    assert_eq!(r["id"].as_str().unwrap().len(), 36);
    assert!(r["modified"].as_str().unwrap().ends_with('Z'));
    let sub = &v["entries"][0];
    assert_eq!(sub["type"], "folder");
    assert!(sub["size"].is_null() && sub["version"].is_null());
    let one = e.json(&["ls", "/a b ü.txt"]);
    assert_eq!(one["entries"].as_array().unwrap().len(), 1);
    assert!(one["entries"][0]["size"].is_null());
    assert_eq!(one["entries"][0]["read_only"], true);
}

#[test]
fn tree_shows_everything_indented() {
    let e = sample();
    let text = e.ok(&["tree"]);
    assert_eq!(text, "/\n├── Docs/\n│   ├── Sub/\n│   └── readme.md\n└── a b ü.txt\n");
    assert_eq!(e.ok(&["tree", "/Docs"]), "/Docs\n├── Sub/\n└── readme.md\n");
    let v = e.json(&["tree"]);
    assert_eq!(v["type"], "root");
    assert_eq!(v["path"], "/");
    assert_eq!(v["children"][0]["name"], "Docs");
    assert_eq!(v["children"][0]["children"][1]["name"], "readme.md");
    assert_eq!(v["children"][0]["children"][1]["type"], "file");
    assert!(v["children"][0]["children"][1].get("children").is_none());
    e.fails(&["tree", "/Nope"], "NOT_FOUND");
}

#[test]
fn stat_shows_one_node() {
    let e = sample();
    let text = e.ok(&["stat", "/Docs/readme.md"]);
    for part in ["/Docs/readme.md", "file", "Second", "Ann", "text/markdown", "Read me", "versions"] {
        assert!(text.contains(part), "{part} missing: {text}");
    }
    let v = e.json(&["stat", "Docs/readme.md"]);
    assert_eq!(v["path"], "/Docs/readme.md");
    assert_eq!(v["name"], "readme.md");
    assert_eq!(v["type"], "file");
    assert!(v["role"].is_null());
    assert_eq!(v["versions"], 2);
    assert_eq!(v["head"]["label"], "2");
    assert_eq!(v["head"]["size"], 7);
    assert_eq!(v["head"]["media_type"], "text/markdown");
    assert_eq!(v["head"]["author"], "Ann");
    assert_eq!(v["head"]["comment"], "Second");
    assert_eq!(v["head"]["sealed"], false);
    assert_eq!(v["properties"]["title"], "Read me");
    assert_eq!(v["read_only"], false);
    assert_eq!(v["in_trash"], false);
    for t in ["created_at", "updated_at", "changed_at"] {
        assert!(v[t].as_str().unwrap().ends_with('Z'));
    }
    let root = e.json(&["stat", "/"]);
    assert_eq!((root["type"].as_str(), root["path"].as_str()), (Some("root"), Some("/")));
    assert!(root["head"].is_null());
    let empty = e.json(&["stat", "/a b ü.txt"]);
    assert_eq!((empty["versions"].as_u64(), empty["head"].is_null()), (Some(0), true));
    assert_eq!((empty["read_only"].as_bool(), empty["protected"].as_bool()), (Some(true), Some(true)));
    e.fails(&["stat", "/Nope"], "NOT_FOUND");
}
