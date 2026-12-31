//! Runs the conformance tests generated from the Lean specification
//! (`conformance/*.json`) against this implementation.
//!
//! Every case runs; an operation [`run_step`] does not know fails the test.
//! `merge.json` runs in both directions, and merges again with the other
//! copy and with a copy of itself. `crypto.json` checks the primitives.

mod common;
#[path = "conformance/open.rs"]
mod open;

use std::cell::Cell;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;

use amqhora::testing::OpenOptionsExt;
use amqhora::{
    Archive, Code, Container, Content, CreateOptions, Ed25519Signer, Error, FileOptions, Id, ImportOptions, KeyPart,
    OpenOptions, ReadOptions, SignatureStatus, SigningKey, VersionOptions,
};
use common::{ScriptedClock, ScriptedIds, ScriptedRandom, hex, unhex};
use serde_json::Value;
use sha2::{Digest, Sha256};

/// The scripted sources of one container.
struct Scripted {
    clock: Arc<ScriptedClock>,
    ids: Arc<ScriptedIds>,
    random: Arc<ScriptedRandom>,
}

fn id(v: &Value) -> Id {
    Id::parse(v.as_str().expect("an ID")).expect("a valid ID")
}

fn string(v: &Value) -> &str {
    v.as_str().expect("a string")
}

/// The step's Ed25519 key; its public key must be the one the step names.
fn test_key(step: &Value) -> SigningKey {
    let seed: [u8; 32] = unhex(string(&step["private_key"])).try_into().expect("a 32-byte seed");
    let key = SigningKey::from_bytes(&seed);
    assert_eq!(hex(&key.public_key()), string(&step["public_key"]), "the test key");
    key
}

/// Queues the data key and its key ID of an `add_password`, `add_key` or
/// `rekey` step.
fn queue_data_key(s: &Scripted, step: &Value) {
    if let Some(data_key) = step["data_key"].as_str() {
        s.random.push(unhex(data_key));
        s.random.push(id(&step["key_id"]).as_bytes().to_vec());
    }
}

/// Gives a streaming write the content in the pieces of a step: one piece per
/// read, if it fits.
struct Pieces {
    pieces: std::collections::VecDeque<Vec<u8>>,
    at: usize,
}

impl Read for Pieces {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let Some(piece) = self.pieces.front() else { return Ok(0) };
        if piece.is_empty() {
            // an empty piece: skip it, as a read of 0 bytes would end the content
            self.pieces.pop_front();
            return self.read(buf);
        }
        let n = buf.len().min(piece.len() - self.at);
        buf[..n].copy_from_slice(&piece[self.at..self.at + n]);
        self.at += n;
        if self.at == piece.len() {
            self.pieces.pop_front();
            self.at = 0;
        }
        Ok(n)
    }
}

/// Runs a `read_range` step: `ok` if it gives the expected bytes,
/// `INVALID_RANGE` for [`Error::InvalidArgument`]. `u64` cannot hold a
/// negative start or end; it reads as `u64::MAX`, which is past the end of
/// any content, so the file's checks still come first.
/// The step's `sealing`: `like_current` (also when absent), `sealed` or
/// `plain`.
fn sealing(step: &Value) -> amqhora::Sealing {
    match step["sealing"].as_str() {
        None | Some("like_current") => amqhora::Sealing::LikeCurrent,
        Some("sealed") => amqhora::Sealing::Sealed,
        Some("plain") => amqhora::Sealing::Plain,
        Some(other) => panic!("unknown sealing {other}"),
    }
}

fn read_range(c: &Container, step: &Value) -> String {
    let offset = |v: &Value| u64::try_from(v.as_i64().expect("an offset")).unwrap_or(u64::MAX);
    let start = offset(&step["start"]);
    let end = (!step["end"].is_null()).then(|| offset(&step["end"]));
    let mut options = match end {
        Some(end) => ReadOptions::new().range(start, end),
        None => ReadOptions::new().start_at(start),
    };
    if let Some(version) = step["version_id"].as_str() {
        options = options.version(Id::parse(version).expect("a valid ID"));
    }
    let mut reader = match c.open_reader(id(&step["id"]), options) {
        Ok(r) => r,
        Err(Error::InvalidArgument(_)) => return "INVALID_RANGE".into(),
        Err(e) => return e.code().map_or_else(|| format!("unexpected error: {e}"), |c| c.as_str().to_owned()),
    };
    let mut got = Vec::new();
    if let Err(e) = reader.read_to_end(&mut got) {
        return format!("unexpected error: {e}");
    }
    if hex(&got) != string(&step["bytes"]) {
        return format!("read {}, not {}", hex(&got), string(&step["bytes"]));
    }
    "ok".into()
}

/// Runs a `search` step: `ok` if it finds exactly the expected nodes,
/// compared as a set (rank and snippets are SQLite's, not compared).
fn search(c: &Container, step: &Value) -> String {
    let limit = step["limit"].as_i64().expect("a limit");
    let limit = usize::try_from(limit).unwrap_or(usize::MAX);
    let hits = match c.search().query(string(&step["query"]), limit) {
        Ok(hits) => hits,
        Err(e) => return e.code().map_or_else(|| format!("unexpected error: {e}"), |c| c.as_str().to_owned()),
    };
    let mut got: Vec<Value> = hits
        .iter()
        .map(|h| {
            serde_json::json!({
                "id": h.node.hex(),
                "version_id": h.version.map(|v| v.hex()),
                "path": h.path,
            })
        })
        .collect();
    got.sort_by(|a, b| string(&a["id"]).cmp(string(&b["id"])));
    let want = match &step["hits"] {
        Value::Null => Vec::new(),
        Value::Array(hits) => hits.clone(),
        other => panic!("hits {other}"),
    };
    if got != want {
        return format!("hits {}, not {}", Value::Array(got), step["hits"]);
    }
    "ok".into()
}

