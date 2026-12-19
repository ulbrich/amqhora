//! export, import and merge.

mod common;

use amqhora::{FileOptions, Id, VersionOptions};
use common::*;
use serde_json::Value;

/// /Docs/a.txt "alpha", /Docs/Sub/b.md "beta", /top.bin.
fn sample() -> Env {
    let e = Env::init();
    let c = e.container();
    let v = VersionOptions::new;
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    let sub = c.create_folder(docs, "Sub").unwrap();
    c.create_file(docs, "a.txt", FileOptions::new().content(b"alpha").version(v().media_type("text/plain"))).unwrap();
    c.create_file(sub, "b.md", FileOptions::new().content(b"beta").version(v().media_type("text/markdown"))).unwrap();
    c.create_file(
        Id::ROOT,
        "top.bin",
        FileOptions::new().content(b"\x00").version(v().media_type("application/octet-stream")),
    )
    .unwrap();
    e
}

#[test]
fn export_and_import_round_trip() {
    for (name, format) in [("out.zip", "zip"), ("out.sqlar", "sqlar"), ("out", "folder")] {
        let e = sample();
        let dest = e.path(name);
        let r = e.json(&["export", &host(&dest)]);
        assert_eq!(r["files"], 3, "{name}");
        assert_eq!(r["format"], format, "{name}");
        let other = Env::init();
        let r = other.json(&["import", &host(&dest), "/In"]);
        assert_eq!(r["files"], 3, "{name}");
        assert_eq!(other.ok(&["cat", "/In/Docs/Sub/b.md"]), "beta", "{name}");
        // media types are guessed from the names, as cp does
        assert_eq!(other.json(&["stat", "/In/Docs/a.txt"])["head"]["media_type"], "text/plain", "{name}");
    }
}

#[test]
fn export_of_a_folder_and_with_a_format() {
    let e = sample();
    let dest = e.path("docs.archive");
    let r = e.json(&["export", "/Docs", &host(&dest), "--format", "zip"]);
    assert_eq!(r["files"], 2);
    assert_eq!(&std::fs::read(&dest).unwrap()[..2], b"PK");
    // never over something there
    e.fails(&["export", "/Docs", &host(&dest), "--format", "zip"], "EXISTS");
    e.fails(&["export", "/top.bin", &host(e.path("x.zip"))], "NOT_A_FOLDER");
    // the destination is on the host
    assert_eq!(e.run(&["export", "/Docs", "/elsewhere"]).status.code(), Some(2));
}

#[test]
fn import_a_directory_and_what_it_refuses() {
    let e = Env::init();
    e.local("in/notes/one.txt", b"1");
    e.local("in/two.csv", b"a,b");
    let r = e.json(&["import", &host(e.path("in"))]);
    assert_eq!(r["files"], 2);
    assert_eq!(r["into"], "/");
    assert_eq!(e.ok(&["cat", "/notes/one.txt"]), "1");
    assert_eq!(e.json(&["stat", "/two.csv"])["head"]["media_type"], "text/csv");
    // a file whose name is taken
    e.fails(&["import", &host(e.path("in"))], "NAME_TAKEN");
    // not an archive
    e.local("broken.zip", b"PK\x03\x04 not really");
    e.fails(&["import", &host(e.path("broken.zip")), "/B"], "DAMAGED_ARCHIVE");
    assert!(e.run(&["stat", "/B"]).status.code() != Some(0), "a failed import leaves nothing");
}

fn kinds(r: &Value) -> Vec<String> {
    r["conflicts"].as_array().unwrap().iter().map(|c| c["kind"].as_str().unwrap().to_string()).collect()
}

#[test]
fn merge_two_copies() {
    let a = sample();
    let b = Env::new();
    std::fs::copy(&a.file, &b.file).unwrap();
    a.ok(&["cp", &host(a.local("n1", b"from a")), "/from-a.txt"]);
    b.ok(&["cp", &host(b.local("n2", b"from b")), "/from-b.txt"]);
    let r = a.json(&["merge", &host(&b.file)]);
    assert!(r["conflicts"].as_array().unwrap().is_empty(), "{r}");
    assert_eq!(a.ok(&["cat", "/from-b.txt"]), "from b");
    assert_eq!(a.ok(&["cat", "/from-a.txt"]), "from a");
    // the other copy does not change
    b.fails(&["stat", "/from-a.txt"], "NOT_FOUND");
    // both copies made the same name: a conflict the merge fixes
    a.ok(&["cp", &host(a.local("n3", b"a's")), "/same.txt"]);
    b.ok(&["cp", &host(b.local("n4", b"b's")), "/same.txt"]);
    let r = a.json(&["merge", &host(&b.file)]);
    assert!(!kinds(&r).is_empty(), "{r}");
    // merging again changes nothing and reports nothing
    assert_eq!(a.ok(&["merge", &host(&b.file)]), "merged; no conflicts\n");
    // a copy of another container
    let other = Env::init();
    a.fails(&["merge", &host(&other.file)], "OTHER_CONTAINER");
}

// A host path in a message is shown as given, `host:` and all, never as a
// container path with a leading `/`.
#[test]
fn messages_show_host_paths_as_given() {
    let e = sample();
    e.local("out.zip", b"there");
    let m = e.fails_here(&["export", "host:out.zip"], "EXISTS");
    assert!(m.starts_with("amqhora: EXISTS: host:out.zip: "), "{m}");
    std::fs::create_dir(e.path("out")).unwrap();
    let m = e.fails_here(&["export", "host:out"], "EXISTS");
    assert!(m.starts_with("amqhora: EXISTS: host:out: "), "{m}");
    let m = e.fails_here(&["export", "host:nodir/out.zip"], "IO");
    assert!(m.starts_with("amqhora: IO: host:nodir/out.zip: "), "{m}");
    let m = e.fails_here(&["import", "host:missing.zip"], "IO");
    assert!(m.starts_with("amqhora: IO: host:missing.zip: "), "{m}");
    let other = Env::init();
    std::fs::copy(&other.file, e.path("other.amqhora")).unwrap();
    let m = e.fails_here(&["merge", "host:other.amqhora"], "OTHER_CONTAINER");
    assert!(m.starts_with("amqhora: OTHER_CONTAINER: host:other.amqhora: "), "{m}");
    // cp and mv name host paths with host: too, as given
    e.local("out/a.txt", b"there");
    let m = e.fails_here(&["cp", "/Docs/a.txt", "host:out/a.txt"], "EXISTS");
    assert!(m.starts_with("amqhora: EXISTS: host:out/a.txt: "), "{m}");
    let m = e.fails_here(&["cp", "/Docs/a.txt", "/top.bin", "host:out/a.txt"], "NOT_A_FOLDER");
    assert!(m.starts_with("amqhora: NOT_A_FOLDER: host:out/a.txt: "), "{m}");
    let m = e.fails_here(&["cp", "host:out", "/Docs/"], "IS_A_FOLDER");
    assert!(m.starts_with("amqhora: IS_A_FOLDER: host:out: "), "{m}");
    let m = e.fails_here(&["cp", "host:missing.txt", "/Docs/"], "IO");
    assert!(m.starts_with("amqhora: IO: host:missing.txt: "), "{m}");
}
