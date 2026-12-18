//! `sign` and `verify`: Ed25519 keys from files, signatures of versions and
//! of the container, trusted keys and exit codes.

mod common;

use std::path::{Path, PathBuf};
use std::process::Output;

use amqhora::{Ed25519Signer, FileOptions, Id, SigningKey, VersionOptions};
use common::{Env, host};
use serde_json::Value;

/// A key of `tests/fixtures/keys`: test-only keys made once with ssh-keygen.
fn fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/keys").join(name)
}

fn key(name: &str) -> String {
    fixture(name).display().to_string()
}

/// The comment of `tests/fixtures/keys/ed25519`.
const COMMENT: &str = "Test Key <test-only@example.invalid>";

/// `ssh-ed25519 AAAA…` of a `.pub` file, without its comment.
fn ssh_line(name: &str) -> String {
    let text = std::fs::read_to_string(fixture(name)).unwrap();
    text.split_whitespace().take(2).collect::<Vec<_>>().join(" ")
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// A container with the file `/a` (content "one").
fn with_file() -> Env {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("one", b"one")), "/a"]);
    e
}

/// Runs and expects exit code 1 with `amqhora: CODE: …` on stderr, after a
/// report on stdout; returns stdout and stderr.
fn refused(e: &Env, args: &[&str], code: &str) -> (String, String) {
    let out = e.run(args);
    let err = String::from_utf8_lossy(&out.stderr).into_owned();
    assert_eq!(out.status.code(), Some(1), "{args:?}: {err}");
    assert!(err.starts_with(&format!("amqhora: {code}: ")), "{args:?}: expected {code}, got {err}");
    (String::from_utf8(out.stdout).unwrap(), err)
}

fn verify_json(e: &Env, args: &[&str]) -> (Option<i32>, Value, Value) {
    let mut a = vec!["--json", "verify"];
    a.extend_from_slice(args);
    let out: Output = e.run(&a);
    let doc =
        serde_json::from_slice(&out.stdout).unwrap_or_else(|_| panic!("{}", String::from_utf8_lossy(&out.stdout)));
    let err = if out.stderr.is_empty() { Value::Null } else { serde_json::from_slice(&out.stderr).unwrap() };
    (out.status.code(), doc, err)
}

#[test]
fn sign_with_an_openssh_key_and_verify() {
    let e = with_file();
    let out = e.ok(&["sign", "--key", &key("ed25519"), "/a"]);
    assert_eq!(out, "signed /a, version 1\n");
    let text = e.ok(&["verify"]);
    assert!(text.starts_with("/a, version 1 (current): valid\n"), "{text}");
    assert!(text.contains(&format!("signer      {COMMENT}\n")), "{text}");
    assert!(text.contains(&format!("ssh key     {}\n", ssh_line("ed25519.pub"))), "{text}");
    let v = e.json(&["verify", "/a"]);
    assert_eq!(v["ok"], true);
    assert_eq!(v["untrusted"], Value::Null);
    let s = &v["signatures"][0];
    assert_eq!(s["status"], "valid");
    assert_eq!(s["scope"], "version");
    assert_eq!(s["path"], "/a");
    assert_eq!(s["version"], "1");
    assert_eq!(s["current"], true);
    assert_eq!(s["signer"], COMMENT);
    assert_eq!(s["scheme"], "ed25519");
    assert_eq!(s["trusted"], Value::Null);
    assert_eq!(s["error"], Value::Null);
    assert_eq!(s["ssh_public_key"], ssh_line("ed25519.pub"));
    // the hex form is what the container stores
    let c = e.container();
    let stored = &c.signatures().all().unwrap()[0];
    assert_eq!(s["public_key"], hex(stored.public_key.as_ref().unwrap()));
    assert_eq!(s["id"], stored.id.to_string());
}

