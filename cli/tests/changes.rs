//! cp, mv, rm and rmdir.

mod common;

use amqhora::{FileOptions, Id, VersionOptions};
use common::*;

/// /Docs/, /Docs/Sub/x.txt, /a.txt (two versions), /Other/.
fn sample() -> Env {
    let e = Env::init();
    let c = e.container();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    let sub = c.create_folder(docs, "Sub").unwrap();
    let v = VersionOptions::new;
    c.create_file(sub, "x.txt", FileOptions::new().content(b"x").version(v().media_type("text/plain"))).unwrap();
    let a = c
        .create_file(Id::ROOT, "a.txt", FileOptions::new().content(b"a1").version(v().media_type("text/plain")))
        .unwrap();
    c.set_keep_copies(a, None).unwrap();
    c.write(a, b"a2", v().media_type("text/plain")).unwrap();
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
    // onto an existing file: a new version of it (cp_onto_an_existing_file_writes_a_new_version)
    assert!(e.ok(&["cp", "/a.txt", "/b ü.txt"]).contains("updated /b ü.txt"));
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

/// True if `s` holds something shaped like a UUID (8-4-4-4-12 hex digits).
fn has_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    (0..b.len().saturating_sub(35)).any(|i| {
        b[i..i + 36]
            .iter()
            .enumerate()
            .all(|(j, c)| if [8, 13, 18, 23].contains(&j) { *c == b'-' } else { c.is_ascii_hexdigit() })
    })
}

#[test]
fn errors_name_folders_by_path_not_by_id() {
    let e = sample();
    e.ok(&["cp", "/a.txt", "/Docs/a.txt"]);
    // a new name in another folder, taken there: the folder is shown as /Docs
    let err = e.fails(&["mv", "/Docs/Sub/x.txt", "/Docs/a.txt"], "NAME_TAKEN");
    assert!(!has_uuid(&err), "{err}");
    assert!(err.contains("/Docs"), "{err}");
    // the root is shown as /
    e.ok(&["cp", "/Docs/a.txt", "/b.txt"]);
    let err = e.fails(&["mv", "/b.txt", "/a.txt"], "NAME_TAKEN");
    assert!(!has_uuid(&err), "{err}");
    // the same with --json
    let out = e.run(&["--json", "mv", "/b.txt", "/a.txt"]);
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("NAME_TAKEN") && !has_uuid(&err), "{err}");
}

#[test]
fn cp_onto_itself_says_so_and_changes_nothing() {
    let e = sample();
    let before = e.ok(&["ls", "-a", "/"]);
    let cases: [&[&str]; 4] = [
        &["cp", "/a.txt", "/a.txt"],
        &["cp", "a.txt", "/a.txt"],
        &["cp", "/a.txt", "/"],
        &["cp", "-r", "/Docs/Sub", "/Docs"],
    ];
    for args in cases {
        let err = e.fails(args, "SAME_FILE");
        assert!(err.contains("same"), "{args:?}: {err}");
        assert!(!has_uuid(&err), "{err}");
    }
    assert_eq!(e.ok(&["ls", "-a", "/"]), before);
    assert_eq!(e.ok(&["ls", "-a", "/Docs"]), "Sub/\n");
}

#[test]
fn cp_of_a_folder_into_itself_copies_it_as_it_was() {
    let e = sample();
    e.ok(&["cp", "-r", "/Docs", "/Docs"]);
    assert_eq!(e.ok(&["ls", "/Docs"]), "Docs/\nSub/\n");
    assert_eq!(e.ok(&["ls", "/Docs/Docs"]), "Sub/\n");
}

#[test]
fn cp_onto_an_existing_file_writes_a_new_version() {
    let e = sample();
    e.ok(&["cp", "/Docs/Sub/x.txt", "/b.txt"]);
    let id_before = id(&e, "/b.txt");
    // a.txt holds "a2"; b.txt holds "x"
    let out = e.ok(&["cp", "-m", "from a", "--author", "Jo", "/a.txt", "/b.txt"]);
    assert!(out.contains("/b.txt") && out.contains("version 2"), "{out}");
    assert_eq!(e.ok(&["cat", "/b.txt"]), "a2");
    assert_eq!(id(&e, "/b.txt"), id_before, "the same file, not a new one");
    let stat = e.json(&["stat", "/b.txt"]);
    assert_eq!(stat["head"]["label"], "2", "{stat}");
    assert_eq!(stat["head"]["comment"], "from a", "{stat}");
    assert_eq!(stat["head"]["author"], "Jo", "{stat}");
    // the source is unchanged
    assert_eq!(e.ok(&["cat", "/a.txt"]), "a2");
}

