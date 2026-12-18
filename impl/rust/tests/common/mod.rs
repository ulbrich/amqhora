//! Helpers of the integration tests.
#![allow(dead_code)]

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};

use amqhora::testing::OpenOptionsExt;
use amqhora::{Clock, Code, Container, CreateOptions, Id, IdSource, OpenOptions, OsRandom, RandomSource};

/// A temporary directory with a container file name in it.
pub struct TempPath {
    pub dir: tempfile::TempDir,
    pub path: PathBuf,
}

pub fn temp_path(name: &str) -> TempPath {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join(name);
    TempPath { dir, path }
}

/// A new container in a temporary file; keep the TempPath alive.
pub fn new_container() -> (Container, TempPath) {
    let t = temp_path("test.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    (c, t)
}

/// A new container at `path`, closed at once.
pub fn create_closed(path: &Path) {
    Container::create(path, CreateOptions::new()).unwrap().close().unwrap();
}

pub fn open(path: &Path) -> amqhora::Result<Container> {
    Container::open(path, OpenOptions::new())
}

/// Changes a container behind the library's back.
pub fn raw_sql(path: &Path, sql: &str) {
    let db = rusqlite::Connection::open(path).unwrap();
    // as SQLite does by default; the bundled library turns them on
    db.execute_batch("PRAGMA foreign_keys = OFF").unwrap();
    db.execute_batch(sql).unwrap();
}

/// A clock that always gives the same time.
pub struct FixedClock(pub i64);

impl Clock for FixedClock {
    fn now_millis(&self) -> i64 {
        self.0
    }
}

/// A clock that panics while `panics` is set.
#[derive(Default)]
pub struct PanicClock {
    pub panics: AtomicBool,
    pub ms: AtomicI64,
}

impl Clock for PanicClock {
    fn now_millis(&self) -> i64 {
        if self.panics.load(Ordering::SeqCst) {
            panic!("clock");
        }
        self.ms.load(Ordering::SeqCst)
    }
}

/// The code of a failed result; a panic for success or another error.
pub fn code<T: std::fmt::Debug>(r: amqhora::Result<T>) -> Code {
    match r {
        Ok(v) => panic!("succeeded: {v:?}"),
        Err(e) => e.code().unwrap_or_else(|| panic!("not a format error: {e}")),
    }
}

/// Open options with a cheap Argon2id cost.
pub fn cheap_open() -> OpenOptions {
    OpenOptions::new().argon2(8, 1)
}

/// Options with a cheap Argon2id cost and the given chunk size.
pub fn cheap(chunk_size: u64) -> CreateOptions {
    CreateOptions::from(cheap_open()).chunk_size(chunk_size)
}

/// Opens with a cheap Argon2id cost.
pub fn open_cheap(path: &Path) -> Container {
    Container::open(path, cheap_open()).unwrap()
}

/// Bytes from hex digits.
pub fn unhex(s: &str) -> Vec<u8> {
    assert!(s.len().is_multiple_of(2), "odd hex {s:?}");
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).expect("hex")).collect()
}

/// Bytes as lowercase hex digits.
pub fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

/// A clock the test sets before every step.
#[derive(Default)]
pub struct ScriptedClock(pub AtomicI64);

impl Clock for ScriptedClock {
    fn now_millis(&self) -> i64 {
        self.0.load(Ordering::SeqCst)
    }
}

/// Hands out exactly the IDs the test queues. With `root_when_empty`, as for
/// copies, a missing ID is the root's, as in the model.
#[derive(Default)]
pub struct ScriptedIds {
    pub queue: Mutex<VecDeque<Id>>,
    pub root_when_empty: AtomicBool,
}

impl ScriptedIds {
    pub fn push(&self, id: Id) {
        self.queue.lock().unwrap().push_back(id);
    }

    pub fn reset(&self) {
        self.queue.lock().unwrap().clear();
        self.root_when_empty.store(false, Ordering::SeqCst);
    }
}