/// The row of a `seal_value` or `open_value`: the primary key, in its order.
fn row_of(step: &Value) -> Vec<RowKey> {
    let part = |v: &Value| {
        if let Some(i) = v["integer"].as_str() {
            RowKey::Integer(i.parse().expect("an integer"))
        } else if let Some(t) = v["text"].as_str() {
            RowKey::Text(t.to_owned())
        } else {
            RowKey::Blob(unhex(string(&v["blob"])))
        }
    };
    step["row"].as_array().expect("a row").iter().map(part).collect()
}

/// The parts of a row's key as a step gives them.
enum RowKey {
    Integer(i64),
    Text(String),
    Blob(Vec<u8>),
}

impl RowKey {
    fn part(&self) -> KeyPart<'_> {
        match self {
            RowKey::Integer(i) => KeyPart::Integer(*i),
            RowKey::Text(t) => KeyPart::Text(t),
            RowKey::Blob(b) => KeyPart::Blob(b),
        }
    }
}

/// Seals the step's `plain` and stores it with the step's statement.
fn seal_value(c: &Container, step: &Value, file: &Path) -> amqhora::Result<()> {
    let row = row_of(step);
    let row: Vec<KeyPart<'_>> = row.iter().map(RowKey::part).collect();
    let plain = string(&step["plain"]).as_bytes();
    let sealed = c.encryption().seal_value(string(&step["table"]), string(&step["column"]), &row, plain)?;
    let db = rusqlite::Connection::open(file).unwrap();
    assert_eq!(db.execute(string(&step["sql"]), [sealed]).unwrap(), 1);
    Ok(())
}

/// Opens the value the step's query gives.
fn open_value(c: &Container, step: &Value, file: &Path) -> amqhora::Result<String> {
    let row = row_of(step);
    let row: Vec<KeyPart<'_>> = row.iter().map(RowKey::part).collect();
    let db = rusqlite::Connection::open(file).unwrap();
    let sealed: Vec<u8> = db.query_row(string(&step["sql"]), [], |r| r.get(0)).unwrap();
    let plain = c.encryption().open_value(string(&step["table"]), string(&step["column"]), &row, &sealed)?;
    Ok(String::from_utf8(plain).expect("UTF-8"))
}

