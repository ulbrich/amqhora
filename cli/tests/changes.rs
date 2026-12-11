//! cp, mv, rm and rmdir.

mod common;

use amqhora::{Id, NodeOptions, VersionOptions};
use common::*;

/// /Docs/, /Docs/Sub/x.txt, /a.txt (two versions), /Other/.
fn sample() -> Env {
    let e = Env::init();
    let c = e.container();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    let sub = c.create_folder(docs, "Sub").unwrap();
    let n = NodeOptions::new;
    let v = VersionOptions::new;
    c.create_file_with_content(sub, "x.txt", b"x", "text/plain", n(), v()).unwrap();
    let a = c.create_file_with_content(Id::ROOT, "a.txt", b"a1", "text/plain", n(), v()).unwrap();
    c.set_keep_copies(a, None).unwrap();
    c.write(a, b"a2", "text/plain", v()).unwrap();
    c.create_folder(Id::ROOT, "Other").unwrap();
    e
}

fn id(e: &Env, path: &str) -> String {
    e.json(&["stat", path])["id"].as_str().unwrap().to_string()
}

#[test]
fn cp_into_a_folder_or_to_a_new_name() {
    let e = sample();
    let v = e.json(&["cp", "/a.txt", "/Docs"]);
    let f = &v["files"][0];
    assert_eq!(f["source"], "/a.txt");
    assert_eq!(f["path"], "/Docs/a.txt");
    assert_ne!(f["id"].as_str().unwrap(), id(&e, "/a.txt"));
    assert_eq!(e.ok(&["cat", "/Docs/a.txt"]), "a2");
    assert_eq!(e.json(&["stat", "/Docs/a.txt"])["versions"], 1, "a copy has no history");
    e.ok(&["cp", "/a.txt", "/b ü.txt"]);
    e.ok(&["cp", "a.txt", "Other/c.txt"]);
    assert_eq!(e.ok(&["cat", "/Other/c.txt"]), "a2");
    e.fails(&["cp", "/a.txt", "/b ü.txt"], "NAME_TAKEN");
    e.fails(&["cp", "/a.txt", "/Nope/c.txt"], "NOT_FOUND");
    e.fails(&["cp", "/nope", "/c"], "NOT_FOUND");
    e.fails(&["cp", "/a.txt", "/a.txt/c"], "NOT_A_FOLDER");
}

#[test]
fn cp_needs_r_for_folders() {
    let e = sample();
    e.fails(&["cp", "/Docs", "/Copy"], "IS_A_FOLDER");
    e.ok(&["cp", "-r", "/Docs", "/Copy"]);
    assert_eq!(e.ok(&["cat", "/Copy/Sub/x.txt"]), "x");
    e.ok(&["cp", "-r", "/Docs", "/Other"]);
    assert_eq!(e.ok(&["cat", "/Other/Docs/Sub/x.txt"]), "x");
    // several sources need a folder
    let v = e.json(&["cp", "-r", "/a.txt", "/Docs", "/Copy/Sub"]);
    assert_eq!(v["files"][1]["path"], "/Copy/Sub/Docs");
    e.fails(&["cp", "/a.txt", "/a.txt", "/a.txt"], "NOT_A_FOLDER");
    e.fails(&["cp", "/a.txt", "/a.txt", "/Nope"], "NOT_FOUND");
}

#[test]
fn mv_renames_and_moves() {
    let e = sample();
    let a = id(&e, "/a.txt");
    e.ok(&["mv", "/a.txt", "/b.txt"]);
    assert_eq!(id(&e, "/b.txt"), a);
    let v = e.json(&["mv", "/b.txt", "/Docs"]);
    assert_eq!((v["source"].as_str(), v["path"].as_str()), (Some("/b.txt"), Some("/Docs/b.txt")));
    assert_eq!(v["id"], a.as_str());
    e.ok(&["mv", "/Docs/b.txt", "/Other/ü c.txt"]);
    assert_eq!(id(&e, "/Other/ü c.txt"), a);
    assert_eq!(e.json(&["stat", "/Other/ü c.txt"])["versions"], 2, "moving keeps the history");
    e.ok(&["mv", "/Docs", "/Other/"]);
    assert_eq!(e.ok(&["cat", "/Other/Docs/Sub/x.txt"]), "x");
}

