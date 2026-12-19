//! Global options, exit codes, `init` and `info`.

mod common;

use common::*;

#[test]
fn no_file_is_a_usage_error_naming_both() {
    let out = bare(&["ls"]).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("--file") && err.contains("AMQHORA_FILE"), "{err}");
}

#[test]
fn unknown_options_exit_2() {
    let e = Env::init();
    assert_eq!(e.run(&["ls", "--nope"]).status.code(), Some(2));
    assert_eq!(e.run(&["frobnicate"]).status.code(), Some(2));
}

#[test]
fn the_file_can_come_from_the_environment() {
    let e = Env::new();
    let out = bare(&["init"]).env("AMQHORA_FILE", &e.file).output().unwrap();
    assert_ok(&out, &["init"]);
    assert!(e.file.exists());
    let out = bare(&["info"]).env("AMQHORA_FILE", &e.file).output().unwrap();
    assert_ok(&out, &["info"]);
}

#[test]
fn init_creates_a_container_with_options() {
    let e = Env::new();
    let v = e.json(&["init", "--chunk-size", "1024", "--document-type", "application/x-test", "--created-by", "me"]);
    assert_eq!(v["chunk_size"], 1024);
    assert_eq!(v["document_type"], "application/x-test");
    assert_eq!(v["created_by"], "me");
    let c = e.container();
    assert_eq!(c.info().chunk_size, 1024);
    assert_eq!(c.info().document_type.as_deref(), Some("application/x-test"));
}

#[test]
fn init_writes_the_cli_as_creator_by_default() {
    let e = Env::init();
    assert_eq!(e.container().info().created_by, format!("amqhora-cli {}", env!("CARGO_PKG_VERSION")));
}

#[test]
fn init_fails_if_the_file_exists() {
    let e = Env::init();
    e.fails(&["init"], "EXISTS");
    let other = e.local("plain.txt", b"hello");
    let out = bare(&["-f", other.to_str().unwrap(), "init"]).output().unwrap();
    assert_fails(&out, "EXISTS", &["init"]);
    assert_eq!(std::fs::read(&other).unwrap(), b"hello");
}

#[test]
fn init_rejects_a_bad_chunk_size() {
    let e = Env::new();
    e.fails(&["init", "--chunk-size", "0"], "INVALID_ARGUMENT");
    assert!(!e.file.exists());
}

#[test]
fn info_shows_metadata_and_title_and_purpose() {
    let e = Env::init();
    let c = e.container();
    c.properties().set("title", "Notes ü").unwrap();
    c.properties().set("purpose", "Testing").unwrap();
    let id = c.info().container_id.to_string();
    drop(c);
    let text = e.ok(&["info"]);
    assert!(text.contains(&id) && text.contains("Notes ü") && text.contains("Testing"), "{text}");
    assert!(text.contains("4194304"), "{text}");
    let v = e.json(&["info"]);
    assert_eq!(v["container_id"], id.as_str());
    assert_eq!(v["title"], "Notes ü");
    assert_eq!(v["purpose"], "Testing");
    assert_eq!(v["chunk_size"], 4194304);
    assert!(v["document_type"].is_null());
    let created = v["created_at"].as_str().unwrap();
    assert!(created.len() == 24 && created.ends_with('Z') && created.as_bytes()[10] == b'T', "{created}");
}

// Every value starts in the same column, one space after the longest label.
#[test]
fn info_text_lines_up_its_values() {
    let e = Env::new();
    e.ok(&["init", "--created-by", "tester", "--document-type", "application/x-notes"]);
    let v = e.json(&["info"]);
    let (id, created) = (v["container_id"].as_str().unwrap(), v["created_at"].as_str().unwrap());
    let expected = format!(
        "container id:       {id}\n\
         format version:     1.0\n\
         min reader version: 1.0\n\
         created at:         {created}\n\
         created by:         tester\n\
         document type:      application/x-notes\n\
         chunk size:         4194304\n\
         keys:               none\n"
    );
    assert_eq!(e.ok(&["info"]), expected);
}

// The container file is a host path: messages show it as given, without
// the leading `/` of a container path.
#[test]
fn messages_show_the_container_file_as_given() {
    let e = Env::init();
    let m = e.fails_here(&["init"], "EXISTS");
    assert!(m.starts_with("amqhora: EXISTS: test.amqhora: "), "{m}");
    std::fs::remove_file(&e.file).unwrap();
    let m = e.fails_here(&["info"], "IO");
    assert!(m.starts_with("amqhora: IO: test.amqhora: "), "{m}");
}

#[test]
fn info_without_title_has_nulls() {
    let e = Env::init();
    let v = e.json(&["info"]);
    assert!(v["title"].is_null() && v["purpose"].is_null());
}

#[test]
fn a_missing_container_is_an_error() {
    let e = Env::new();
    e.fails(&["info"], "IO");
}

#[test]
fn a_file_that_is_not_a_container_is_an_error() {
    let e = Env::new();
    std::fs::write(&e.file, vec![b'x'; 4096]).unwrap();
    e.fails(&["ls"], "NOT_A_CONTAINER");
}

#[test]
fn json_errors_go_to_stderr() {
    let e = Env::new();
    let out = e.run(&["--json", "info"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    let v: serde_json::Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(v["error"]["code"], "IO");
    assert!(v["error"]["message"].as_str().unwrap().len() > 3);
}

#[test]
fn help_lists_the_environment_and_every_command_has_an_example() {
    let out = bare(&["--help"]).output().unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("AMQHORA_FILE") && text.contains("AMQHORA_AUTHOR"), "{text}");
    let long = String::from_utf8_lossy(&bare(&["--help"]).output().unwrap().stdout).into_owned();
    assert!(long.contains("only host: and ssh: are known") && long.contains("cp and revert write"), "{long}");
    for cmd in ["init", "info", "ls", "tree", "stat", "cat", "cp", "mv", "mkdir", "rmdir", "rm"] {
        assert!(text.contains(cmd), "{cmd} missing from --help");
        let out = bare(&[cmd, "--help"]).output().unwrap();
        assert!(out.status.success());
        let help = String::from_utf8_lossy(&out.stdout);
        assert!(help.contains("Example"), "{cmd} --help has no example: {help}");
    }
    assert!(!text.contains("  put ") && !text.contains("  get "), "{text}");
    let rm = String::from_utf8_lossy(&bare(&["rm", "--help"]).output().unwrap().stdout).into_owned();
    assert!(rm.contains("trash"), "{rm}");
}

#[test]
fn version_flag() {
    let out = bare(&["--version"]).output().unwrap();
    assert!(String::from_utf8_lossy(&out.stdout).contains(env!("CARGO_PKG_VERSION")));
}

// Messages name nodes by path, never by ID: also the folder a path was
// looked up in.
#[test]
fn messages_name_paths_not_ids() {
    let e = Env::init();
    e.ok(&["mkdir", "/Docs"]);
    let id = e.json(&["stat", "/Docs"])["id"].as_str().unwrap().to_string();
    let err = e.fails(&["stat", "/Docs/nope"], "NOT_FOUND");
    assert_eq!(err.trim_end(), "amqhora: NOT_FOUND: /Docs/nope: no node of that name in /Docs");
    let err = e.fails(&["cp", "/nope/x", "/Docs"], "NOT_FOUND");
    assert!(err.trim_end().ends_with("no node of that name in /") && !err.contains(&id), "{err}");
    let out = e.run(&["--json", "rm", "/Docs/a/b"]);
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("in /Docs\"") && !err.contains(&id), "{err}");
}