#[test]
fn cp_into_a_folder_replaces_a_file_of_the_same_name() {
    let e = sample();
    e.ok(&["cp", "/a.txt", "/Other/"]);
    e.ok(&["cp", "/Docs/Sub/x.txt", "/x.txt"]);
    e.ok(&["mv", "/x.txt", "/a2.txt"]);
    // /Other/a.txt exists: a second cp into /Other/ makes a version, not NAME_TAKEN
    e.ok(&["cp", "/a.txt", "/Other/"]);
    assert_eq!(e.json(&["stat", "/Other/a.txt"])["head"]["label"], "2");
}

#[test]
fn cp_onto_an_existing_file_with_json_reports_the_version() {
    let e = sample();
    e.ok(&["cp", "/Docs/Sub/x.txt", "/b.txt"]);
    let j = e.json(&["cp", "/a.txt", "/b.txt"]);
    let f = &j["files"][0];
    assert_eq!(f["action"], "updated", "{j}");
    assert_eq!(f["path"], "/b.txt", "{j}");
    assert_eq!(f["version"], "2", "{j}");
}

#[test]
fn cp_of_a_folder_onto_a_file_fails_and_changes_nothing() {
    let e = sample();
    e.fails(&["cp", "-r", "/Docs", "/a.txt"], "NOT_A_FOLDER");
    assert_eq!(e.ok(&["cat", "/a.txt"]), "a2");
}

#[test]
fn cp_onto_a_file_that_keeps_its_versions_keeps_the_old_content() {
    let e = sample();
    e.ok(&["cp", "/Docs/Sub/x.txt", "/b.txt"]);
    let c = e.container();
    let b = c.node_at("b.txt").unwrap().id;
    c.set_keep_copies(b, None).unwrap();
    drop(c);
    e.ok(&["cp", "/a.txt", "/b.txt"]);
    assert_eq!(e.json(&["stat", "/b.txt"])["versions"], 2);
}

// A copy onto a node of the name that cannot take it: the name is taken.
#[test]
fn copy_onto_what_cannot_take_it() {
    let e = Env::init();
    e.ok(&["mkdir", "-p", "/A", "/B/A"]);
    let err = e.fails(&["cp", "-r", "/A", "/B"], "NAME_TAKEN");
    assert!(err.contains("/B/A"), "{err}");
    let local = e.local("f.txt", b"x");
    e.ok(&["cp", &host(&local), "/C"]);
    e.fails(&["cp", "-r", "/A", "/C"], "NOT_A_FOLDER");
    e.ok(&["cp", &host(&local), "/B/f"]);
    e.ok(&["mkdir", "/D"]);
    e.ok(&["mkdir", "/D/f"]);
    e.fails(&["cp", "/B/f", "/D"], "NAME_TAKEN");
}

// A file without content onto a file: the target gets an empty version with
// its own media type, and the usual comment and author. Onto an empty head
// it is the same content; onto a file without content nothing changes.
#[test]
fn cp_of_a_file_without_content_onto_a_file() {
    let e = Env::init();
    let local = e.local("f.txt", b"text");
    e.ok(&["cp", &host(&local), "/f.txt"]);
    let c = e.container();
    c.create_file(amqhora::Id::ROOT, "empty", FileOptions::new()).unwrap();
    c.create_file(amqhora::Id::ROOT, "other", FileOptions::new()).unwrap();
    drop(c);
    let out = e.ok(&["cp", "-m", "cleared", "--author", "Ann", "/empty", "/f.txt"]);
    assert_eq!(out, "updated /f.txt: version 2, 0 bytes\n");
    let st = e.json(&["stat", "/f.txt"]);
    assert_eq!(st["head"]["size"], 0);
    assert_eq!(st["head"]["media_type"], "text/plain");
    assert_eq!(st["head"]["comment"], "cleared");
    assert_eq!(st["head"]["author"], "Ann");
    assert_eq!(e.ok(&["cat", "/f.txt"]), "");
    // the head is empty already: a version with the same content
    let j = e.json(&["cp", "/empty", "/f.txt"]);
    let f = &j["files"][0];
    assert_eq!(f["action"], "updated");
    assert_eq!(f["version"], "3");
    assert_eq!(f["size"], 0);
    assert_eq!(f["media_type"], "text/plain");
    assert_eq!(f["same_content"], true);
    assert_eq!(e.ok(&["cp", "/empty", "/f.txt"]), "updated /f.txt: version 4, 0 bytes (same content as before)\n");
    // neither has content: nothing changes
    let before = e.json(&["stat", "/other"]);
    assert_eq!(e.ok(&["cp", "/empty", "/other"]), "unchanged /other: neither file has content\n");
    let j = e.json(&["cp", "/empty", "/other"]);
    assert_eq!(j["files"][0]["action"], "unchanged");
    assert_eq!(j["files"][0]["path"], "/other");
    assert_eq!(e.json(&["stat", "/other"]), before);
}
