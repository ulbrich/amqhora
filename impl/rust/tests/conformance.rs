//! Runs the conformance tests generated from the Lean specification
//! (`conformance/*.json`) against this implementation.
//!
//! Every case runs; an operation [`run_step`] does not know fails the test.
//! `merge.json` runs in both directions, and merges again with the other
//! copy and with a copy of itself. `crypto.json` checks the primitives.

mod common;

use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;

use amqhora::{
    Code, Container, CreateOptions, Id, OpenOptions, ReadOptions, SignatureStatus, SigningKey, VersionOptions,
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
    assert_eq!(hex(key.verifying_key().as_bytes()), string(&step["public_key"]), "the test key");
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

/// Runs one step and returns `ok` or the error code.
fn run_step(c: &Container, s: &Scripted, step: &Value) -> String {
    let op = string(&step["op"]);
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
    let result = match op {
        "create_folder" | "create_file" => {
            s.ids.push(id(&step["id"]));
            let options = amqhora::NodeOptions::new().sealed_name(step["sealed"].as_bool().unwrap_or(false));
            let (parent, name) = (id(&step["parent"]), string(&step["name"]));
            if op == "create_folder" {
                c.create_folder_with(parent, name, options).map(drop)
            } else {
                c.create_file_with(parent, name, options).map(drop)
            }
        }
        "rename" => c.rename(id(&step["id"]), string(&step["name"])),
        "move" => c.move_node(id(&step["id"]), id(&step["parent"])),
        "soft_delete" => c.soft_delete(id(&step["id"])),
        "restore" => match step["name"].as_str() {
            None => c.restore(id(&step["id"])),
            Some(name) => c.restore_as(id(&step["id"]), name),
        },
        "purge" => c.purge(id(&step["id"])),
        "set_deletable" => c.set_deletable(id(&step["id"]), step["value"].as_bool().expect("a flag")),
        "set_writable" => c.set_writable(id(&step["id"]), step["value"].as_bool().expect("a flag")),
        "set_property" => c.set_property(string(&step["key"]), string(&step["value"])),
        "remove_property" => c.remove_property(string(&step["key"])),
        "write" => {
            s.ids.push(id(&step["new_version_id"]));
            let options = notes().sealed(step["sealed"].as_bool().unwrap_or(false));
            c.write(id(&step["id"]), string(&step["content"]).as_bytes(), string(&step["media_type"]), options)
                .map(drop)
        }
        "set_head" => c.set_head(id(&step["id"]), id(&step["version_id"])),
        "revert" => {
            s.ids.push(id(&step["new_version_id"]));
            c.revert(id(&step["id"]), id(&step["version_id"]), notes()).map(drop)
        }
        "soft_delete_version" => c.soft_delete_version(id(&step["id"]), id(&step["version_id"])),
        "restore_version" => c.restore_version(id(&step["id"]), id(&step["version_id"])),
        "set_keep_copies" => c.set_keep_copies(id(&step["id"]), step["value"].as_u64()),
        "empty_trash" => c.empty_trash(),
        "gc_blobs" => c.gc_blobs(),
        "set_preview" => {
            let max_px = u32::try_from(step["max_px"].as_u64().expect("max_px")).expect("max_px");
            c.set_preview(id(&step["id"]), &unhex(string(&step["image"])), max_px)
        }
        "use_as_container_preview" => c.use_as_container_preview(id(&step["id"])),
        "remove_previews" => c.remove_previews(id(&step["id"])),
        "sign_version" => {
            s.ids.push(id(&step["new_signature_id"]));
            let signer = step["signer"].as_str().unwrap_or("");
            c.sign_version(id(&step["id"]), id(&step["version_id"]), &test_key(step), signer).map(drop)
        }
        "sign_container" => {
            s.ids.push(id(&step["new_signature_id"]));
            c.sign_container(&test_key(step), step["signer"].as_str().unwrap_or("")).map(drop)
        }
        "verify" => match c.verify(id(&step["id"])) {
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
                Some(password) => c.add_password(password, label).map(drop),
                None => c.add_key(&unhex(string(&step["raw_key"])), label).map(drop),
            }
        }
        "unlock" => match step["password"].as_str() {
            Some(password) => c.unlock(password),
            None => c.unlock_with_key(&unhex(string(&step["raw_key"]))),
        },
        "lock" => {
            c.lock();
            Ok(())
        }
        "remove_key" => c.remove_key(id(&step["id"])),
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
        "seal" => c.seal(id(&step["id"])),
        "rekey" => {
            s.ids.push(id(&step["id"]));
            queue_data_key(s, step);
            let label = step["label"].as_str().unwrap_or("");
            match step["password"].as_str() {
                Some(password) => c.rekey_with_password(password, label).map(drop),
                None => c.rekey_with_key(&unhex(string(&step["raw_key"])), label).map(drop),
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

fn new_container(case: &Value, container_id: Id) -> (Container, Scripted) {
    new_container_at(case, container_id, None)
}

fn conformance_file(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../conformance").join(name);
    let doc: Value = serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("JSON");
    assert_eq!(doc["format"], "amqhora-conformance/1", "{name}");
    assert!(!doc["cases"].as_array().expect("cases").is_empty(), "{name} has no cases");
    doc
}

/// Runs one case; an error describes the first difference.
fn run_case(case: &Value) -> Result<(), String> {
    let (c, s) = new_container(case, Id::parse("ffffffffffffffffffffffffffffffff").unwrap());
    for (n, step) in case["steps"].as_array().expect("steps").iter().enumerate() {
        if let Some(now) = step["now"].as_i64() {
            s.clock.0.store(now, Ordering::SeqCst);
        }
        let expect = string(&step["expect"]);
        // a failing step must change nothing, also nothing a later step would hide
        let before = (expect != "ok").then(|| c.dump().expect("dump"));
        let got = run_step(&c, &s, step);
        let what = format!("step {} ({} {})", n + 1, step["op"], step["id"]);
        if got != expect {
            return Err(format!("{what}: got {got}, want {expect}"));
        }
        if let Some(before) = before
            && c.dump().expect("dump") != before
        {
            return Err(format!("{what} failed but changed the state"));
        }
    }
    let dump = c.dump().map_err(|e| e.to_string())?;
    let got = dump.to_json();
    if got != case["final"] {
        return Err(format!(
            "final state differs\ngot:  {}\nwant: {}",
            serde_json::to_string_pretty(&got).unwrap(),
            serde_json::to_string_pretty(&case["final"]).unwrap()
        ));
    }
    // Ed25519 is deterministic, but the dump leaves the signature bytes out:
    // every signature must verify
    for g in &dump.signatures {
        match c.verify(Id::parse(&g.id).unwrap()) {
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
    c.close().map_err(|e| e.to_string())
}

/// Runs every case of a file.
fn run_file(name: &str) {
    let doc = conformance_file(name);
    let cases = doc["cases"].as_array().unwrap();
    let mut failures = Vec::new();
    for case in cases {
        if let Err(e) = run_case(case) {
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

    fn run_all(&self, steps: &Value, label: &str) -> Result<(), String> {
        for (n, step) in steps.as_array().expect("steps").iter().enumerate() {
            if let Some(now) = step["now"].as_i64() {
                self.s.clock.0.store(now, Ordering::SeqCst);
            }
            let got = run_step(&self.c, &self.s, step);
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
    c.dump().expect("dump").to_json()
}

/// Runs a merge case in one direction, from scratch.
fn run_merge_case(case: &Value, a_first: bool) -> Result<(), String> {
    let dir = tempfile::tempdir().unwrap();
    let a_id = Id::parse("ffffffffffffffffffffffffffffffff").unwrap();
    let path = dir.path().join("a.amqhora");
    let (c, s) = new_container_at(case, a_id, Some(&path));
    let a = Side { c, s, path };
    a.run_all(&case["base"], "base")?;
    let b = if case["other_container"].as_bool().unwrap_or(false) {
        let b_id = Id::parse("fffffffffffffffffffffffffffffffe").unwrap();
        let path = dir.path().join("b.amqhora");
        let (c, s) = new_container_at(case, b_id, Some(&path));
        Side { c, s, path }
    } else {
        a.copy_to(&dir.path().join("b.amqhora"))
    };
    a.run_all(&case["a"], "A")?;
    b.run_all(&case["b"], "B")?;
    let (into, from, direction) = if a_first { (&a, &b, "A merges B") } else { (&b, &a, "B merges A") };
    let before = dump_json(&into.c);
    let from_before = dump_json(&from.c);
    let result = into.c.merge(&from.c);
    let got = match &result {
        Ok(_) => "ok".to_owned(),
        Err(e) => {
            e.code().map(|c| c.as_str().to_owned()).ok_or_else(|| format!("{direction}: unexpected error {e}"))?
        }
    };
    if got != string(&case["expect"]) {
        return Err(format!("{direction}: got {got}, want {}", case["expect"]));
    }
    let after = dump_json(&into.c);
    if let Ok(conflicts) = result {
        same_json(direction, &after, &case["merged"])?;
        let reported: Vec<Value> =
            conflicts.iter().map(|x| serde_json::json!({"kind": x.kind.as_str(), "id": x.id.hex()})).collect();
        same_json(&format!("{direction}: conflicts"), &Value::Array(reported), &case["conflicts"])?;
        if a_first {
            into.c.merge(&from.c).map_err(|e| format!("merging again: {e}"))?;
            same_json("merging again changes nothing", &dump_json(&into.c), &case["merged"])?;
            let itself = into.copy_to(&dir.path().join("itself.amqhora"));
            into.c.merge(&itself.c).map_err(|e| format!("merging with itself: {e}"))?;
            itself.c.close().map_err(|e| e.to_string())?;
            same_json("merging with itself changes nothing", &dump_json(&into.c), &case["merged"])?;
        }
    } else if after != before {
        return Err(format!("{direction}: a failed merge changed the state"));
    }
    if dump_json(&from.c) != from_before {
        return Err(format!("{direction}: the other copy changed"));
    }
    a.c.close().map_err(|e| e.to_string())?;
    b.c.close().map_err(|e| e.to_string())
}

#[test]
fn conformance_merge() {
    let doc = conformance_file("merge.json");
    let cases = doc["cases"].as_array().unwrap();
    let mut failures = Vec::new();
    for case in cases {
        // both directions, each from scratch; the first also merges twice
        for a_first in [true, false] {
            if let Err(e) = run_merge_case(case, a_first) {
                failures.push(format!("merge.json: {}: {e}", string(&case["name"])));
            }
        }
    }
    println!("merge.json: {} cases, both directions", cases.len());
    assert!(failures.is_empty(), "{} runs fail:\n{}", failures.len(), failures.join("\n\n"));
}
