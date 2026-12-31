//! Sealed values in the app's own tables.

use amqhora::rusqlite::Connection;
use amqhora::testing::OpenOptionsExt;
use amqhora::{Code, Container, CreateOptions, Error, KeyPart, OpenOptions};

const TABLES: &str = "
    CREATE TABLE x_acme_notes (id BLOB PRIMARY KEY, title TEXT, body BLOB) STRICT;
    CREATE TABLE x_other_log (day TEXT, seq INTEGER, a ANY, \"odd \"\"name\" BLOB, PRIMARY KEY (seq, day)) STRICT;
    CREATE TABLE x_acme_loose (id INTEGER PRIMARY KEY, body BLOB);
    CREATE TABLE x_acme_real (id REAL PRIMARY KEY, body BLOB) STRICT;
    CREATE VIRTUAL TABLE x_acme_find USING fts5(t);";

fn setup() -> (tempfile::TempDir, Container, Connection) {
    let dir = tempfile::tempdir().unwrap();
    let options = CreateOptions::from(OpenOptions::new().argon2(8, 1));
    let c = Container::create(dir.path().join("a.amqhora"), options).unwrap();
    let app = c.open_app_connection().unwrap();
    app.execute_batch(TABLES).unwrap();
    (dir, c, app)
}

fn bytes(app: &Connection, sql: &str) -> Vec<u8> {
    app.query_row(sql, [], |r| r.get(0)).unwrap()
}

const NOTE: [KeyPart<'static>; 1] = [KeyPart::Blob(b"n1")];

#[test]
fn a_value_opens_only_in_its_place() {
    let (_dir, c, _app) = setup();
    c.encryption().add_password("pw", "").unwrap();
    let e = c.encryption();
    let sealed = e.seal_value("x_acme_notes", "body", &NOTE, b"secret").unwrap();
    assert!(!sealed.windows(6).any(|w| w == b"secret"));
    assert_eq!(e.open_value("x_acme_notes", "body", &NOTE, &sealed).unwrap(), b"secret");
    assert_ne!(e.seal_value("x_acme_notes", "body", &NOTE, b"secret").unwrap(), sealed);
    let empty = e.seal_value("x_acme_notes", "body", &NOTE, b"").unwrap();
    assert_eq!(e.open_value("x_acme_notes", "body", &NOTE, &empty).unwrap(), b"");
    let mut damaged = sealed.clone();
    *damaged.last_mut().unwrap() ^= 1;
    for (table, column, row, value) in [
        ("x_acme_notes", "body", KeyPart::Blob(b"n2"), &sealed),
        ("x_acme_notes", "body", KeyPart::Text("n1"), &sealed),
        ("x_acme_notes", "title", NOTE[0], &sealed),
        ("x_acme_other", "body", NOTE[0], &sealed),
        ("x_acme_notes", "body", NOTE[0], &damaged),
        ("x_acme_notes", "body", NOTE[0], &Vec::new()),
    ] {
        assert!(e.open_value(table, column, &[row], value).unwrap_err().is(Code::Corrupt), "{table}.{column} {row:?}");
    }
}

#[test]
fn it_needs_the_key_and_a_table_a_rekey_can_search() {
    let (_dir, c, app) = setup();
    let e = c.encryption();
    let seal = |table: &str, column: &str, row: &[KeyPart<'_>]| e.seal_value(table, column, row, b"x");
    assert!(seal("x_acme_notes", "body", &NOTE).unwrap_err().is(Code::NotEncrypted));
    e.add_password("pw", "").unwrap();
    let sealed = seal("x_acme_notes", "body", &NOTE).unwrap();
    for name in ["nodes", "x_", "X_acme", "sqlite_schema"] {
        assert!(seal(name, "name", &NOTE).unwrap_err().is(Code::InvalidTable), "{name}");
        assert!(e.open_value(name, "name", &NOTE, &sealed).unwrap_err().is(Code::InvalidTable), "{name}");
    }
    let number = [KeyPart::Integer(1)];
    for (table, column, row) in [
        ("x_acme_none", "body", &NOTE[..]),
        ("x_acme_loose", "body", &number),
        ("x_acme_real", "body", &number),
        ("x_acme_find", "t", &number),
        ("x_acme_notes", "title", &NOTE),
        ("x_acme_notes", "id", &NOTE),
        ("x_acme_notes", "gone", &NOTE),
        ("x_acme_notes", "body", &number),
        ("x_acme_notes", "body", &[]),
        ("x_other_log", "a", &[KeyPart::Text("d"), KeyPart::Integer(1)]),
    ] {
        assert!(matches!(seal(table, column, row), Err(Error::InvalidArgument(_))), "{table}.{column} {row:?}");
    }
    // a table the app has just created is usable at once
    app.execute_batch("CREATE TABLE x_acme_late (id INTEGER PRIMARY KEY, body BLOB) STRICT").unwrap();
    seal("x_acme_late", "body", &number).unwrap();
    e.lock();
    assert!(seal("x_acme_notes", "body", &NOTE).unwrap_err().is(Code::Locked));
    assert!(e.open_value("x_acme_notes", "body", &NOTE, &sealed).unwrap_err().is(Code::Locked));
}

#[test]
fn a_rekey_seals_the_values_of_every_app_again() {
    let (dir, c, app) = setup();
    let e = c.encryption();
    e.add_password("old", "").unwrap();
    let store = |id: &[u8], text: &[u8]| {
        let sealed = e.seal_value("x_acme_notes", "body", &[KeyPart::Blob(id)], text).unwrap();
        app.execute("INSERT INTO x_acme_notes VALUES (?, 't', ?)", (id, sealed)).unwrap();
    };
    store(b"n1", b"one");
    store(b"n2", b"");
    app.execute("INSERT INTO x_acme_notes VALUES (x'03', 't', zeroblob(80)), (x'04', 't', NULL)", []).unwrap();
    // the key's order is not that of the columns
    let row = [KeyPart::Integer(-5), KeyPart::Text("mon")];
    let a = e.seal_value("x_other_log", "a", &row, b"any").unwrap();
    let odd = e.seal_value("x_other_log", "odd \"name", &row, b"odd").unwrap();
    app.execute("INSERT INTO x_other_log VALUES ('mon', -5, ?, ?), ('tue', 1, 'text', NULL)", (&a, &odd)).unwrap();
    let before = bytes(&app, "SELECT body FROM x_acme_notes WHERE id = x'6e31'");

    // a program that knows nothing of the tables
    let path = dir.path().join("a.amqhora");
    let other = Container::open(&path, OpenOptions::new().argon2(8, 1)).unwrap();
    other.encryption().unlock("old").unwrap();
    other.encryption().rekey_with_password("new", "").unwrap();

    assert!(e.open_value("x_acme_notes", "body", &NOTE, &before).unwrap_err().is(Code::Locked));
    e.unlock("new").unwrap();
    assert!(e.open_value("x_acme_notes", "body", &NOTE, &before).unwrap_err().is(Code::Corrupt));
    let after = bytes(&app, "SELECT body FROM x_acme_notes WHERE id = x'6e31'");
    assert_eq!(e.open_value("x_acme_notes", "body", &NOTE, &after).unwrap(), b"one");
    let after = bytes(&app, "SELECT body FROM x_acme_notes WHERE id = x'6e32'");
    assert_eq!(e.open_value("x_acme_notes", "body", &[KeyPart::Blob(b"n2")], &after).unwrap(), b"");
    assert_eq!(bytes(&app, "SELECT body FROM x_acme_notes WHERE id = x'03'"), [0; 80]);
    let after = bytes(&app, "SELECT a FROM x_other_log WHERE seq = -5");
    assert_eq!(e.open_value("x_other_log", "a", &row, &after).unwrap(), b"any");
    let after = bytes(&app, "SELECT \"odd \"\"name\" FROM x_other_log WHERE seq = -5");
    assert_eq!(e.open_value("x_other_log", "odd \"name", &row, &after).unwrap(), b"odd");
}

#[test]
fn a_rekey_changes_nothing_if_a_value_does_not_open() {
    let (_dir, c, app) = setup();
    let e = c.encryption();
    e.add_password("old", "").unwrap();
    let sealed = e.seal_value("x_acme_notes", "body", &NOTE, b"one").unwrap();
    app.execute("INSERT INTO x_acme_notes VALUES (x'6e31', 't', ?1), (x'99', 't', ?1)", [&sealed]).unwrap();
    let error = e.rekey_with_password("new", "").unwrap_err();
    assert!(error.is(Code::Corrupt) && error.to_string().contains("x_acme_notes.body"), "{error}");
    assert_eq!(bytes(&app, "SELECT body FROM x_acme_notes WHERE id = x'6e31'"), sealed);
    e.lock();
    e.unlock("old").unwrap();
    assert_eq!(e.open_value("x_acme_notes", "body", &NOTE, &sealed).unwrap(), b"one");
}

// Sealing inside the app's write transaction keeps a rekey out until the
// value is stored.
#[test]
fn a_rekey_waits_for_a_value_that_is_being_stored() {
    let (_dir, c, app) = setup();
    let e = c.encryption();
    e.add_password("old", "").unwrap();
    app.execute_batch("BEGIN IMMEDIATE").unwrap();
    let sealed = e.seal_value("x_acme_notes", "body", &NOTE, b"one").unwrap();
    std::thread::scope(|s| {
        let rekey = s.spawn(|| c.encryption().rekey_with_password("new", "").unwrap());
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert!(!rekey.is_finished());
        app.execute("INSERT INTO x_acme_notes VALUES (x'6e31', 't', ?)", [&sealed]).unwrap();
        app.execute_batch("COMMIT").unwrap();
        rekey.join().unwrap();
    });
    let after = bytes(&app, "SELECT body FROM x_acme_notes");
    assert_ne!(after, sealed);
    assert_eq!(e.open_value("x_acme_notes", "body", &NOTE, &after).unwrap(), b"one");
}