#[test]
fn raw_seeds_as_bytes_and_hex() {
    let e = with_file();
    let seed = [42u8; 32];
    let public = hex(&SigningKey::from_bytes(&seed).public_key());
    let raw = e.local("seed.bin", &seed);
    let hexed = e.local("seed.hex", format!("\n  {}  \r\n", hex(&seed).to_uppercase()).as_bytes());
    // a raw seed has no comment: the signer's name must come from somewhere
    let out = e.run(&["sign", "--key", raw.to_str().unwrap(), "/a"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("--signer"));
    for (file, signer) in [(&raw, "Raw"), (&hexed, "Hex")] {
        let v = e.json(&["sign", "--key", file.to_str().unwrap(), "--signer", signer, "/a"]);
        assert_eq!(v["signatures"][0]["public_key"], public);
        assert_eq!(v["signatures"][0]["signer"], signer);
    }
    // --signer '' signs without a name
    let v = e.json(&["sign", "--key", raw.to_str().unwrap(), "--signer", "", "/a"]);
    assert_eq!(v["signatures"][0]["signer"], Value::Null);
    let v = e.json(&["verify"]);
    assert_eq!(v["signatures"].as_array().unwrap().len(), 3);
    assert!(v["signatures"].as_array().unwrap().iter().all(|s| s["status"] == "valid"));
    // 31 bytes, or 63 hex digits, are no key
    for bad in [
        &[1u8; 31][..],
        "ab".repeat(31).as_bytes(),
        b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdeg",
    ] {
        let f = e.local("bad", bad);
        e.fails(&["sign", "--key", f.to_str().unwrap(), "--signer", "x", "/a"], "INVALID_KEY");
    }
}

#[test]
fn signer_names_come_from_the_option_the_environment_or_the_key() {
    let e = with_file();
    let sign = |extra: &[&str], author: Option<&str>| -> Value {
        let mut c = e.cmd(&["--json", "sign", "--key", &key("ed25519")]);
        c.args(extra).arg("/a");
        if let Some(a) = author {
            c.env("AMQHORA_AUTHOR", a);
        }
        let out = c.output().unwrap();
        common::assert_ok(&out, extra);
        serde_json::from_slice::<Value>(&out.stdout).unwrap()["signatures"][0]["signer"].clone()
    };
    assert_eq!(sign(&[], None), COMMENT);
    assert_eq!(sign(&[], Some("Jane <jane@example.com>")), "Jane <jane@example.com>");
    assert_eq!(sign(&["--signer", "Joe"], Some("Jane")), "Joe");
    // an empty AMQHORA_AUTHOR counts as not set
    assert_eq!(sign(&[], Some("")), COMMENT);
    // at most 1 KiB, as the library says
    let long = "x".repeat(1025);
    e.fails(&["sign", "--key", &key("ed25519"), "--signer", &long, "/a"], "INVALID_TEXT");
    assert!(e.container().signatures().all().unwrap().len() == 4);
}

#[test]
fn the_key_file_can_come_from_amqhora_key() {
    let e = with_file();
    let out = e.cmd(&["sign", "/a"]).env("AMQHORA_KEY", fixture("ed25519")).output().unwrap();
    common::assert_ok(&out, &["sign"]);
    assert_eq!(e.json(&["verify"])["signatures"][0]["signer"], COMMENT);
    // without either it is a usage error
    assert_eq!(e.run(&["sign", "/a"]).status.code(), Some(2));
}

#[test]
fn unusable_keys_are_refused() {
    let e = with_file();
    let m = e.fails(&["sign", "--key", &key("rsa"), "/a"], "INVALID_KEY");
    assert!(m.contains("ssh-rsa"), "{m}");
    let m = e.fails(&["sign", "--key", &key("ecdsa"), "/a"], "INVALID_KEY");
    assert!(m.contains("only ssh-ed25519"), "{m}");
    let m = e.fails(&["sign", "--key", &key("ed25519.pub"), "/a"], "INVALID_KEY");
    assert!(m.contains("public key"), "{m}");
    let pem = e.local("pem", b"-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIA==\n-----END PRIVATE KEY-----\n");
    let m = e.fails(&["sign", "--key", pem.to_str().unwrap(), "/a"], "INVALID_KEY");
    assert!(m.contains("OpenSSH"), "{m}");
    // a damaged OpenSSH key: one base64 character of the private key changed
    let text = std::fs::read_to_string(fixture("ed25519")).unwrap();
    let mut lines: Vec<String> = text.lines().map(String::from).collect();
    let mut line = lines[4].clone().into_bytes();
    line[30] = if line[30] == b'A' { b'B' } else { b'A' };
    lines[4] = String::from_utf8(line).unwrap();
    let damaged = e.local("damaged", lines.join("\n").as_bytes());
    let m = e.fails(&["sign", "--key", damaged.to_str().unwrap(), "/a"], "INVALID_KEY");
    assert!(m.contains("damaged"), "{m}");
    e.fails(&["sign", "--key", e.path("missing").to_str().unwrap(), "/a"], "IO");
    assert!(e.container().signatures().all().unwrap().is_empty());
}

// Keys protected by a passphrase, with each cipher ssh-keygen offers for
// them: the passphrase is the first line of --passphrase-file (or of
// AMQHORA_KEY_PASSPHRASE_FILE's file); without one and without a terminal
// it is a usage error.
#[test]
fn keys_with_a_passphrase() {
    let e = with_file();
    let pass = key("passphrase");
    for name in ["encrypted-ctr", "encrypted-gcm", "encrypted-chacha", "encrypted-aes128"] {
        let v = e.json(&["sign", "--key", &key(name), "--passphrase-file", &pass, "/a"]);
        assert!(v["signatures"][0]["signer"].as_str().unwrap().starts_with("passphrase test key"), "{name}");
        let wrong = e.local("wrong", b"wrong passphrase\n");
        let m = e.fails(
            &["sign", "--key", &key(name), "--passphrase-file", wrong.to_str().unwrap(), "/a"],
            "WRONG_PASSPHRASE",
        );
        assert!(m.contains(name), "{m}");
    }
    // the first line only, with or without \r\n; nothing after it counts
    let crlf = e.local("crlf", b"test-only passphrase\r\nmore\n");
    e.ok(&["sign", "--key", &key("encrypted-gcm"), "--passphrase-file", crlf.to_str().unwrap(), "/a"]);
    let bare = e.local("bare", b"test-only passphrase");
    e.ok(&["sign", "--key", &key("encrypted-gcm"), "--passphrase-file", bare.to_str().unwrap(), "/a"]);
    let out = e
        .cmd(&["sign", "--key", &key("encrypted-ctr"), "/a"])
        .env("AMQHORA_KEY_PASSPHRASE_FILE", fixture("passphrase"))
        .output()
        .unwrap();
    common::assert_ok(&out, &["sign", "AMQHORA_KEY_PASSPHRASE_FILE"]);
    // stdin is not a terminal here: no prompt, a usage error
    let out = e.run(&["sign", "--key", &key("encrypted-ctr"), "/a"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("--passphrase-file"));
    let out = e.run(&["--json", "sign", "--key", &key("encrypted-ctr"), "/a"]);
    let err: Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(err["error"]["code"], "USAGE");
    e.fails(
        &["sign", "--key", &key("encrypted-ctr"), "--passphrase-file", e.path("missing").to_str().unwrap(), "/a"],
        "IO",
    );
    // a passphrase file for a key without a passphrase is not read
    e.ok(&["sign", "--key", &key("ed25519"), "--passphrase-file", e.path("missing").to_str().unwrap(), "/a"]);
    assert_eq!(e.json(&["verify"])["signatures"].as_array().unwrap().len(), 8);
}

#[test]
fn sign_needs_files_with_content() {
    let e = with_file();
    e.ok(&["mkdir", "/D"]);
    e.container().create_file(Id::ROOT, "empty", FileOptions::new()).unwrap();
    let k = key("ed25519");
    e.fails(&["sign", "--key", &k, "/D"], "NOT_A_FILE");
    e.fails(&["sign", "--key", &k, "/empty"], "NOT_FOUND");
    e.fails(&["sign", "--key", &k, "/nope"], "NOT_FOUND");
    assert_eq!(e.run(&["sign", "--key", &k, "host:x"]).status.code(), Some(2));
    assert_eq!(e.run(&["sign", "--key", &k]).status.code(), Some(2));
    assert_eq!(e.run(&["sign", "--key", &k, "--container", "/a"]).status.code(), Some(2));
    assert_eq!(e.run(&["verify", "host:x"]).status.code(), Some(2));
    e.fails(&["verify", "/D"], "NOT_A_FILE");
}

// A new version leaves the old version's signature valid (and the version
// kept); the new head has none, so --public-key fails for the file.
#[test]
fn a_new_version_keeps_the_old_signature() {
    let e = with_file();
    e.ok(&["sign", "--key", &key("ed25519"), "/a"]);
    e.ok(&["cp", &host(e.local("two", b"two")), "/a"]);
    let v = e.json(&["verify", "/a"]);
    assert_eq!(v["ok"], true);
    assert_eq!(v["signatures"].as_array().unwrap().len(), 1);
    assert_eq!(v["signatures"][0]["version"], "1");
    assert_eq!(v["signatures"][0]["current"], false);
    assert_eq!(v["signatures"][0]["status"], "valid");
    let pubkey = key("ed25519.pub");
    let (out, err) = refused(&e, &["verify", "--public-key", &pubkey, "/a"], "NO_TRUSTED_SIGNATURE");
    assert!(out.starts_with("/a, version 1: valid, trusted key\n"), "{out}");
    assert!(err.contains("/a"), "{err}");
    let (code, doc, err) = verify_json(&e, &["--public-key", &pubkey, "/a"]);
    assert_eq!(code, Some(1));
    assert_eq!(doc["ok"], false);
    assert_eq!(doc["untrusted"], serde_json::json!(["/a"]));
    assert_eq!(err["error"]["code"], "NO_TRUSTED_SIGNATURE");
    // signing the new head makes it pass
    e.ok(&["sign", "--key", &key("ed25519"), "/a"]);
    let out = e.ok(&["verify", "--public-key", &pubkey, "/a"]);
    assert!(out.contains("/a, version 2 (current): valid, trusted key\n"), "{out}");
}

#[test]
fn a_container_signature_becomes_changed() {
    let e = with_file();
    let out = e.ok(&["sign", "--key", &key("ed25519"), "--container"]);
    assert_eq!(out, "signed the container\n");
    let v = e.json(&["verify"]);
    assert_eq!(v["signatures"][0]["scope"], "container");
    assert_eq!(v["signatures"][0]["path"], Value::Null);
    assert_eq!(v["signatures"][0]["status"], "valid");
    e.ok(&["verify", "--public-key", &key("ed25519.pub")]);
    e.ok(&["cp", &host(e.local("two", b"two")), "/b"]);
    let (out, err) = refused(&e, &["verify"], "INVALID_SIGNATURE");
    assert!(out.starts_with("container: changed\n"), "{out}");
    assert!(err.contains("1 changed"), "{err}");
    let (code, doc, err) = verify_json(&e, &["--public-key", &key("ed25519.pub")]);
    assert_eq!(code, Some(1));
    assert_eq!(doc["signatures"][0]["status"], "changed");
    assert_eq!(doc["untrusted"], serde_json::json!(["container"]));
    // a signature that is not valid wins over a missing trusted one
    assert_eq!(err["error"]["code"], "INVALID_SIGNATURE");
}

#[test]
fn a_tampered_signature_is_invalid() {
    let e = with_file();
    e.ok(&["sign", "--key", &key("ed25519"), "/a"]);
    let db = rusqlite::Connection::open(&e.file).unwrap();
    db.execute_batch("UPDATE signatures SET signature = zeroblob(64)").unwrap();
    drop(db);
    let (out, err) = refused(&e, &["verify", "/a"], "INVALID_SIGNATURE");
    assert!(out.starts_with("/a, version 1 (current): invalid\n"), "{out}");
    assert!(err.contains("1 invalid"), "{err}");
    let (_, doc, _) = verify_json(&e, &[]);
    assert_eq!(doc["signatures"][0]["status"], "invalid");
    assert_eq!(doc["ok"], false);
}

#[test]
fn trusted_and_untrusted_keys() {
    let e = with_file();
    e.ok(&["sign", "--key", &key("other"), "/a"]);
    let trusted = key("ed25519.pub");
    let (out, _) = refused(&e, &["verify", "--public-key", &trusted, "/a"], "NO_TRUSTED_SIGNATURE");
    assert!(out.starts_with("/a, version 1 (current): valid, untrusted key\n"), "{out}");
    // several files, and authorized_keys lines with options, comments and other key types
    let authorized = e.local(
        "authorized_keys",
        format!("# trusted\n\nssh-rsa AAAAB3NzaC1yc2E= rsa\nfrom=\"10.0.0.1\" {} other\n", ssh_line("other.pub"))
            .as_bytes(),
    );
    let v = e.json(&["verify", "--public-key", &trusted, "--public-key", authorized.to_str().unwrap(), "/a"]);
    assert_eq!(v["signatures"][0]["trusted"], true);
    assert_eq!(v["untrusted"], serde_json::json!([]));
    // a key as hex
    let c = e.container();
    let other = hex(c.signatures().all().unwrap()[0].public_key.as_ref().unwrap());
    let hexed = e.local("other.hex", format!("{other}\n").as_bytes());
    e.ok(&["verify", "--public-key", hexed.to_str().unwrap(), "/a"]);
    // a signature by an untrusted key does not fail once a trusted one is there
    e.ok(&["sign", "--key", &key("ed25519"), "/a"]);
    let v = e.json(&["verify", "--public-key", &trusted, "/a"]);
    assert_eq!(v["ok"], true);
    let trust: Vec<&Value> = v["signatures"].as_array().unwrap().iter().map(|s| &s["trusted"]).collect();
    assert_eq!(trust, [&Value::Bool(false), &Value::Bool(true)]);
    // files that hold no usable public key
    e.fails(&["verify", "--public-key", &key("ed25519"), "/a"], "INVALID_KEY");
    let none = e.local("none", b"# nothing\nssh-rsa AAAAB3NzaC1yc2E= rsa\n");
    e.fails(&["verify", "--public-key", none.to_str().unwrap()], "INVALID_KEY");
    let broken = e.local("broken", b"ssh-ed25519 AAAA!!!! x\n");
    let m = e.fails(&["verify", "--public-key", broken.to_str().unwrap()], "INVALID_KEY");
    assert!(m.contains("line 1"), "{m}");
}

#[test]
fn no_signatures() {
    let e = with_file();
    assert_eq!(e.ok(&["verify"]), "no signatures\n");
    assert_eq!(e.ok(&["verify", "/a"]), "no signatures\n");
    let v = e.json(&["verify"]);
    assert_eq!(v["signatures"], serde_json::json!([]));
    assert_eq!(v["ok"], true);
    let (out, _) = refused(&e, &["verify", "--public-key", &key("ed25519.pub")], "NO_TRUSTED_SIGNATURE");
    assert!(out.starts_with("no signatures\n"), "{out}");
    // a file signature does not stand for the container
    e.ok(&["sign", "--key", &key("ed25519"), "/a"]);
    refused(&e, &["verify", "--public-key", &key("ed25519.pub")], "NO_TRUSTED_SIGNATURE");
}

#[test]
fn sign_reports_json() {
    let e = with_file();
    e.ok(&["cp", &host(e.local("two", b"two")), "/b"]);
    let v = e.json(&["sign", "--key", &key("ed25519"), "/a", "/b"]);
    let list = v["signatures"].as_array().unwrap();
    assert_eq!(list.len(), 2);
    assert_eq!(list[1]["path"], "/b");
    assert_eq!(list[1]["version"], "1");
    assert_eq!(list[1]["scope"], "version");
    assert_eq!(list[1]["ssh_public_key"], ssh_line("ed25519.pub"));
    assert!(list[1].get("status").is_none());
    let v = e.json(&["sign", "--key", &key("ed25519"), "--container"]);
    assert_eq!(v["signatures"][0]["scope"], "container");
    assert_eq!(v["signatures"][0]["version_id"], Value::Null);
}

// A sealed version without comment or author is signed while locked; with
// either, its signature covers their MACs, which need the key: signing
// fails with LOCKED, and so does verifying one made while unlocked.
#[test]
fn sealed_versions() {
    let e = Env::init();
    let c = e.container();
    c.encryption().add_key(&[7; 32], "test").unwrap();
    let sealed = |name: &str, options: VersionOptions| {
        c.create_file(Id::ROOT, name, FileOptions::new().content(b"hidden").version(options.media_type("text/plain")))
            .unwrap()
    };
    sealed("bare", VersionOptions::new().sealing(amqhora::Sealing::Sealed));
    let f = sealed("authored", VersionOptions::new().sealing(amqhora::Sealing::Sealed).author("Jane"));
    let head = c.node(f).unwrap().head.unwrap();
    c.signatures().sign_version(f, head, &SigningKey::from_bytes(&[9; 32]), "unlocked").unwrap();
    drop(c);
    let k = key("ed25519");
    e.ok(&["sign", "--key", &k, "/bare"]);
    assert_eq!(e.json(&["verify", "/bare"])["signatures"][0]["status"], "valid");
    let m = e.fails(&["sign", "--key", &k, "/authored"], "LOCKED");
    assert!(m.contains("/authored") && m.contains("sealed"), "{m}");
    let (out, err) = refused(&e, &["verify", "/authored"], "LOCKED");
    assert!(out.starts_with("/authored, version 1 (current): unverified (LOCKED: "), "{out}");
    assert!(err.contains("/authored"), "{err}");
    let (code, doc, err) = verify_json(&e, &[]);
    assert_eq!(code, Some(1));
    assert_eq!(err["error"]["code"], "LOCKED");
    let statuses: Vec<&Value> = doc["signatures"].as_array().unwrap().iter().map(|s| &s["status"]).collect();
    assert_eq!(statuses, ["unverified", "valid"]);
    assert_eq!(doc["signatures"][0]["error"]["code"], "LOCKED");
    assert_eq!(e.container().signatures().all().unwrap().len(), 2);
}

// A key ssh-keygen makes now, if it is installed, signs as the fixtures do.
#[test]
fn a_fresh_ssh_keygen_key() {
    let e = with_file();
    let path = e.path("fresh");
    let made = std::process::Command::new("ssh-keygen")
        .args(["-q", "-t", "ed25519", "-N", "", "-C", "fresh key", "-f"])
        .arg(&path)
        .output();
    let Ok(out) = made else {
        eprintln!("ssh-keygen is not installed; skipped");
        return;
    };
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let v = e.json(&["sign", "--key", path.to_str().unwrap(), "/a"]);
    assert_eq!(v["signatures"][0]["signer"], "fresh key");
    let public = path.with_extension("pub");
    let line = std::fs::read_to_string(&public).unwrap();
    assert!(line.starts_with(v["signatures"][0]["ssh_public_key"].as_str().unwrap()));
    e.ok(&["verify", "--public-key", public.to_str().unwrap(), "/a"]);
}
