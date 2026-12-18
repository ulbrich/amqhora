//! check, repair, compact, clean-copy and backup.

mod common;

use std::fs;

use common::*;

/// Runs a command that reports problems: exit code 1, the report on stdout,
/// `PROBLEMS_FOUND` on stderr. Returns stdout.
fn finds_problems(e: &Env, args: &[&str]) -> String {
    let out = e.run(args);
    let err = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(1), "{args:?}: {err}");
    assert!(err.starts_with("amqhora: PROBLEMS_FOUND: "), "{args:?}: {err}");
    String::from_utf8(out.stdout).unwrap()
}

/// The names of the files in the environment's directory.
fn files(e: &Env) -> Vec<String> {
    let mut names: Vec<String> =
        fs::read_dir(e.dir.path()).unwrap().map(|d| d.unwrap().file_name().to_string_lossy().into_owned()).collect();
    names.sort();
    names
}

#[test]
fn check_of_a_healthy_container() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("a.txt", b"a")), "/a.txt"]);
    assert_eq!(e.ok(&["check"]), "no problems\n");
    assert_eq!(e.ok(&["check", "--content"]), "no problems\n");
    assert_eq!(e.json(&["check"]), serde_json::json!({"problems": [], "ok": true}));
}

// What an app's own connection gets wrong is reported, and repair leaves it.
#[test]
fn check_reports_app_tables_that_break_r12() {
    let e = Env::init();
    {
        let c = e.container();
        c.extensions().register("x_tasks", "One row per task", "").unwrap();
        let db = c.open_app_connection().unwrap();
        db.execute_batch(
            "CREATE TABLE x_tasks (node BLOB REFERENCES nodes ON DELETE CASCADE);
             CREATE TABLE x_notes (version BLOB REFERENCES versions(id));",
        )
        .unwrap();
    }
    let want = "unregistered_extension_table: table x_notes\n\
                extension_foreign_key: table x_notes: foreign key (version) to versions\n";
    assert_eq!(finds_problems(&e, &["check"]), want);
    assert_eq!(finds_problems(&e, &["repair"]), want);
    let out = e.run(&["--json", "check"]);
    let doc: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(doc["ok"], false);
    assert_eq!(
        doc["problems"][0],
        serde_json::json!({"kind": "unregistered_extension_table", "detail": "table x_notes"})
    );
    let err: serde_json::Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(err["error"]["code"], "PROBLEMS_FOUND");
}

#[test]
fn repair_creates_a_missing_index() {
    let e = Env::init();
    rusqlite::Connection::open(&e.file).unwrap().execute_batch("DROP INDEX nodes_head").unwrap();
    assert_eq!(finds_problems(&e, &["check"]), "missing_index: index nodes_head\n");
    assert_eq!(e.ok(&["repair"]), "no problems\n");
    assert_eq!(e.ok(&["check"]), "no problems\n");
}

#[test]
fn compact_reports_what_it_freed() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("big.bin", &vec![7u8; 1 << 20])), "/big.bin"]);
    e.ok(&["rm", "/big.bin"]);
    let freed = e.json(&["compact"])["freed"].as_u64().unwrap();
    assert!(e.ok(&["compact"]).starts_with("freed "), "{freed}");
}

#[test]
fn clean_copy_leaves_out_the_trash_and_history() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("a.txt", b"one")), "/a.txt"]);
    e.ok(&["cp", &host(e.local("b.txt", b"gone")), "/b.txt"]);
    e.ok(&["rm", "/b.txt"]);
    let copy = e.path("copy.amqhora");
    let doc = e.json(&["clean-copy", copy.to_str().unwrap()]);
    assert_eq!(doc["file"], copy.display().to_string());
    assert_eq!(doc["size"], fs::metadata(&copy).unwrap().len());
    let other = Env { dir: tempfile::tempdir().unwrap(), file: copy.clone() };
    assert_eq!(other.ok(&["ls", "-a"]), "a.txt\n");
    assert_eq!(other.ok(&["cat", "/a.txt"]), "one");
    assert_ne!(other.json(&["info"])["container_id"], e.json(&["info"])["container_id"]);
    e.fails(&["clean-copy", copy.to_str().unwrap()], "EXISTS");
}