/// Runs one step and returns `ok` or the error code; `x` holds the archives of
/// an exchange case and the container's file, which an `sql` step changes on a
/// connection of its own.
fn run_step(c: &Container, s: &Scripted, step: &Value, x: Option<&Exchange>) -> String {
    let op = string(&step["op"]);
    if op == "sql" {
        let file = x.and_then(|x| x.container.as_ref()).expect("a container in a file");
        let db = rusqlite::Connection::open(file).unwrap();
        db.execute_batch(string(&step["sql"])).unwrap();
        return "ok".into();
    }
    if op == "seal_value" || op == "open_value" {
        let file = x.and_then(|x| x.container.as_ref()).expect("a container in a file");
        let result = if op == "seal_value" {
            seal_value(c, step, file)
        } else {
            open_value(c, step, file).map(|plain| assert_eq!(plain, string(&step["plain"])))
        };
        return match result {
            Ok(()) => "ok".into(),
            Err(e) => e.code().map_or_else(|| format!("unexpected error: {e}"), |c| c.as_str().to_owned()),
        };
    }
    if op == "import" || op == "export" {
        let x = x.expect("an exchange case");
        let result = if op == "import" {
            for i in step["new_ids"].as_array().expect("new_ids") {
                s.ids.push(id(i));
            }
            s.ids.root_when_empty.store(true, Ordering::SeqCst);
            x.import(c, step)
        } else {
            x.export(c, step)
        };
        s.ids.reset();
        return match result {
            Err(mismatch) => mismatch,
            Ok(Ok(())) => "ok".into(),
            Ok(Err(Error::DamagedArchive(_))) => "DAMAGED_ARCHIVE".into(),
            Ok(Err(Error::UnportableName(_))) => "UNPORTABLE_NAME".into(),
            Ok(Err(Error::TooLargeForZip(_))) => "TOO_LARGE_FOR_ZIP".into(),
            Ok(Err(e)) => e.code().map_or_else(|| format!("unexpected error: {e}"), |c| c.as_str().to_owned()),
        };
    }
    let notes = || {
        let mut o = VersionOptions::new();
        if let Some(comment) = step["comment"].as_str() {
            o = o.comment(comment);
        }
        if let Some(author) = step["created_by"].as_str() {
            o = o.author(author);
        }
        o
    };
    if op == "read_range" {
        return read_range(c, step);
    }
    if op == "search" {
        return search(c, step);
    }
    let result = match op {
        "create_folder" | "create_file" => {
            s.ids.push(id(&step["id"]));
            let sealed = step["sealed"].as_bool().unwrap_or(false);
            let (parent, name) = (id(&step["parent"]), string(&step["name"]));
            if op == "create_folder" {
                c.create_folder_with(parent, name, amqhora::NodeOptions::new().sealed_name(sealed)).map(drop)
            } else {
                c.create_file(parent, name, FileOptions::new().sealed_name(sealed)).map(drop)
            }
        }
        "rename" => c.rename(id(&step["id"]), string(&step["name"])),
        "move" => c.move_node(id(&step["id"]), id(&step["parent"])),
        "move_as" => c.move_as(id(&step["id"]), id(&step["parent"]), string(&step["name"])),
        "soft_delete" => c.trash().delete(id(&step["id"])),
        "restore" => match step["name"].as_str() {
            None => c.trash().restore(id(&step["id"])),
            Some(name) => c.trash().restore_as(id(&step["id"]), name),
        },
        "purge" => c.trash().purge(id(&step["id"])),
        "set_deletable" => c.set_deletable(id(&step["id"]), step["value"].as_bool().expect("a flag")),
        "set_writable" => c.set_writable(id(&step["id"]), step["value"].as_bool().expect("a flag")),
        "set_node_property" => c.node_properties().set(id(&step["id"]), string(&step["key"]), string(&step["value"])),
        "remove_node_property" => c.node_properties().remove(id(&step["id"]), string(&step["key"])),
        "register_extension" => c.extensions().register(
            string(&step["name"]),
            string(&step["purpose"]),
            step["owner"].as_str().unwrap_or(""),
        ),
        "remove_extension" => c.extensions().remove(string(&step["name"])),
        "set_property" => c.properties().set(string(&step["key"]), string(&step["value"])),
        "remove_property" => c.properties().remove(string(&step["key"])),
        "write" => {
            s.ids.push(id(&step["new_version_id"]));
            let options = notes().sealing(sealing(step)).media_type(string(&step["media_type"]));
            match step["pieces"].as_array() {
                Some(pieces) => {
                    let pieces = pieces.iter().map(|p| string(p).as_bytes().to_vec()).collect();
                    c.write(id(&step["id"]), Content::stream(Pieces { pieces, at: 0 }), options).map(drop)
                }
                None => c.write(id(&step["id"]), string(&step["content"]).as_bytes(), options).map(drop),
            }
        }
        // a step with pieces goes through the streamed creation, which may fail
        "create_file_with_content" => {
            s.ids.push(id(&step["id"]));
            s.ids.push(id(&step["new_version_id"]));
            let version = notes().sealing(sealing(step)).media_type(string(&step["media_type"]));
            let options = FileOptions::new().sealed_name(step["sealed_name"].as_bool().unwrap_or(false));
            let (parent, name) = (id(&step["parent"]), string(&step["name"]));
            let options = match step["pieces"].as_array() {
                Some(pieces) => {
                    let pieces = pieces.iter().map(|p| string(p).as_bytes().to_vec()).collect();
                    options.content(Content::stream(Pieces { pieces, at: 0 }))
                }
                None => options.content(string(&step["content"]).as_bytes()),
            };
            c.create_file(parent, name, options.version(version)).map(drop)
        }
        "set_head" => c.set_head(id(&step["id"]), id(&step["version_id"])),
        "revert" => {
            s.ids.push(id(&step["new_version_id"]));
            c.revert(id(&step["id"]), id(&step["version_id"]), notes().sealing(sealing(step))).map(drop)
        }
        "soft_delete_version" => c.trash().delete_version(id(&step["id"]), id(&step["version_id"])),
        "restore_version" => c.trash().restore_version(id(&step["id"]), id(&step["version_id"])),
        "set_keep_copies" => c.set_keep_copies(id(&step["id"]), step["value"].as_u64()),
        "empty_trash" => c.trash().empty(),
        "gc_blobs" => c.maintenance().collect_garbage(),
        "set_preview" => {
            let max_px = u32::try_from(step["max_px"].as_u64().expect("max_px")).expect("max_px");
            c.previews().set(id(&step["id"]), &unhex(string(&step["image"])), max_px)
        }
        "use_as_container_preview" => c.previews().use_as_container(id(&step["id"])),
        "remove_previews" => c.previews().remove(id(&step["id"])),
        "sign_version" | "sign_container" => {
            s.ids.push(id(&step["new_signature_id"]));
            let signer = step["signer"].as_str().unwrap_or("");
            let file_version = (op == "sign_version").then(|| (id(&step["id"]), id(&step["version_id"])));
            match file_version {
                Some((file, version)) => c.signatures().sign_version(file, version, &test_key(step), signer),
                None => c.signatures().sign_container(&test_key(step), signer),
            }
            .map(drop)
        }
        "verify" => match c.signatures().verify(id(&step["id"])) {
            Ok(status) if status.as_str() != string(&step["result"]) => {
                return format!("verify gives {status}, want {}", step["result"]);
            }
            r => r.map(drop),
        },
        "add_password" | "add_key" => {
            s.ids.push(id(&step["id"]));
            queue_data_key(s, step);
            let label = step["label"].as_str().unwrap_or("");
            match step["password"].as_str() {
                Some(password) => c.encryption().add_password(password, label).map(drop),
                None => c.encryption().add_key(&unhex(string(&step["raw_key"])), label).map(drop),
            }
        }
        "unlock" => match step["password"].as_str() {
            Some(password) => c.encryption().unlock(password),
            None => c.encryption().unlock_with_key(&unhex(string(&step["raw_key"]))),
        },
        "lock" => {
            c.encryption().lock();
            Ok(())
        }
        "remove_key" => c.encryption().remove_key(id(&step["id"])),
        "copy" => {
            for i in step["new_ids"].as_array().expect("new_ids") {
                s.ids.push(id(i));
            }
            s.ids.root_when_empty.store(true, Ordering::SeqCst);
            match step["name"].as_str() {
                None => c.copy(id(&step["id"]), id(&step["parent"])).map(drop),
                Some(name) => c.copy_as(id(&step["id"]), id(&step["parent"]), name).map(drop),
            }
        }
        "seal" => c.encryption().seal(id(&step["id"])),
        "rekey" => {
            s.ids.push(id(&step["id"]));
            queue_data_key(s, step);
            let label = step["label"].as_str().unwrap_or("");
            match step["password"].as_str() {
                Some(password) => c.encryption().rekey_with_password(password, label).map(drop),
                None => c.encryption().rekey_with_key(&unhex(string(&step["raw_key"])), label).map(drop),
            }
        }
        _ => panic!("unknown operation {op}"),
    };
    s.ids.reset();
    s.random.reset();
    match result {
        Ok(()) => "ok".into(),
        Err(e) => e.code().map_or_else(|| format!("unexpected error: {e}"), |c| c.as_str().to_owned()),
    }
}

fn scripted(now: i64) -> Scripted {
    let s = Scripted {
        clock: Arc::new(ScriptedClock::default()),
        ids: Arc::new(ScriptedIds::default()),
        random: Arc::new(ScriptedRandom::default()),
    };
    s.clock.0.store(now, Ordering::SeqCst);
    s
}