#[test]
fn mv_to_a_new_name_in_another_folder_is_one_change() {
    let e = Env::init();
    e.ok(&["mkdir", "/x", "/y", "/x/z"]);
    for p in ["/x/n", "/y/n", "/y/j"] {
        assert_ok(&e.run_in(&["cp", "host:-", p], p.as_bytes()), &["cp"]);
    }
    // only the target folder matters: the old name is taken there, the new
    // one in the old folder
    e.ok(&["mv", "/x/n", "/y/z"]);
    assert_eq!(e.ok(&["cat", "/y/z"]), "/x/n");
    assert_eq!(e.ok(&["ls", "/x"]), "z/\n");
    assert_eq!(e.ok(&["ls", "/y"]), "j\nn\nz\n");
    // a failure changes nothing, with the library's error code
    e.fails(&["mv", "/y/z", "/x/z/sub/w"], "NOT_FOUND");
    e.fails(&["mv", "/y/z", "/y/j"], "NAME_TAKEN");
    e.fails(&["mv", "/x", "/x/z/w"], "CYCLE");
    e.fails(&["mv", "/y/z", "/x/bad\u{7f}"], "INVALID_NAME");
    assert_eq!(e.ok(&["ls", "/x"]), "z/\n");
    assert_eq!(e.ok(&["ls", "/y"]), "j\nn\nz\n");
    assert_eq!(e.ok(&["cat", "/y/z"]), "/x/n");
}

#[test]
fn mv_errors_change_nothing() {
    let e = sample();
    e.fails(&["mv", "/a.txt", "/Docs/Sub/x.txt"], "NAME_TAKEN");
    e.fails(&["mv", "/Docs", "/Docs/Sub"], "CYCLE");
    e.fails(&["mv", "/", "/Other"], "IS_ROOT");
    e.fails(&["mv", "/nope", "/Other"], "NOT_FOUND");
    e.fails(&["mv", "/a.txt", "/Nope/b"], "NOT_FOUND");
    e.fails(&["mv", "/a.txt", "/bad\u{7f}"], "INVALID_NAME");
    assert_eq!(e.ok(&["ls"]), "Docs/\nOther/\na.txt\n");
}

#[test]
fn rm_moves_files_to_the_trash() {
    let e = sample();
    let v = e.json(&["rm", "/a.txt"]);
    assert_eq!(v["trashed"][0]["path"], "/a.txt");
    assert_eq!(e.ok(&["ls", "-a"]), "Docs/\nOther/\na.txt (in trash)\n");
    let c = e.container();
    let a = c.all_children(Id::ROOT).unwrap().into_iter().find(|n| n.name_or_empty() == "a.txt").unwrap();
    assert!(c.trash().contains(a.id).unwrap());
    assert_eq!(c.versions(a.id).unwrap().len(), 2, "nothing is deleted for good");
    drop(c);
    e.fails(&["rm", "/a.txt"], "NOT_FOUND");
}

#[test]
fn rm_needs_r_for_folders_and_f_for_missing() {
    let e = sample();
    e.fails(&["rm", "/Docs"], "IS_A_FOLDER");
    e.ok(&["rm", "-r", "/Docs"]);
    assert_eq!(e.ok(&["ls"]), "Other/\na.txt\n");
    e.fails(&["rm", "/nope", "/a.txt"], "NOT_FOUND");
    assert_eq!(e.ok(&["ls"]), "Other/\na.txt\n", "rm stops at the first error");
    let v = e.json(&["rm", "-f", "/nope", "/a.txt"]);
    assert_eq!(v["missing"][0], "/nope");
    assert_eq!(v["trashed"][0]["path"], "/a.txt");
    e.fails(&["rm", "-r", "/"], "IS_ROOT");
}

#[test]
fn rm_of_a_protected_node_fails() {
    let e = sample();
    let c = e.container();
    c.set_deletable(c.node_at("Docs/Sub/x.txt").unwrap().id, false).unwrap();
    drop(c);
    e.fails(&["rm", "/Docs/Sub/x.txt"], "NOT_DELETABLE");
    e.fails(&["rm", "-rf", "/Docs"], "NOT_DELETABLE");
}

#[test]
fn rmdir_trashes_only_empty_folders() {
    let e = sample();
    e.fails(&["rmdir", "/Docs/Sub"], "NOT_EMPTY");
    e.fails(&["rmdir", "/a.txt"], "NOT_A_FOLDER");
    e.fails(&["rmdir", "/"], "IS_ROOT");
    e.fails(&["rmdir", "/nope"], "NOT_FOUND");
    e.ok(&["rm", "/Docs/Sub/x.txt"]);
    let v = e.json(&["rmdir", "/Docs/Sub", "/Other"]);
    assert_eq!(v["trashed"][1]["path"], "/Other");
    assert_eq!(e.ok(&["ls", "-a", "/Docs"]), "Sub/ (in trash)\n");
    assert_eq!(e.ok(&["ls", "-a"]), "Docs/\nOther/ (in trash)\na.txt\n");
}