// Never onto the container or a file SQLite would take as one of its own.
#[test]
fn copies_never_go_onto_the_container() {
    let e = Env::init();
    let before = fs::read(&e.file).unwrap();
    for command in ["clean-copy", "backup"] {
        e.fails(&[command, e.file.to_str().unwrap()], "SAME_FILE");
        e.fails(&[command, &format!("{}-journal", e.file.display())], "SAME_FILE");
        e.fails(&[command, &format!("{}-wal", e.file.display())], "SAME_FILE");
    }
    assert_eq!(fs::read(&e.file).unwrap(), before);
    assert_eq!(files(&e), ["test.amqhora"]);
}

// A backup is a complete copy at rest (journal mode DELETE), also of a
// container in WAL mode that another connection has open meanwhile.
#[test]
fn backup_of_a_container_in_use() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("a.txt", b"one")), "/a.txt"]);
    e.ok(&["rm", "/a.txt"]);
    fs::remove_file(e.path("a.txt")).unwrap();
    let app = rusqlite::Connection::open(&e.file).unwrap();
    let mode: String = app.query_row("PRAGMA journal_mode = WAL", [], |r| r.get(0)).unwrap();
    assert_eq!(mode, "wal");
    app.execute_batch("CREATE TABLE x_log (line TEXT); INSERT INTO x_log VALUES ('kept');").unwrap();
    let copy = e.path("backup.amqhora");
    assert_eq!(
        e.ok(&["backup", copy.to_str().unwrap()]),
        format!("wrote {} ({} bytes)\n", copy.display(), fs::metadata(&copy).unwrap().len())
    );
    let db = rusqlite::Connection::open(&copy).unwrap();
    let get = |sql: &str| db.query_row(sql, [], |r| r.get::<_, String>(0)).unwrap();
    assert_eq!(get("PRAGMA journal_mode"), "delete");
    assert_eq!(get("SELECT CAST(auto_vacuum AS TEXT) FROM pragma_auto_vacuum"), "2");
    assert_eq!(get("SELECT line FROM x_log"), "kept");
    drop(db);
    let other = Env { dir: tempfile::tempdir().unwrap(), file: copy.clone() };
    assert_eq!(other.ok(&["ls", "-a"]), "a.txt (in trash)\n");
    assert_eq!(other.json(&["info"])["container_id"], e.json(&["info"])["container_id"]);
    e.fails(&["backup", copy.to_str().unwrap()], "EXISTS");
    drop(app);
    let mut left = files(&e);
    left.retain(|n| !n.starts_with("test.amqhora"));
    assert_eq!(left, ["backup.amqhora"], "something was left behind");
}

// A backup that fails leaves nothing behind.
#[test]
fn backup_that_fails_leaves_nothing() {
    let e = Env::init();
    let missing = e.path("no/such/dir/backup.amqhora");
    let out = e.run(&["backup", missing.to_str().unwrap()]);
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(files(&e), ["test.amqhora"]);
}

// SQLite takes the path of the copy as UTF-8: a backup into a directory
// whose path is not (where the file system allows one) fails once it holds
// the place of the target and a temporary file next to it, and removes
// both again.
#[cfg(target_os = "linux")]
#[test]
fn backup_into_a_directory_that_is_not_utf8_leaves_nothing() {
    use std::os::unix::ffi::OsStrExt;
    let e = Env::init();
    let dir = e.dir.path().join(std::ffi::OsStr::from_bytes(b"in-\xff"));
    fs::create_dir(&dir).unwrap();
    let out = e.cmd(&["backup"]).arg(dir.join("backup.amqhora")).output().unwrap();
    assert_fails(&out, "IO", &["backup"]);
    assert!(String::from_utf8_lossy(&out.stderr).contains("not UTF-8"));
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 0, "something was left behind");
}