/// A new container of a case, in memory or in a file at `path`.
fn new_container_at(case: &Value, container_id: Id, path: Option<&Path>) -> (Container, Scripted) {
    let s = scripted(case["created_at"].as_i64().expect("created_at"));
    s.ids.push(container_id);
    let options = CreateOptions::from(
        OpenOptions::new().clock(s.clock.clone()).id_source(s.ids.clone()).random(s.random.clone()).argon2(8, 1),
    )
    .chunk_size(case["chunk_size"].as_u64().expect("chunk_size"));
    let c = match path {
        None => Container::create_in_memory(options),
        Some(path) => Container::create(path, options),
    };
    (c.expect("create"), s)
}

fn conformance_file(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../conformance").join(name);
    let doc: Value = serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("JSON");
    assert_eq!(doc["format"], "amqhora-conformance/1", "{name}");
    assert!(!doc["cases"].as_array().expect("cases").is_empty(), "{name} has no cases");
    doc
}

/// Runs one case; an error describes the first difference. With `raw`, the
/// container lives in a file, and its canonical raw dump goes to `raw`.
fn run_case(case: &Value, raw: Option<PathBuf>) -> Result<(), String> {
    let dir = tempfile::tempdir().expect("tempdir");
    let file = dir.path().join("case.amqhora");
    // a case with an sql step keeps its container in a file, which the
    // statement changes on a connection of its own
    let sql = case["steps"].as_array().expect("steps").iter().any(|s| s["op"] == "sql");
    let (c, s) = new_container_at(
        case,
        Id::parse("ffffffffffffffffffffffffffffffff").unwrap(),
        (raw.is_some() || sql).then_some(file.as_path()),
    );
    s.random.start_step(0);
    let mut x = Exchange::new();
    x.container = Some(file.clone());
    for (n, step) in case["steps"].as_array().expect("steps").iter().enumerate() {
        if let Some(now) = step["now"].as_i64() {
            s.clock.0.store(now, Ordering::SeqCst);
        }
        s.random.start_step(n as u64 + 1);
        let expect = string(&step["expect"]);
        // a failing step must change nothing, also nothing a later step would hide
        let before = (expect != "ok").then(|| c.maintenance().dump().expect("dump"));
        let got = run_step(&c, &s, step, Some(&x));
        let what = format!("step {} ({} {})", n + 1, step["op"], step["id"]);
        if got != expect {
            return Err(format!("{what}: got {got}, want {expect}"));
        }
        if let Some(before) = before
            && c.maintenance().dump().expect("dump") != before
        {
            return Err(format!("{what} failed but changed the state"));
        }
    }
    let dump = c.maintenance().dump().map_err(|e| e.to_string())?;
    let got = dump.to_json();
    if got != case["final"] {
        return Err(format!(
            "final state differs\ngot:  {}\nwant: {}",
            serde_json::to_string_pretty(&got).unwrap(),
            serde_json::to_string_pretty(&case["final"]).unwrap()
        ));
    }
    check_reads(&c, case, &file)?;
    // Ed25519 is deterministic, but the dump leaves the signature bytes out:
    // every signature must verify (rows of scheme cms, which other programs
    // store, are UNSUPPORTED_VERSION; the steps check it)
    for g in dump.signatures.iter().filter(|g| g.scheme != "cms") {
        match c.signatures().verify(Id::parse(&g.id).unwrap()) {
            Err(e) if e.is(Code::Locked) => {}
            Ok(SignatureStatus::Valid | SignatureStatus::Changed) => {}
            other => return Err(format!("signature {} is {other:?}", g.id)),
        }
    }
    for v in &dump.versions {
        if v.sealed && !dump.unlocked {
            continue;
        }
        // a sealed version's content is checked against its HMAC while reading
        let (file, version) = (Id::parse(&v.node).unwrap(), Id::parse(&v.id).unwrap());
        let content = c.read_version(file, version).map_err(|e| format!("reading version {}: {e}", v.id))?;
        if !v.sealed && hex(&Sha256::digest(&content)) != v.blob {
            return Err(format!("version {} reads back other content", v.id));
        }
        // the same, chunk by chunk
        let mut streamed = Vec::new();
        c.open_reader(file, ReadOptions::new().version(version))
            .map_err(|e| e.to_string())?
            .read_to_end(&mut streamed)
            .map_err(|e| format!("streaming version {}: {e}", v.id))?;
        if streamed != content {
            return Err(format!("version {} streams other content", v.id));
        }
    }
    c.close().map_err(|e| e.to_string())?;
    if let Some(raw) = raw {
        std::fs::create_dir_all(raw.parent().unwrap()).map_err(|e| e.to_string())?;
        std::fs::write(&raw, format!("{}\n{}", string(&case["name"]), raw_dump(&file))).map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// The canonical raw dump of conformance/README.md: every row of every table,
/// every column in schema order as SQLite's quote() gives it; meta.created_by,
/// which names the library, left out.
fn raw_dump(path: &Path) -> String {
    let db = rusqlite::Connection::open(path).unwrap();
    let strings = |sql: &str, args: &[&dyn rusqlite::ToSql]| -> Vec<String> {
        db.prepare(sql).unwrap().query_map(args, |r| r.get(0)).unwrap().collect::<Result<_, _>>().unwrap()
    };
    let mut out = String::new();
    for table in strings(
        r"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\'
          AND name NOT LIKE 'cache\_%' ESCAPE '\' ORDER BY name",
        &[],
    ) {
        let quoted: Vec<String> = strings("SELECT name FROM pragma_table_info(?) ORDER BY cid", &[&table])
            .iter()
            .map(|c| format!("quote(\"{}\")", c.replace('"', "\"\"")))
            .collect();
        let filter = if table == "meta" { " WHERE key <> 'created_by'" } else { "" };
        out += &format!("{table}\n");
        for row in strings(
            &format!("SELECT {} FROM \"{table}\"{filter} ORDER BY {}", quoted.join(" || ',' || "), quoted.join(", ")),
            &[],
        ) {
            out += &format!(" {row}\n");
        }
    }
    out
}

/// Where case `i` of `file` writes its canonical raw dump: below the
/// directory AMQHORA_RAW_DUMP_DIR names, if it is set, and only for the
/// slices make conformance-cross compares.
fn raw_dump_path(file: &str, i: usize) -> Option<PathBuf> {
    let dir = std::env::var("AMQHORA_RAW_DUMP_DIR").ok().filter(|d| !d.is_empty())?;
    let slice = file.strip_suffix(".json").unwrap_or(file);
    ["tree", "content", "history", "previews", "signatures", "encryption", "copy", "exchange", "metadata", "values"]
        .contains(&slice)
        .then(|| PathBuf::from(dir).join(format!("{slice}-{:03}.txt", i + 1)))
}

/// Runs every case of a file.
fn run_file(name: &str) {
    let doc = conformance_file(name);
    let cases = doc["cases"].as_array().unwrap();
    let mut failures = Vec::new();
    for (i, case) in cases.iter().enumerate() {
        if let Err(e) = run_case(case, raw_dump_path(name, i)) {
            failures.push(format!("{name}: {}: {e}", string(&case["name"])));
        }
    }
    println!("{name}: {} cases", cases.len());
    assert!(failures.is_empty(), "{} of {} cases fail:\n{}", failures.len(), cases.len(), failures.join("\n\n"));
}

#[test]
fn conformance_tree() {
    run_file("tree.json");
}

#[test]
fn conformance_content() {
    run_file("content.json");
}

#[test]
fn conformance_history() {
    run_file("history.json");
}

#[test]
fn conformance_previews() {
    run_file("previews.json");
}

#[test]
fn conformance_signatures() {
    run_file("signatures.json");
}

#[test]
fn conformance_encryption() {
    run_file("encryption.json");
}

#[test]
fn conformance_copy() {
    run_file("copy.json");
}

#[test]
fn conformance_exchange() {
    run_file("exchange.json");
}

#[test]
fn conformance_values() {
    run_file("values.json");
}

#[test]
fn conformance_metadata() {
    run_file("metadata.json");
}

/// Where the archives of an exchange case go, and what its last export wrote.
struct Exchange {
    dir: tempfile::TempDir,
    count: std::cell::Cell<usize>,
    last_export: std::cell::RefCell<Option<PathBuf>>,
    /// The container's file, for `sql` steps.
    container: Option<PathBuf>,
}

/// The result of an import or export step, or how the archive differs from
/// what the step expects.
type ExchangeResult = Result<amqhora::Result<()>, String>;

fn archive_format(step: &Value) -> Archive {
    match string(&step["format"]) {
        "zip" => Archive::Zip,
        "sqlar" => Archive::Sqlar,
        "folder" => Archive::Folder,
        other => panic!("unknown archive format {other}"),
    }
}

/// Makes the folder an import step describes: its entries in order, each a
/// folder, a file with content or a symbolic link.
fn make_folder(path: &Path, entries: &[Value]) {
    std::fs::create_dir(path).unwrap();
    for e in entries {
        let at = path.join(string(&e["path"]));
        if e["folder"] == true {
            std::fs::create_dir(&at).unwrap();
        } else if let Some(target) = e["link"].as_str() {
            #[cfg(unix)]
            std::os::unix::fs::symlink(target, &at).unwrap();
            #[cfg(windows)]
            std::os::windows::fs::symlink_file(target, &at).unwrap();
        } else {
            std::fs::write(&at, string(&e["content"])).unwrap();
        }
    }
}

impl Exchange {
    fn new() -> Self {
        Exchange { dir: tempfile::tempdir().unwrap(), count: 0.into(), last_export: None.into(), container: None }
    }

    fn next(&self, format: &str) -> PathBuf {
        self.count.set(self.count.get() + 1);
        self.dir.path().join(format!("archive-{}.{format}", self.count.get()))
    }

    /// Writes the step's archive to a file (or takes the last export) and
    /// imports it.
    fn import(&self, c: &Container, step: &Value) -> ExchangeResult {
        let path = match &step["archive"] {
            Value::Null => self.last_export.borrow().clone().expect("an export before"),
            Value::Array(entries) if step["format"] == "folder" => {
                let path = self.next("folder");
                make_folder(&path, entries);
                path
            }
            Value::String(archive) => {
                let path = self.next("zip");
                std::fs::write(&path, unhex(archive)).unwrap();
                path
            }
            statements => {
                let path = self.next("sqlar");
                let db = rusqlite::Connection::open(&path).unwrap();
                for q in statements.as_array().expect("SQL statements") {
                    db.execute_batch(string(q)).unwrap();
                }
                path
            }
        };
        let mut options = ImportOptions::new()
            .sealed(step["sealed"].as_bool().unwrap_or(false))
            .update_existing(step["update_existing"].as_bool().unwrap_or(false))
            .sealing(sealing(step));
        if let Some(comment) = step["comment"].as_str() {
            options = options.comment(comment);
        }
        if let Some(author) = step["created_by"].as_str() {
            options = options.author(author);
        }
        if let Some(media_type) = step["media_type"].as_str() {
            options = options.media_type_of(move |_| media_type.to_owned());
        }
        Ok(match c.import(&path, archive_format(step), id(&step["into"]), options) {
            Ok(files) if Some(files) != step["files"].as_u64() => {
                return Err(format!("imported {files} files, want {}", step["files"]));
            }
            result => result.map(drop),
        })
    }

    /// Exports, compares the entries of the archive with the step's, and
    /// checks that a failed export leaves nothing behind.
    fn export(&self, c: &Container, step: &Value) -> ExchangeResult {
        let format = string(&step["format"]);
        let path = self.next(format);
        let files = match c.export(&path, archive_format(step), id(&step["from"])) {
            Err(e) => {
                if path.symlink_metadata().is_ok() {
                    return Err(format!("a failed export left {} behind", path.display()));
                }
                return Ok(Err(e));
            }
            Ok(files) => files,
        };
        if Some(files) != step["files"].as_u64() {
            return Err(format!("exported {files} files, want {}", step["files"]));
        }
        if let Some(want) = step["entries"].as_array() {
            let got = match format {
                "zip" => zip_entries(&std::fs::read(&path).unwrap())?,
                _ => sqlar_entries(&path),
            };
            if got.len() != want.len() {
                return Err(format!("{} entries, want {}: {got:?}", got.len(), want.len()));
            }
            for (i, (g, w)) in got.iter().zip(want).enumerate() {
                for (k, v) in w.as_object().unwrap() {
                    if !v.is_null() && g[k] != *v {
                        return Err(format!("entry {} ({}): {k} is {}, want {v}", i + 1, g["name"], g[k]));
                    }
                }
            }
        }
        *self.last_export.borrow_mut() = Some(path);
        Ok(Ok(()))
    }
}

/// The entries of a ZIP file's central directory (no comment, no ZIP64); a
/// name that is not plain ASCII must have the UTF-8 flag.
fn zip_entries(zip: &[u8]) -> Result<Vec<Value>, String> {
    let le16 = |at: usize| usize::from(u16::from_le_bytes([zip[at], zip[at + 1]]));
    let le32 = |at: usize| u32::from_le_bytes(zip[at..at + 4].try_into().unwrap());
    let end = zip.len() - 22;
    if le32(end) != 0x0605_4b50 {
        return Err("the end record does not end the file".into());
    }
    let mut at = le32(end + 16) as usize;
    let mut entries = Vec::new();
    for _ in 0..le16(end + 10) {
        if le32(at) != 0x0201_4b50 {
            return Err("damaged directory".into());
        }
        let (name_length, extra_length) = (le16(at + 28), le16(at + 30));
        let name = &zip[at + 46..at + 46 + name_length];
        if !name.is_ascii() && le16(at + 8) & 0x800 == 0 {
            return Err(format!("{} lacks the UTF-8 flag", String::from_utf8_lossy(name)));
        }
        let mut unix = Value::Null;
        let mut extra = &zip[at + 46 + name_length..at + 46 + name_length + extra_length];
        while extra.len() >= 4 {
            let (tag, size) =
                (u16::from_le_bytes([extra[0], extra[1]]), usize::from(u16::from_le_bytes([extra[2], extra[3]])));
            if tag == 0x5455 && size >= 5 {
                unix = u32::from_le_bytes(extra[5..9].try_into().unwrap()).into();
            }
            extra = &extra[(4 + size).min(extra.len())..];
        }
        let name = String::from_utf8(name.to_vec()).map_err(|e| e.to_string())?;
        entries.push(serde_json::json!({
            "folder": name.ends_with('/'), "name": name, "size": le32(at + 24), "crc32": le32(at + 16),
            "dos_date": le16(at + 14), "dos_time": le16(at + 12), "unix_time": unix,
        }));
        at += 46 + name_length + extra_length + le16(at + 32);
    }
    Ok(entries)
}

/// The rows of an SQLite Archive by name.
fn sqlar_entries(path: &Path) -> Vec<Value> {
    let db = rusqlite::Connection::open(path).unwrap();
    let mut q = db.prepare("SELECT name, mode, mtime, sz FROM sqlar ORDER BY name").unwrap();
    q.query_map([], |r| {
        let (name, mode, mtime, size): (String, i64, i64, i64) = (r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?);
        Ok(serde_json::json!({ "name": name, "folder": mode & 0xf000 == 0x4000, "size": size, "mtime": mtime }))
    })
    .unwrap()
    .collect::<rusqlite::Result<_>>()
    .unwrap()
}

// ---------------------------------------------------------------------------
// Merging

/// One copy in a merge case, in a file, with its scripted sources.
struct Side {
    c: Container,
    s: Scripted,
    path: PathBuf,
}

impl Side {
    /// A copy of this side's file, opened anew: locked.
    fn copy_to(&self, path: &Path) -> Side {
        vacuum_into(&self.path, path);
        let s = scripted(self.s.clock.0.load(Ordering::SeqCst));
        let options =
            OpenOptions::new().clock(s.clock.clone()).id_source(s.ids.clone()).random(s.random.clone()).argon2(8, 1);
        let c = Container::open(path, options).expect("open the copy");
        Side { c, s, path: path.to_path_buf() }
    }

    /// Runs steps on this copy; `count` counts the steps of the case, whose
    /// number gives each step's random stream.
    fn run_all(&self, steps: &Value, label: &str, count: &Cell<u64>) -> Result<(), String> {
        let mut x = Exchange::new();
        x.container = Some(self.path.clone());
        for (n, step) in steps.as_array().expect("steps").iter().enumerate() {
            if let Some(now) = step["now"].as_i64() {
                self.s.clock.0.store(now, Ordering::SeqCst);
            }
            self.s.random.start_step(next_step(count));
            let got = run_step(&self.c, &self.s, step, Some(&x));
            if got != string(&step["expect"]) {
                return Err(format!(
                    "{label} step {} ({} {}): got {got}, want {}",
                    n + 1,
                    step["op"],
                    step["id"],
                    step["expect"]
                ));
            }
        }
        Ok(())
    }
}

/// The number of the next step of a merge case, the merges included.
fn next_step(count: &Cell<u64>) -> u64 {
    count.set(count.get() + 1);
    count.get()
}

/// Copies a container file with a connection of its own; the container must
/// not be in a transaction.
fn vacuum_into(from: &Path, to: &Path) {
    let db = rusqlite::Connection::open(from).expect("open");
    db.execute("VACUUM INTO ?", [to.to_str().expect("a UTF-8 path")]).expect("VACUUM INTO");
}

fn same_json(what: &str, got: &Value, want: &Value) -> Result<(), String> {
    if got == want {
        return Ok(());
    }
    Err(format!(
        "{what}: differs\ngot:  {}\nwant: {}",
        serde_json::to_string_pretty(got).unwrap(),
        serde_json::to_string_pretty(want).unwrap()
    ))
}

fn dump_json(c: &Container) -> Value {
    c.maintenance().dump().expect("dump").to_json()
}

fn conflict_list(conflicts: &[amqhora::Conflict]) -> Value {
    Value::Array(conflicts.iter().map(|x| serde_json::json!({"kind": x.kind.as_str(), "id": x.id.hex()})).collect())
}

/// "ok" or the error code of a merge.
fn merge_code<T>(what: &str, result: &amqhora::Result<T>) -> Result<String, String> {
    match result {
        Ok(_) => Ok("ok".to_owned()),
        Err(e) => e.code().map(|c| c.as_str().to_owned()).ok_or_else(|| format!("{what}: unexpected error {e}")),
    }
}

/// Runs the `between` steps of a merge case: steps on copy a, b or c, and
/// merges of copy `from` into copy `copy`.
fn run_between(case: &Value, sides: &[(&str, &Side)], count: &Cell<u64>) -> Result<(), String> {
    let side = |name: &Value| sides.iter().find(|(n, _)| *n == string(name)).map(|(_, s)| *s).expect("a copy");
    for (n, step) in case["between"].as_array().into_iter().flatten().enumerate() {
        let label = format!("between, step {} ({}: {})", n + 1, string(&step["copy"]), string(&step["op"]));
        let into = side(&step["copy"]);
        if string(&step["op"]) != "merge" {
            into.run_all(&Value::Array(vec![step.clone()]), &label, count)?;
            continue;
        }
        into.s.random.start_step(next_step(count));
        let from = side(&step["from"]);
        let (before, from_before) = (dump_json(&into.c), dump_json(&from.c));
        let result = into.c.merge(&from.c);
        let got = merge_code(&label, &result)?;
        if got != string(&step["expect"]) {
            return Err(format!("{label}: got {got}, want {}", step["expect"]));
        }
        if let Ok(conflicts) = &result {
            same_json(&label, &dump_json(&into.c), &step["merged"])?;
            same_json(&format!("{label}: conflicts"), &conflict_list(conflicts), &step["conflicts"])?;
        } else if dump_json(&into.c) != before {
            return Err(format!("{label}: a failed merge changed the state"));
        }
        if dump_json(&from.c) != from_before {
            return Err(format!("{label}: the other copy changed"));
        }
    }
    Ok(())
}

/// Runs a merge case in one direction, from scratch; with `raw`, writes the
/// canonical raw dump of the copy merged into there.
fn run_merge_case(case: &Value, a_first: bool, raw: Option<PathBuf>) -> Result<(), String> {
    let dir = tempfile::tempdir().unwrap();
    let count = Cell::new(0); // the steps of the case so far, the merges included
    let a_id = Id::parse("ffffffffffffffffffffffffffffffff").unwrap();
    let path = dir.path().join("a.amqhora");
    let (c, s) = new_container_at(case, a_id, Some(&path));
    let a = Side { c, s, path };
    a.run_all(&case["base"], "base", &count)?;
    let b = if case["other_container"].as_bool().unwrap_or(false) {
        let b_id = Id::parse("fffffffffffffffffffffffffffffffe").unwrap();
        let path = dir.path().join("b.amqhora");
        let (c, s) = new_container_at(case, b_id, Some(&path));
        Side { c, s, path }
    } else {
        a.copy_to(&dir.path().join("b.amqhora"))
    };
    // copy c, made like b, only if a between step uses it
    let uses_c = case["between"]
        .as_array()
        .into_iter()
        .flatten()
        .any(|st| string(&st["copy"]) == "c" || st["from"].as_str() == Some("c"));
    let c = uses_c.then(|| a.copy_to(&dir.path().join("c.amqhora")));
    let mut sides = vec![("a", &a), ("b", &b)];
    if let Some(c) = &c {
        sides.push(("c", c));
    }
    run_between(case, &sides, &count)?;
    a.run_all(&case["a"], "A", &count)?;
    b.run_all(&case["b"], "B", &count)?;
    let (into, from, direction, want) =
        if a_first { (&a, &b, "A merges B", &case["conflicts"]) } else { (&b, &a, "B merges A", &case["conflicts_b"]) };
    into.s.random.start_step(next_step(&count));
    let before = dump_json(&into.c);
    let from_before = dump_json(&from.c);
    let result = into.c.merge(&from.c);
    let got = merge_code(direction, &result)?;
    if got != string(&case["expect"]) {
        return Err(format!("{direction}: got {got}, want {}", case["expect"]));
    }
    let after = dump_json(&into.c);
    if let Ok(conflicts) = result {
        same_json(direction, &after, &case["merged"])?;
        same_json(&format!("{direction}: conflicts"), &conflict_list(&conflicts), want)?;
        if a_first {
            // a merge that changes nothing reports nothing
            let again = into.c.merge(&from.c).map_err(|e| format!("merging again: {e}"))?;
            same_json("merging again reports nothing", &conflict_list(&again), &Value::Array(vec![]))?;
            same_json("merging again changes nothing", &dump_json(&into.c), &case["merged"])?;
            let itself = into.copy_to(&dir.path().join("itself.amqhora"));
            let again = into.c.merge(&itself.c).map_err(|e| format!("merging with itself: {e}"))?;
            itself.c.close().map_err(|e| e.to_string())?;
            same_json("merging with itself reports nothing", &conflict_list(&again), &Value::Array(vec![]))?;
            same_json("merging with itself changes nothing", &dump_json(&into.c), &case["merged"])?;
        }
    } else if after != before {
        return Err(format!("{direction}: a failed merge changed the state"));
    }
    if dump_json(&from.c) != from_before {
        return Err(format!("{direction}: the other copy changed"));
    }
    let into = into.path.clone();
    if let Some(c) = c {
        c.c.close().map_err(|e| e.to_string())?;
    }
    a.c.close().map_err(|e| e.to_string())?;
    b.c.close().map_err(|e| e.to_string())?;
    if let Some(raw) = raw {
        std::fs::create_dir_all(raw.parent().unwrap()).map_err(|e| e.to_string())?;
        std::fs::write(&raw, format!("{}\n{}", string(&case["name"]), raw_dump(&into))).map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// Where case `i` of merge.json writes the canonical raw dump of the copy
/// merged into, A (`a_first`) or B: below the directory
/// AMQHORA_RAW_DUMP_DIR names, if it is set.
fn merge_raw_dump_path(i: usize, a_first: bool) -> Option<PathBuf> {
    let dir = std::env::var("AMQHORA_RAW_DUMP_DIR").ok().filter(|d| !d.is_empty())?;
    Some(PathBuf::from(dir).join(format!("merge-{:03}-{}.txt", i + 1, if a_first { "a" } else { "b" })))
}

#[test]
fn conformance_merge() {
    let doc = conformance_file("merge.json");
    let cases = doc["cases"].as_array().unwrap();
    let mut failures = Vec::new();
    for (i, case) in cases.iter().enumerate() {
        // both directions, each from scratch; the first also merges twice
        for a_first in [true, false] {
            if let Err(e) = run_merge_case(case, a_first, merge_raw_dump_path(i, a_first)) {
                failures.push(format!("merge.json: {}: {e}", string(&case["name"])));
            }
        }
    }
    println!("merge.json: {} cases, both directions", cases.len());
    assert!(failures.is_empty(), "{} runs fail:\n{}", failures.len(), failures.join("\n\n"));
}

/// Runs every read of a case on its final state (conformance/README.md,
/// "Reads").
fn check_reads(c: &Container, case: &Value, file: &Path) -> Result<(), String> {
    let Some(reads) = case["reads"].as_array() else { return Ok(()) };
    let ids = |list: Vec<Id>| Value::from(list.iter().map(Id::hex).collect::<Vec<_>>());
    for r in reads {
        let id = || Id::parse(r["id"].as_str().expect("id")).unwrap();
        let (got, key): (amqhora::Result<Value>, &str) = match string(&r["read"]) {
            "children" => (c.children(id()).map(|ns| ids(ns.iter().map(|n| n.id).collect())), "ids"),
            "is_in_trash" => (c.trash().contains(id()).map(Value::from), "value"),
            "path_of" => (c.path_of(id()).map(Value::from), "path"),
            "node_at" => (c.node_at(r["path"].as_str().expect("path")).map(|n| Value::from(n.id.hex())), "id"),
            "versions" => (c.versions(id()).map(|vs| ids(vs.iter().map(|v| v.id).collect())), "ids"),
            "get_preview" => {
                let min = u32::try_from(r["min_px"].as_u64().expect("min_px")).unwrap();
                (c.previews().get(id(), min).map(|p| p.map_or(Value::Null, |p| Value::from(p.max_px))), "max_px")
            }
            "signatures" => (c.signatures().all().map(|gs| ids(gs.iter().map(|g| g.id).collect())), "ids"),
            "open_value" => (open_value(c, r, file).map(Value::from), "plain"),
            other => panic!("unknown read {other}"),
        };
        let what = format!("{} {}{}", r["read"], r["id"], r["path"]);
        let code = match &got {
            Ok(_) => "ok".to_owned(),
            Err(e) => e.code().map(|c| c.as_str().to_owned()).ok_or_else(|| format!("{what}: {e}"))?,
        };
        if code != string(&r["expect"]) {
            return Err(format!("{what}: got {code}, want {}", r["expect"]));
        }
        if let Ok(v) = got
            && v != r[key]
        {
            return Err(format!("{what}: got {v}, want {}", r[key]));
        }
    }
    Ok(())
}

/// conformance/write_guard.json: each statement in the callback of a write,
/// which either runs and commits with the new version or is refused, and then
/// changes nothing, also when the callback ignores the error.
#[test]
fn conformance_write_guard() {
    let doc = conformance_file("write_guard.json");
    let dir = tempfile::tempdir().expect("tempdir");
    let c = Container::create(dir.path().join("guard.amqhora"), CreateOptions::from(OpenOptions::new().argon2(8, 1)))
        .expect("create");
    let app = c.open_app_connection().expect("app connection");
    for s in doc["setup"].as_array().expect("setup") {
        app.execute_batch(string(s)).expect("setup");
    }
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).expect("file");
    c.set_keep_copies(f, None).expect("keep copies");
    c.search().query("a", 10).expect("search");
    let mut problems = Vec::new();
    for case in doc["cases"].as_array().expect("cases") {
        let sql = string(&case["sql"]);
        let values: Vec<&str> = case["values"].as_array().expect("values").iter().map(string).collect();
        let what = format!("{}: {sql:?}", string(&case["name"]));
        let run = |ignore: bool| {
            let values = values.as_slice();
            let options = VersionOptions::new().media_type("text/plain").transaction(move |tx| {
                let r = tx.execute(sql, values);
                if ignore { Ok(()) } else { r.map(drop) }
            });
            c.write(f, Content::stream(&b"x"[..]), options)
        };
        if string(&case["expect"]) == "ok" {
            if let Err(e) = run(false) {
                problems.push(format!("{what}: {e}"));
            }
            continue;
        }
        let before = c.maintenance().dump().expect("dump");
        for ignore in [false, true] {
            match run(ignore) {
                Err(Error::InvalidArgument(_)) => {}
                other => problems.push(format!("{what} (ignored: {ignore}): {other:?}")),
            }
            if c.maintenance().dump().expect("dump") != before {
                problems.push(format!("{what} (ignored: {ignore}) changed the container"));
            }
        }
    }
    for q in doc["final"].as_array().expect("final") {
        let got: Option<String> = app.query_row(string(&q["sql"]), [], |r| r.get(0)).expect("final query");
        if got.as_deref() != Some(string(&q["value"])) {
            problems.push(format!("{}: {got:?}, want {}", string(&q["sql"]), q["value"]));
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}