impl IdSource for ScriptedIds {
    fn next_id(&self) -> Id {
        match self.queue.lock().unwrap().pop_front() {
            Some(id) => id,
            None if self.root_when_empty.load(Ordering::SeqCst) => Id::ROOT,
            None => panic!("the test did not provide an ID"),
        }
    }
}

/// Gives the bytes the test queues first, then random ones; after
/// [`ScriptedRandom::start_step`], those of the deterministic stream of the
/// step instead (conformance/README.md): SHA-256 of the step's number and a
/// block counter, 8 bytes big-endian each.
#[derive(Default)]
pub struct ScriptedRandom(Mutex<VecDeque<Vec<u8>>>, Mutex<Option<Stream>>);

/// The deterministic stream of a step: its number, the next block, and what
/// is left of the current one.
pub struct Stream {
    step: u64,
    block: u64,
    left: Vec<u8>,
}

impl ScriptedRandom {
    pub fn push(&self, b: Vec<u8>) {
        self.0.lock().unwrap().push_back(b);
    }

    pub fn reset(&self) {
        self.0.lock().unwrap().clear();
    }

    /// Restarts the deterministic stream for step `n` (0 before the first step).
    pub fn start_step(&self, n: u64) {
        *self.1.lock().unwrap() = Some(Stream { step: n, block: 0, left: Vec::new() });
    }
}

impl RandomSource for ScriptedRandom {
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()> {
        use sha2::{Digest, Sha256};
        match self.0.lock().unwrap().pop_front() {
            None => match self.1.lock().unwrap().as_mut() {
                None => OsRandom.fill(buf),
                Some(s) => {
                    for b in buf.iter_mut() {
                        if s.left.is_empty() {
                            let mut seed = s.step.to_be_bytes().to_vec();
                            seed.extend_from_slice(&s.block.to_be_bytes());
                            s.left = Sha256::digest(&seed).to_vec();
                            s.block += 1;
                        }
                        *b = s.left.remove(0);
                    }
                    Ok(())
                }
            },
            Some(b) => {
                assert_eq!(
                    b.len(),
                    buf.len(),
                    "the test queued {} random bytes, {} were asked for",
                    b.len(),
                    buf.len()
                );
                buf.copy_from_slice(&b);
                Ok(())
            }
        }
    }
}

/// A PNG "image" with a tag.
pub fn png(tag: &str) -> Vec<u8> {
    let mut b = b"\x89PNG\r\n\x1a\n".to_vec();
    b.extend_from_slice(tag.as_bytes());
    b
}

/// Every row of every table of the file at `path`, to see that a failed
/// operation changed nothing.
pub fn db_snapshot(path: &Path) -> String {
    use rusqlite::types::ValueRef;
    let db = rusqlite::Connection::open(path).unwrap();
    let tables: Vec<String> = db
        .prepare("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let mut out = String::new();
    for table in tables {
        let mut stmt = db.prepare(&format!("SELECT * FROM \"{table}\"")).unwrap();
        let columns = stmt.column_count();
        let mut rows = stmt.query([]).unwrap();
        let mut lines = Vec::new();
        while let Some(r) = rows.next().unwrap() {
            let mut line = String::new();
            for i in 0..columns {
                line += &match r.get_ref(i).unwrap() {
                    ValueRef::Null => "NULL".to_owned(),
                    ValueRef::Integer(n) => n.to_string(),
                    ValueRef::Real(x) => x.to_string(),
                    ValueRef::Text(b) => format!("t{b:?}"),
                    ValueRef::Blob(b) => format!("b{b:?}"),
                };
                line.push('|');
            }
            lines.push(line);
        }
        lines.sort();
        out += &format!("{table}\n{}\n", lines.join("\n"));
    }
    out
}

/// Whether `haystack` contains `needle`.
pub fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}
