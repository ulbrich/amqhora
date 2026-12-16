//! --json across commands, and sealed names while locked.

mod common;

use amqhora::{Id, NodeOptions, VersionOptions};
use common::*;

#[test]
fn json_may_come_after_the_command() {
    let e = Env::init();
    let out = e.run(&["ls", "--json"]);
    assert_ok(&out, &["ls", "--json"]);
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(v["entries"], serde_json::json!([]));
}

#[test]
fn json_errors_carry_the_library_code() {
    let e = Env::init();
    e.ok(&["mkdir", "/A"]);
    let out = e.run(&["--json", "mkdir", "/A"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    let v: serde_json::Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(v["error"]["code"], "NAME_TAKEN");
    assert!(v["error"]["message"].as_str().unwrap().starts_with("/A: "));
    // usage errors stay clap's, with exit code 2
    assert_eq!(e.run(&["--json", "stat"]).status.code(), Some(2));
}

#[test]
fn every_command_prints_one_json_document() {
    let e = Env::new();
    let local = e.local("in.txt", b"text");
    let out = e.path("out.txt");
    let docs: Vec<(&str, serde_json::Value)> = vec![
        ("init", e.json(&["init"])),
        ("info", e.json(&["info"])),
        ("mkdir", e.json(&["mkdir", "/D"])),
        ("cp in", e.json(&["cp", &host(&local), "/D/f.txt"])),
        ("ls", e.json(&["ls", "-l", "-a"])),
        ("tree", e.json(&["tree"])),
        ("stat", e.json(&["stat", "/D/f.txt"])),
        ("cp out", e.json(&["cp", "/D/f.txt", &host(&out)])),
        ("cp", e.json(&["cp", "/D/f.txt", "/g.txt"])),
        ("mv", e.json(&["mv", "/g.txt", "/h.txt"])),
        ("rm", e.json(&["rm", "/h.txt"])),
        ("rmdir", e.json(&["mkdir", "/E"])),
        ("rmdir", e.json(&["rmdir", "/E"])),
        ("check", e.json(&["check"])),
        ("repair", e.json(&["repair"])),
        ("compact", e.json(&["compact"])),
        ("clean-copy", e.json(&["clean-copy", e.path("clean.amqhora").to_str().unwrap()])),
        ("backup", e.json(&["backup", e.path("backup.amqhora").to_str().unwrap()])),
    ];
    for (cmd, v) in docs {
        assert!(v.is_object(), "{cmd}: {v}");
    }
    // cat writes the content itself; --json changes only how errors look
    assert_eq!(e.ok(&["--json", "cat", "/D/f.txt"]), "text");
}

#[test]
fn changing_commands_are_silent_in_text_mode() {
    let e = Env::init();
    for args in [
        &["mkdir", "/A"][..],
        &["cp", "-r", "/A", "/B"],
        &["mv", "/B", "/C"],
        &["rmdir", "/C"],
        &["mkdir", "-p", "/D/E"],
        &["rm", "-r", "/D"],
    ] {
        assert_eq!(e.ok(args), "", "{args:?}");
    }
}

#[test]
fn sealed_names_while_locked() {
    let e = Env::init();
    let c = e.container();
    c.encryption().add_key(&[7; 32], "test").unwrap();
    let id = c
        .create_file_with_content(
            Id::ROOT,
            "hidden name",
            b"x",
            "text/plain",
            NodeOptions::new().sealed_name(true),
            VersionOptions::new(),
        )
        .unwrap();
    drop(c);
    assert_eq!(e.ok(&["ls"]), format!("?{id}\n"));
    let v = e.json(&["ls"]);
    assert!(v["entries"][0]["name"].is_null());
    assert_eq!(v["entries"][0]["sealed"], true);
    e.fails(&["cat", "/hidden name"], "LOCKED");
    e.fails(&["cp", "host:-", "/other"], "LOCKED");
}

// The command line's own usage errors (a location where it does not belong)
// come as JSON with --json, still with exit code 2.
#[test]
fn json_usage_errors() {
    let e = Env::init();
    for args in
        [&["--json", "ls", "host:x"][..], &["--json", "cp", "server:a", "/b"], &["--json", "mv", "host:a", "host:b"]]
    {
        let out = e.run(args);
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        assert!(out.stdout.is_empty());
        let v: serde_json::Value = serde_json::from_slice(&out.stderr)
            .unwrap_or_else(|_| panic!("{args:?}: not JSON: {}", String::from_utf8_lossy(&out.stderr)));
        assert_eq!(v["error"]["code"], "USAGE", "{args:?}");
    }
    let out = e.run(&["ls", "host:x"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).starts_with("error: "));
}
