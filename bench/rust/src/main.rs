//! Runs one workload of the Amqhora benchmark on the Rust implementation and
//! prints the result as one line of JSON. The protocol and the workloads are
//! described in ../README.md; the Dart and Go programs do exactly the same.

// Index loops keep the code parallel to the other languages'.
#![allow(clippy::needless_range_loop)]

use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use amqhora::testing::OpenOptionsExt;
use amqhora::{
    Archive, CheckOptions, Clock, Container, Content, CreateOptions, FileOptions, Id, IdSource, ImportOptions,
    OpenOptions, RandomSource, ReadOptions, SignatureStatus, SigningKey, VersionOptions,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

// ---------------------------------------------------------------------------
// Deterministic sources, identical in every language

const SEED: u64 = 0x416d71686f7261; // "Amqhora"
/// The fixed time of the clock, in Unix milliseconds.
const T0: i64 = 1_700_000_000_000;
const MEDIA_TYPE: &str = "application/octet-stream";
const PASSWORD: &str = "correct horse battery staple";

fn splitmix(state: &mut u64) -> u64 {
    *state = state.wrapping_add(0x9E3779B97F4A7C15);
    let mut z = *state;
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
    z ^ (z >> 31)
}

/// `size` bytes of the stream `SEED ^ tag << 48 ^ i`: SplitMix64 outputs,
/// little-endian.
fn content(tag: u64, i: u64, size: usize) -> Vec<u8> {
    let mut state = SEED ^ (tag << 48) ^ i;
    let mut b = vec![0u8; size];
    for chunk in b.chunks_mut(8) {
        let v = splitmix(&mut state).to_le_bytes();
        chunk.copy_from_slice(&v[..chunk.len()]);
    }
    b
}

/// The container's source of random bytes: one SplitMix64 stream.
struct Rng(Mutex<(u64, Vec<u8>)>);

impl Rng {
    fn new() -> Self {
        Rng(Mutex::new((SEED ^ (0xFFFF << 48), Vec::new())))
    }
}

impl RandomSource for Rng {
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()> {
        let mut s = self.0.lock().unwrap();
        let (state, pending) = &mut *s;
        for b in buf.iter_mut() {
            if pending.is_empty() {
                let v = splitmix(state).to_le_bytes();
                pending.extend(v.iter().rev()); // popped from the end: first byte last
            }
            *b = pending.pop().unwrap();
        }
        Ok(())
    }
}

/// The IDs stream‖n, 8 bytes each, big-endian, n from 1.
struct Ids {
    stream: u64,
    n: Mutex<u64>,
}

impl IdSource for Ids {
    fn next_id(&self) -> Id {
        let mut n = self.n.lock().unwrap();
        *n += 1;
        let mut id = [0u8; 16];
        id[..8].copy_from_slice(&self.stream.to_be_bytes());
        id[8..].copy_from_slice(&n.to_be_bytes());
        Id(id)
    }
}

struct FixedClock(i64);

impl Clock for FixedClock {
    fn now_millis(&self) -> i64 {
        self.0
    }
}

/// What a container is created and opened with.
#[derive(Clone)]
struct Sources(OpenOptions);

impl Sources {
    fn new(stream: u64, ms: i64) -> Self {
        Sources(
            OpenOptions::new()
                .clock(Arc::new(FixedClock(ms)))
                .id_source(Arc::new(Ids { stream, n: Mutex::new(0) }))
                .random(Arc::new(Rng::new())),
        )
    }

    fn create(&self, path: &Path) -> Result<Container> {
        Ok(Container::create(path, CreateOptions::from(self.0.clone()))?)
    }

    fn open(&self, path: &Path) -> Result<Container> {
        Ok(Container::open(path, self.0.clone())?)
    }
}

fn folder_name(i: usize) -> String {
    format!("folder-{i:03}")
}

fn file_name(i: usize) -> String {
    format!("file-{i:04}.bin")
}

// ---------------------------------------------------------------------------
// The result

struct Bench {
    dir: PathBuf,
    scale: f64,
    dump: bool,
    phases: Vec<Value>,
    sizes: BTreeMap<String, u64>,
    check: Vec<String>,
    dumps: serde_json::Map<String, Value>,
}

impl Bench {
    /// `n` times the scale factor, rounded, at least `min`.
    fn scaled(&self, n: usize, min: usize) -> usize {
        ((n as f64 * self.scale + 0.5).floor() as usize).max(min)
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    /// Runs `f` and records it as a phase.
    fn timed<T>(&mut self, name: &str, ops: usize, bytes: u64, f: impl FnOnce() -> Result<T>) -> Result<T> {
        let start = Instant::now();
        let v = f()?;
        let seconds = start.elapsed().as_secs_f64();
        let mut p = json!({ "name": name, "seconds": seconds, "ops": ops });
        if bytes > 0 {
            p["bytes"] = json!(bytes);
        }
        self.phases.push(p);
        Ok(v)
    }

    fn size(&mut self, name: &str, path: &Path) -> Result<()> {
        self.sizes.insert(name.to_owned(), std::fs::metadata(path)?.len());
        Ok(())
    }

    fn take_dump(&mut self, name: &str, c: &Container) -> Result<()> {
        if self.dump {
            self.dumps.insert(name.to_owned(), c.maintenance().dump()?.to_json());
        }
        Ok(())
    }
}

fn hash_all(parts: &[Vec<u8>]) -> String {
    let mut h = Sha256::new();
    for p in parts {
        h.update(p);
    }
    h.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

// ---------------------------------------------------------------------------
// Workloads

/// Makes `n` files of 4 KiB with one version each: in the root, or in folders
/// of 100 if `folders` is set. Returns the files and versions.
fn fill_files(c: &Container, n: usize, folders: bool) -> Result<(Vec<Id>, Vec<Id>)> {
    let (mut files, mut versions) = (Vec::new(), Vec::new());
    let mut parent = Id::ROOT;
    for i in 0..n {
        if folders && i % 100 == 0 {
            parent = c.create_folder(Id::ROOT, &folder_name(i / 100))?;
        }
        let f = c.create_file(parent, &file_name(i), FileOptions::new())?;
        files.push(f);
        versions.push(c.write(f, &content(1, i as u64, 4096), VersionOptions::new().media_type(MEDIA_TYPE))?);
    }
    Ok((files, versions))
}

fn tree(b: &mut Bench) -> Result<()> {
    let path = b.path("tree.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let folders = b.scaled(100, 1);
    b.timed("create", folders * 100, 0, || {
        for f in 0..folders {
            let id = c.create_folder(Id::ROOT, &folder_name(f))?;
            for j in 0..99 {
                c.create_file(id, &file_name(j), FileOptions::new())?;
            }
        }
        Ok(())
    })?;
    b.take_dump("tree", &c)?;
    c.close()?;
    b.size("container", &path)
}

fn small_writes(b: &mut Bench) -> Result<()> {
    let path = b.path("small.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let n = b.scaled(1000, 1);
    let mut files = Vec::new();
    let mut data = Vec::new();
    for i in 0..n {
        files.push(c.create_file(Id::ROOT, &file_name(i), FileOptions::new())?);
        data.push(content(1, i as u64, 4096));
    }
    b.timed("write", n, n as u64 * 4096, || {
        for i in 0..n {
            c.write(files[i], &data[i], VersionOptions::new().media_type(MEDIA_TYPE))?;
        }
        Ok(())
    })?;
    b.take_dump("small", &c)?;
    c.close()?;
    b.size("container", &path)
}

fn history(b: &mut Bench) -> Result<()> {
    let path = b.path("history.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let f = c.create_file(Id::ROOT, "history.bin", FileOptions::new())?;
    c.set_keep_copies(f, Some(10))?;
    let n = b.scaled(500, 12);
    let data: Vec<_> = (0..n).map(|i| content(3, i as u64, 16384)).collect();
    b.timed("write", n, n as u64 * 16384, || {
        for d in &data {
            c.write(f, d, VersionOptions::new().media_type(MEDIA_TYPE))?;
        }
        Ok(())
    })?;
    b.check.push(format!("versions={}", c.versions(f)?.len()));
    b.take_dump("history", &c)?;
    c.close()?;
    b.size("container", &path)
}

/// Reads `block` `left` times.
struct Repeated {
    block: Vec<u8>,
    left: usize,
    off: usize,
}

impl Read for Repeated {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.left == 0 {
            return Ok(0);
        }
        let n = buf.len().min(self.block.len() - self.off);
        buf[..n].copy_from_slice(&self.block[self.off..self.off + n]);
        self.off += n;
        if self.off == self.block.len() {
            self.off = 0;
            self.left -= 1;
        }
        Ok(n)
    }
}

fn large(b: &mut Bench) -> Result<()> {
    let path = b.path("large.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let mib = b.scaled(256, 1);
    let block = content(4, 0, 1 << 20);
    let total = (mib as u64) << 20;
    let f = c.create_file(Id::ROOT, "large.bin", FileOptions::new())?;
    b.timed("write", 1, total, || {
        Ok(c.write(
            f,
            Content::stream(Repeated { block, left: mib, off: 0 }),
            VersionOptions::new().media_type(MEDIA_TYPE),
        )?)
    })?;
    let read = b.timed("read", 1, total, || {
        let mut r = c.open_reader(f, ReadOptions::new())?;
        let mut buf = vec![0u8; 64 << 10];
        let mut read = 0u64;
        loop {
            let n = r.read(&mut buf)?;
            if n == 0 {
                break;
            }
            read += n as u64;
        }
        Ok(read)
    })?;
    b.check.push(format!("read_bytes={read}"));
    b.take_dump("large", &c)?;
    c.close()?;
    b.size("container", &path)
}

fn reads(b: &mut Bench) -> Result<()> {
    let path = b.path("reads.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let n = b.scaled(1000, 1);
    let (files, _) = fill_files(&c, n, false)?;
    let got = b.timed("read", 3 * n, 3 * n as u64 * 4096, || {
        let mut got = Vec::with_capacity(3 * n);
        for _ in 0..3 {
            for &f in &files {
                got.push(c.read(f)?.unwrap_or_default());
            }
        }
        Ok(got)
    })?;
    b.check.push(format!("read={}", hash_all(&got)));
    b.take_dump("reads", &c)?;
    c.close()?;
    Ok(())
}

fn raw_key() -> Vec<u8> {
    content(5, 0, 32)
}

fn encryption(b: &mut Bench) -> Result<()> {
    let path = b.path("encryption.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    c.encryption().add_key(&raw_key(), "bench")?;
    let n = b.scaled(1000, 1);
    let data: Vec<_> = (0..n).map(|i| content(1, i as u64, 4096)).collect();
    let files = b.timed("write", n, n as u64 * 4096, || {
        let mut files = Vec::with_capacity(n);
        for (i, d) in data.iter().enumerate() {
            let f = c.create_file(Id::ROOT, &file_name(i), FileOptions::new().sealed_name(true))?;
            c.write(f, d, VersionOptions::new().media_type(MEDIA_TYPE).sealing(amqhora::Sealing::Sealed))?;
            files.push(f);
        }
        Ok(files)
    })?;
    let got = b.timed("read", n, n as u64 * 4096, || {
        let mut got = Vec::with_capacity(n);
        for &f in &files {
            got.push(c.read(f)?.unwrap_or_default());
        }
        Ok(got)
    })?;
    b.check.push(format!("read={}", hash_all(&got)));
    b.take_dump("encryption", &c)?;
    c.close()?;
    b.size("container", &path)
}

fn unlock(b: &mut Bench) -> Result<()> {
    let path = b.path("unlock.amqhora");
    let s = Sources::new(1, T0);
    let c = s.create(&path)?;
    c.encryption().add_password(PASSWORD, "bench")?;
    c.close()?;
    let c = s.open(&path)?;
    b.timed("unlock", 1, 0, || Ok(c.encryption().unlock(PASSWORD)?))?;
    b.check.push(format!("unlocked={}", c.encryption().is_unlocked()));
    b.take_dump("unlock", &c)?;
    c.close()?;
    Ok(())
}

fn seal(b: &mut Bench) -> Result<()> {
    let path = b.path("seal.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let n = b.scaled(1000, 1);
    fill_files(&c, n, false)?;
    c.encryption().add_key(&raw_key(), "bench")?;
    b.timed("seal", 1, n as u64 * 4096, || Ok(c.encryption().seal(Id::ROOT)?))?;
    b.take_dump("seal", &c)?;
    c.close()?;
    b.size("container", &path)
}

fn signatures(b: &mut Bench) -> Result<()> {
    let path = b.path("signatures.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let n = b.scaled(1000, 1);
    let (files, versions) = fill_files(&c, n, false)?;
    let seed: [u8; 32] = std::array::from_fn(|i| i as u8);
    let key = SigningKey::from_bytes(&seed);
    let sigs = b.timed("sign", n, 0, || {
        let mut sigs = Vec::with_capacity(n);
        for i in 0..n {
            sigs.push(c.signatures().sign_version(files[i], versions[i], &key, "Bench Signer")?);
        }
        Ok(sigs)
    })?;
    let valid = b.timed("verify", n, 0, || {
        let mut valid = 0;
        for &g in &sigs {
            if c.signatures().verify(g)? == SignatureStatus::Valid {
                valid += 1;
            }
        }
        Ok(valid)
    })?;
    b.check.push(format!("valid={valid}"));
    b.take_dump("signatures", &c)?;
    c.close()?;
    b.size("container", &path)
}

fn exchange(b: &mut Bench) -> Result<()> {
    let path = b.path("source.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let n = b.scaled(1000, 1);
    fill_files(&c, n, true)?;
    let formats = [
        ("zip", Archive::Zip, "export.zip"),
        ("sqlar", Archive::Sqlar, "export.sqlar"),
        ("folder", Archive::Folder, "export"),
    ];
    for (k, (name, format, file)) in formats.into_iter().enumerate() {
        let out = b.path(file);
        let exported =
            b.timed(&format!("export-{name}"), n, n as u64 * 4096, || Ok(c.export(&out, format, Id::ROOT)?))?;
        if format != Archive::Folder {
            b.size(name, &out)?;
        }
        let d = Sources::new(10 + k as u64, T0).create(&b.path(&format!("import-{name}.amqhora")))?;
        let imported = b.timed(&format!("import-{name}"), n, n as u64 * 4096, || {
            Ok(d.import(&out, format, Id::ROOT, ImportOptions::new())?)
        })?;
        b.check.push(format!("{name}={exported}/{imported}"));
        b.take_dump(&format!("import-{name}"), &d)?;
        d.close()?;
    }
    c.close()?;
    Ok(())
}

fn merge(b: &mut Bench) -> Result<()> {
    let base = b.path("base.amqhora");
    let c = Sources::new(1, T0).create(&base)?;
    let n = b.scaled(2000, 4);
    let changed = b.scaled(500, 1);
    let renamed = b.scaled(100, 1);
    let (files, _) = fill_files(&c, n, true)?;
    c.close()?;
    let (path_a, path_b) = (b.path("a.amqhora"), b.path("b.amqhora"));
    std::fs::copy(&base, &path_a)?;
    std::fs::copy(&base, &path_b)?;
    let edit = |path: &Path, stream: u64, ms: i64, from: usize, suffix: &str| -> Result<Container> {
        let c = Sources::new(stream, ms).open(path)?;
        for i in from..from + changed {
            c.write(files[i], &content(2, i as u64, 4096), VersionOptions::new().media_type(MEDIA_TYPE))?;
        }
        let start = 2 * changed + (from / changed) * renamed;
        for i in start..start + renamed {
            c.rename(files[i], &format!("file-{i:04}-{suffix}.bin"))?;
        }
        Ok(c)
    };
    let a = edit(&path_a, 2, T0 + 1000, 0, "a")?;
    let other = edit(&path_b, 3, T0 + 2000, changed, "b")?;
    let conflicts = b.timed("merge", 1, 0, || Ok(a.merge(&other)?))?;
    b.check.push(format!("conflicts={}", conflicts.len()));
    b.take_dump("merged", &a)?;
    a.close()?;
    other.close()?;
    b.size("container", &path_a)
}

fn open(b: &mut Bench) -> Result<()> {
    let path = b.path("open.amqhora");
    let s = Sources::new(1, T0);
    let c = s.create(&path)?;
    let folders = b.scaled(100, 1);
    let versions = b.scaled(1000, 1);
    let mut written = 0;
    for f in 0..folders {
        let id = c.create_folder(Id::ROOT, &folder_name(f))?;
        for j in 0..99 {
            let file = c.create_file(id, &file_name(j), FileOptions::new())?;
            if written < versions {
                c.write(file, &content(1, written as u64, 4096), VersionOptions::new().media_type(MEDIA_TYPE))?;
                written += 1;
            }
        }
    }
    c.close()?;
    const TIMES: usize = 20;
    b.timed("open", TIMES, 0, || {
        for _ in 0..TIMES {
            s.open(&path)?.close()?;
        }
        Ok(())
    })?;
    let c = s.open(&path)?;
    b.take_dump("open", &c)?;
    c.close()?;
    b.size("container", &path)
}

fn check(b: &mut Bench) -> Result<()> {
    let path = b.path("check.amqhora");
    let c = Sources::new(1, T0).create(&path)?;
    let n = b.scaled(1000, 1);
    fill_files(&c, n, false)?;
    let problems =
        b.timed("check", 1, n as u64 * 4096, || Ok(c.maintenance().check(CheckOptions::new().content(true))?))?;
    b.check.push(format!("problems={}", problems.len()));
    b.take_dump("check", &c)?;
    c.close()?;
    Ok(())
}

fn usage() -> ! {
    eprintln!("usage: bench [-scale f] [-dump file] <workload> <empty folder>");
    std::process::exit(2)
}

fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let (mut scale, mut dump, mut rest) = (1.0, None::<String>, Vec::new());
    while let Some(a) = args.next() {
        match a.as_str() {
            "-scale" => scale = args.next().and_then(|s| s.parse().ok()).unwrap_or_else(|| usage()),
            "-dump" => dump = Some(args.next().unwrap_or_else(|| usage())),
            _ => rest.push(a),
        }
    }
    if rest.len() != 2 {
        usage();
    }
    let run: fn(&mut Bench) -> Result<()> = match rest[0].as_str() {
        "tree" => tree,
        "small-writes" => small_writes,
        "history" => history,
        "large" => large,
        "reads" => reads,
        "encryption" => encryption,
        "unlock" => unlock,
        "seal" => seal,
        "signatures" => signatures,
        "exchange" => exchange,
        "merge" => merge,
        "open" => open,
        "check" => check,
        w => {
            eprintln!("bench: unknown workload {w:?}");
            std::process::exit(2)
        }
    };
    let mut b = Bench {
        dir: PathBuf::from(&rest[1]),
        scale,
        dump: dump.is_some(),
        phases: Vec::new(),
        sizes: BTreeMap::new(),
        check: Vec::new(),
        dumps: serde_json::Map::new(),
    };
    run(&mut b)?;
    if let Some(file) = dump {
        std::fs::write(file, serde_json::to_vec(&Value::Object(std::mem::take(&mut b.dumps)))?)?;
    }
    let out = json!({
        "lang": "rust", "workload": rest[0], "scale": scale, "phases": b.phases, "sizes": b.sizes, "check": b.check,
    });
    println!("{out}");
    Ok(())
}
