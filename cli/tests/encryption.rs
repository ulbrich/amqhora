//! Field encryption: keys (list, add, remove, generate), unlocking with a
//! password or an unlock key from a file, sealing new and stored data,
//! rekey, and what commands show while locked.

mod common;

use std::path::{Path, PathBuf};

use common::{Env, host};
use serde_json::Value;

const PASSWORD: &str = "correct horse battery staple";

/// A container with a password (from the file `pw`) as its only key.
fn with_password() -> Env {
    let e = Env::init();
    e.local("pw", format!("{PASSWORD}\n").as_bytes());
    let v = e.json(&["keys", "add", "--new-password-file", &arg(&e.path("pw")), "--label", "me"]);
    assert_eq!(v["kdf"], "argon2id");
    e
}

fn arg(p: &Path) -> String {
    p.display().to_string()
}

/// `--password-file` with the file `pw`.
fn pw(e: &Env) -> [String; 2] {
    ["--password-file".into(), arg(&e.path("pw"))]
}

/// The arguments `extra`, then `args`.
fn with<'a>(extra: &'a [String], args: &[&'a str]) -> Vec<&'a str> {
    extra.iter().map(String::as_str).chain(args.iter().copied()).collect()
}

/// A new unlock key file made by `keys generate`.
fn generated(e: &Env, name: &str) -> PathBuf {
    let path = e.path(name);
    common::assert_ok(&common::bare(&["keys", "generate", &arg(&path)]).output().unwrap(), &["keys", "generate"]);
    path
}

#[test]
fn keys_generate_writes_a_private_file_and_never_overwrites() {
    let e = Env::new();
    let path = generated(&e, "k.key");
    let text = std::fs::read_to_string(&path).unwrap();
    assert_eq!(text.len(), 65, "{text:?}");
    assert!(text.ends_with('\n') && text.trim().bytes().all(|b| b.is_ascii_hexdigit()), "{text:?}");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    // no container needed, and an existing file stays as it was
    let out = common::bare(&["keys", "generate", &arg(&path)]).output().unwrap();
    common::assert_fails(&out, "EXISTS", &["keys", "generate"]);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), text);
    assert_ne!(std::fs::read_to_string(generated(&e, "other.key")).unwrap(), text);
}

#[test]
fn keys_add_list_and_unlock_with_each() {
    let e = with_password();
    let key = generated(&e, "k.key");
    // a second key needs the container unlocked
    let m = e.fails(&["keys", "add", "--new-unlock-key-file", &arg(&key)], "LOCKED");
    assert!(m.contains("--password-file") && m.contains("--unlock-key-file"), "{m}");
    let pw = pw(&e);
    let v = e.json(&with(&pw, &["keys", "add", "--new-unlock-key-file", &arg(&key), "--label", "recovery key"]));
    assert_eq!(v["kdf"], "raw");
    assert_eq!(v["label"], "recovery key");
    let list = e.json(&["keys"]);
    let keys = list["keys"].as_array().unwrap();
    assert_eq!(keys.len(), 2);
    assert_eq!(keys[0]["kdf"], "argon2id");
    assert_eq!(keys[0]["label"], "me");
    assert_eq!(keys[1]["id"], v["id"]);
    assert_eq!(keys[0]["key_id"], keys[1]["key_id"], "both wrap the one data key");
    for k in keys {
        let fields: Vec<&str> = k.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(fields, ["created_at", "id", "kdf", "key_id", "label"]);
    }
    assert_eq!(e.json(&["keys", "list"]), list);
    let text = e.ok(&["keys"]);
    assert!(text.contains("argon2id") && text.contains("raw") && text.contains("recovery key"), "{text}");
    assert_eq!(e.json(&["info"])["keys"], 2);
    // each unlocks: the raw key as a file of 32 bytes too
    e.ok(&with(&pw, &["cp", "--seal", &host(e.local("in", b"hidden")), "/s"]));
    assert_eq!(e.ok(&with(&pw, &["cat", "/s"])), "hidden");
    assert_eq!(e.ok(&["--unlock-key-file", &arg(&key), "cat", "/s"]), "hidden");
    let hex = std::fs::read_to_string(&key).unwrap();
    let raw: Vec<u8> = (0..32).map(|i| u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).unwrap()).collect();
    let raw_file = e.local("raw.key", &raw);
    assert_eq!(e.ok(&["--unlock-key-file", &arg(&raw_file), "cat", "/s"]), "hidden");
    // and from the environment
    let out = e.cmd(&["cat", "/s"]).env("AMQHORA_PASSWORD_FILE", e.path("pw")).output().unwrap();
    assert_eq!(out.stdout, b"hidden");
    let out = e.cmd(&["cat", "/s"]).env("AMQHORA_UNLOCK_KEY_FILE", &key).output().unwrap();
    assert_eq!(out.stdout, b"hidden");
}

#[test]
fn wrong_and_unusable_secrets() {
    let e = with_password();
    e.ok(&with(&pw(&e), &["cp", "--seal", &host(e.local("in", b"hidden")), "/s"]));
    let bad = e.local("bad", b"not it\n");
    let m = e.fails(&["--password-file", &arg(&bad), "cat", "/s"], "WRONG_KEY");
    assert!(m.contains("bad") && !m.contains("/s:"), "{m}");
    let other = generated(&e, "other.key");
    e.fails(&["--unlock-key-file", &arg(&other), "cat", "/s"], "WRONG_KEY");
    // not an unlock key: too short, or a signing key
    let short = e.local("short", b"abcd");
    e.fails(&["--unlock-key-file", &arg(&short), "cat", "/s"], "INVALID_KEY");
    let ssh = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/keys/ed25519");
    let m = e.fails(&["--unlock-key-file", &arg(&ssh), "cat", "/s"], "INVALID_KEY");
    assert!(m.contains("cannot unlock"), "{m}");
    e.fails(&["--password-file", &arg(&e.path("missing")), "cat", "/s"], "IO");
    // only one secret at a time
    let out = e.run(&["--password-file", &arg(&bad), "--unlock-key-file", &arg(&other), "ls"]);
    assert_eq!(out.status.code(), Some(2));
}

#[test]
fn cp_seal_and_read_back_with_and_without_the_key() {
    let e = with_password();
    let pw = pw(&e);
    let v = e.json(&with(&pw, &["cp", "--seal", "-m", "draft", &host(e.local("in.txt", b"hidden")), "/secret.txt"]));
    let id = v["files"][0]["id"].as_str().unwrap().to_string();
    e.ok(&with(&pw, &["cp", "--seal-content", &host(e.local("plain-name.txt", b"also hidden")), "/"]));
    // locked: the sealed name is ?<ID>, the content LOCKED, the other name plain
    let ls = e.json(&["ls", "-l"]);
    let names: Vec<&Value> = ls["entries"].as_array().unwrap().iter().map(|e| &e["name"]).collect();
    assert!(names.contains(&&Value::Null) && names.contains(&&Value::from("plain-name.txt")), "{ls}");
    assert!(e.ok(&["ls"]).contains(&format!("?{id}\n")));
    let m = e.fails(&["cat", "/secret.txt"], "LOCKED");
    assert!(m.contains("--password-file"), "{m}");
    e.fails(&["cat", "/plain-name.txt"], "LOCKED");
    e.fails(&["cp", "/plain-name.txt", &host(e.path("out"))], "LOCKED");
    assert!(!e.path("out").exists());
    // unlocked: names, content, comment
    assert_eq!(e.ok(&with(&pw, &["cat", "/secret.txt"])), "hidden");
    assert!(e.ok(&with(&pw, &["ls"])).contains("secret.txt\n"));
    let stat = e.json(&with(&pw, &["stat", "/secret.txt"]));
    assert_eq!(stat["sealed_name"], true);
    assert_eq!(stat["head"]["sealed"], true);
    assert_eq!(stat["head"]["comment"], "draft");
    e.ok(&with(&pw, &["cp", "/plain-name.txt", &host(e.path("out"))]));
    assert_eq!(std::fs::read(e.path("out")).unwrap(), b"also hidden");
    // a new version of sealed content is sealed, also without --seal
    e.ok(&with(&pw, &["cp", &host(e.local("v2", b"second")), "/secret.txt"]));
    assert_eq!(e.json(&with(&pw, &["stat", "/secret.txt"]))["head"]["sealed"], true);
    // a copy of sealed content onto a plain file stays sealed
    // a plain name among sealed ones needs the key to compare with them
    e.fails(&["cp", &host(e.local("open", b"open")), "/open.txt"], "LOCKED");
    e.ok(&with(&pw, &["cp", &host(e.local("open", b"open")), "/open.txt"]));
    e.ok(&with(&pw, &["cp", "/secret.txt", "/open.txt"]));
    assert_eq!(e.json(&["stat", "/open.txt"])["head"]["sealed"], true);
    // --seal belongs to copies from host:
    let out = e.run(&with(&pw, &["cp", "--seal", "/open.txt", "/x"]));
    assert_eq!(out.status.code(), Some(2));
}

#[test]
fn mkdir_seal_and_ls_locked_and_unlocked() {
    let e = with_password();
    let pw = pw(&e);
    e.fails(&["mkdir", "--seal", "/Private"], "LOCKED");
    e.ok(&with(&pw, &["mkdir", "--seal", "-p", "/Private/Deeper"]));
    std::fs::create_dir_all(e.path("dir/sub")).unwrap();
    e.local("dir/sub/f.txt", b"in a directory");
    e.ok(&with(&pw, &["cp", "-r", "--seal", &host(e.path("dir")), "/Private/dir"]));
    // locked: every name below the root is sealed
    let tree = e.ok(&["tree"]);
    assert!(!tree.contains("Private") && !tree.contains("f.txt") && tree.contains("└── ?"), "{tree}");
    e.fails(&["ls", "/Private"], "LOCKED");
    // unlocked
    let tree = e.ok(&with(&pw, &["tree"]));
    assert!(tree.contains("Private/") && tree.contains("Deeper/") && tree.contains("f.txt"), "{tree}");
    assert_eq!(e.ok(&with(&pw, &["ls", "/Private"])), "Deeper/\ndir/\n");
    assert_eq!(e.ok(&with(&pw, &["cat", "/Private/dir/sub/f.txt"])), "in a directory");
    let v = e.json(&with(&pw, &["ls", "-l", "/Private"]));
    assert!(v["entries"].as_array().unwrap().iter().all(|n| n["sealed"] == true), "{v}");
}

#[test]
fn seal_a_stored_tree_then_read_it() {
    let e = with_password();
    let pw = pw(&e);
    e.ok(&["cp", "-p", "-m", "plain", &host(e.local("a", b"first")), "/Docs/a.txt"]);
    e.ok(&["cp", "-p", &host(e.local("b", b"second")), "/Other/b.txt"]);
    e.fails(&["seal", "/Docs"], "LOCKED");
    let v = e.json(&with(&pw, &["seal", "/Docs"]));
    assert_eq!(v["sealed"][0]["path"], "/Docs");
    let ls = e.json(&["ls", "-l"]);
    let mut sealed: Vec<(bool, String)> = ls["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| (n["sealed"].as_bool().unwrap(), n["name"].as_str().unwrap_or("-").to_string()))
        .collect();
    sealed.sort();
    assert_eq!(sealed, [(false, "Other".to_string()), (true, "-".to_string())]);
    assert_eq!(e.ok(&with(&pw, &["cat", "/Docs/a.txt"])), "first");
    assert_eq!(e.json(&with(&pw, &["stat", "/Docs/a.txt"]))["head"]["comment"], "plain");
    // a key that unlocks nothing is not tried by a command that needs none
    assert!(e.json(&["--unlock-key-file", &arg(&generated(&e, "k")), "keys"])["keys"].is_array());
    // the root seals everything
    e.ok(&with(&pw, &["seal", "/"]));
    e.fails(&["cat", "/Other/b.txt"], "LOCKED");
    assert_eq!(e.ok(&with(&pw, &["cat", "/Other/b.txt"])), "second");
    // without any key, nothing can be sealed
    let plain = Env::init();
    plain.ok(&["mkdir", "/D"]);
    plain.fails(&["seal", "/D"], "NOT_ENCRYPTED");
    plain.fails(&["mkdir", "--seal", "/E"], "NOT_ENCRYPTED");
    plain.fails(&["cp", "--seal", &host(plain.local("x", b"x")), "/x"], "NOT_ENCRYPTED");
}

#[test]
fn rekey_revokes_the_other_secrets() {
    let e = with_password();
    let pw = pw(&e);
    let key = generated(&e, "k.key");
    e.ok(&with(&pw, &["keys", "add", "--new-unlock-key-file", &arg(&key)]));
    e.ok(&with(&pw, &["cp", "--seal", &host(e.local("in", b"hidden")), "/s"]));
    let new = e.local("new-pw", b"a new password\n");
    // no terminal to confirm on: --yes is required
    let out = e.run(&with(&pw, &["rekey", "--new-password-file", &arg(&new)]));
    assert_eq!(out.status.code(), Some(2));
    assert_eq!(e.json(&["keys"])["keys"].as_array().unwrap().len(), 2);
    let v = e.json(&with(&pw, &["rekey", "--new-password-file", &arg(&new), "--label", "after", "--yes"]));
    assert_eq!(v["key"]["label"], "after");
    assert_eq!(v["removed"].as_array().unwrap().len(), 2);
    let keys = e.json(&["keys"]);
    assert_eq!(keys["keys"].as_array().unwrap().len(), 1);
    assert_eq!(keys["keys"][0]["id"], v["key"]["id"]);
    e.fails(&with(&pw, &["cat", "/s"]), "WRONG_KEY");
    e.fails(&["--unlock-key-file", &arg(&key), "cat", "/s"], "WRONG_KEY");
    assert_eq!(e.ok(&["--password-file", &arg(&new), "cat", "/s"]), "hidden");
}

#[test]
fn keys_remove_and_the_last_key() {
    let e = with_password();
    let pw = pw(&e);
    let key = generated(&e, "k.key");
    let added = e.json(&with(&pw, &["keys", "add", "--new-unlock-key-file", &arg(&key)]));
    let id = added["id"].as_str().unwrap();
    e.fails(&["keys", "remove", id], "LOCKED");
    let v = e.json(&["--unlock-key-file", &arg(&key), "keys", "remove", id]);
    assert_eq!(v["removed"], id);
    let keys = e.json(&["keys"]);
    let last = keys["keys"][0]["id"].as_str().unwrap();
    e.fails(&with(&pw, &["keys", "remove", last]), "LAST_KEY");
    e.fails(&with(&pw, &["keys", "remove", id]), "NOT_FOUND");
    assert_eq!(e.run(&["keys", "remove", "not-an-id"]).status.code(), Some(2));
}

// With stdin not a terminal and no secret given, commands that touch
// nothing sealed run as on a container without keys: nothing asks.
#[test]
fn plain_commands_need_no_secret() {
    let e = with_password();
    e.ok(&["mkdir", "-p", "/Plain/Sub"]);
    e.ok(&with(&pw(&e), &["cp", "--seal", &host(e.local("in", b"hidden")), "/Sealed"]));
    let out = e.cmd(&["cp", &host(e.local("p", b"plain")), "/Plain/p.txt"]).output().unwrap();
    common::assert_ok(&out, &["cp"]);
    assert_eq!(e.ok(&["cat", "/Plain/p.txt"]), "plain");
    e.ok(&["ls", "-l", "/Plain"]);
    e.ok(&["tree"]);
    e.ok(&["stat", "/Plain/p.txt"]);
    e.ok(&["info"]);
    e.ok(&["keys"]);
    e.ok(&["mv", "/Plain/p.txt", "/Plain/Sub/"]);
    e.ok(&["cp", "/Plain/Sub/p.txt", "/Plain/q.txt"]);
    e.ok(&["cp", "-r", "/Plain", &host(e.path("out"))]);
    e.ok(&["rm", "/Plain/q.txt"]);
    // a wrong secret given but never needed is never read
    assert_eq!(e.ok(&["--password-file", &arg(&e.path("missing")), "cat", "/Plain/Sub/p.txt"]), "plain");
    // properties are never sealed: prop and describe of a plain path read no secret
    let missing = arg(&e.path("missing"));
    e.ok(&["--password-file", &missing, "prop", "/Plain", "kind", "plain"]);
    assert_eq!(e.ok(&["--password-file", &missing, "prop", "/Plain", "kind"]), "plain\n");
    e.ok(&["--password-file", &missing, "prop", "--container"]);
    e.ok(&["--password-file", &missing, "describe", "/Plain", "--title", "Plain"]);
    e.ok(&["--password-file", &missing, "describe"]);
    // copies of the file need no key: what is sealed stays sealed
    for command in ["clean-copy", "backup"] {
        let copy = e.path(&format!("{command}.amqhora"));
        e.ok(&["--password-file", &missing, command, &arg(&copy)]);
        let other = Env { dir: tempfile::tempdir().unwrap(), file: copy };
        assert_eq!(other.ok(&with(&pw(&e), &["cat", "/Sealed"])), "hidden");
    }
}

// Unlocked, the signature of a sealed version with a comment covers the
// comment's MAC: sign and verify work; locked, verify reports it unverified.
#[test]
fn sign_and_verify_a_sealed_version_with_a_comment() {
    let e = with_password();
    let pw = pw(&e);
    e.ok(&with(&pw, &["cp", "--seal", "-m", "secret note", "--author", "Jane", &host(e.local("in", b"x")), "/s"]));
    let key = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/keys/ed25519");
    let public = key.with_extension("pub");
    e.fails(&["sign", "--key", &arg(&key), "--signer", "T", "/s"], "LOCKED");
    e.ok(&with(&pw, &["sign", "--key", &arg(&key), "--signer", "T", "/s"]));
    let v = e.json(&with(&pw, &["verify", "--public-key", &arg(&public), "/s"]));
    assert_eq!(v["signatures"][0]["status"], "valid");
    assert_eq!(v["ok"], true);
    let out = e.run(&["--json", "verify"]);
    assert_eq!(out.status.code(), Some(1));
    let doc: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(doc["signatures"][0]["status"], "unverified");
    assert_eq!(doc["signatures"][0]["error"]["code"], "LOCKED");
    // the container signature too
    e.ok(&with(&pw, &["sign", "--key", &arg(&key), "--signer", "T", "--container"]));
    assert_eq!(e.json(&with(&pw, &["verify"]))["ok"], true);
}

// `seal` of a file signed while plain is refused: the message names the
// signed version and the way out, nothing is sealed, and a new version
// written with --seal-content is sealed while the signed one stays plain.
#[test]
fn seal_of_a_signed_plain_version_says_why_and_what_to_do() {
    let e = with_password();
    let pw = pw(&e);
    e.ok(&["cp", &host(e.local("r", b"readme")), "/README.md"]);
    e.ok(&["cp", &host(e.local("o", b"other")), "/other.md"]);
    let key = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/keys/ed25519");
    e.ok(&["sign", "--key", &arg(&key), "--signer", "T", "/README.md"]);
    let err = e.fails(&with(&pw, &["seal", "README.md"]), "SIGNED");
    assert!(err.contains("/README.md (version 1) is signed while plain"), "{err}");
    assert!(err.contains("cp --seal-content"), "{err}");
    let err = e.fails(&with(&pw, &["seal", "/"]), "SIGNED");
    assert!(err.contains("/README.md (version 1)"), "{err}");
    // nothing was sealed: both still read without the key
    assert_eq!(e.ok(&["cat", "/README.md"]), "readme");
    assert_eq!(e.ok(&["cat", "/other.md"]), "other");
    // a file without a signature seals, and seal says so
    assert_eq!(e.ok(&with(&pw, &["seal", "/other.md"])), "sealed /other.md\n");
    e.fails(&["cat", "/other.md"], "LOCKED");
    // the way out: a new, sealed version
    e.ok(&with(&pw, &["cp", "--seal-content", &host(e.local("r2", b"readme 2")), "/README.md"]));
    e.fails(&["cat", "/README.md"], "LOCKED");
    assert_eq!(e.ok(&with(&pw, &["cat", "/README.md"])), "readme 2");
}

/// The `sealed` field of the first file of a `cp` report.
fn sealed_in(v: &Value) -> Value {
    v["files"][0]["sealed"].clone()
}

// Sealing is sticky: a new version of sealed content is sealed, which needs
// the key; without a way to unlock, cp fails with LOCKED and changes
// nothing. --allow-plain writes it plain without the key.
#[test]
fn a_new_version_of_sealed_content_is_sealed_and_needs_the_key() {
    let e = with_password();
    let pw = pw(&e);
    e.ok(&with(&pw, &["cp", "--seal-content", &host(e.local("v1", b"one")), "/s.txt"]));
    let v = e.json(&with(&pw, &["cp", &host(e.local("v2", b"two")), "/s.txt"]));
    assert_eq!(sealed_in(&v), true);
    // locked and no way to unlock: LOCKED, exit code 1, nothing written
    let err = e.fails(&["cp", &host(e.local("v3", b"three")), "/s.txt"], "LOCKED");
    assert!(err.contains("--allow-plain"), "{err}");
    let out = e.run(&["--json", "cp", &host(e.path("v3")), "/s.txt"]);
    assert_eq!(out.status.code(), Some(1));
    let j: Value = serde_json::from_slice(&out.stderr).unwrap();
    assert_eq!(j["error"]["code"], "LOCKED", "{j}");
    assert_eq!(e.json(&["log", "/s.txt"])["versions"].as_array().unwrap().len(), 2);
    // --allow-plain: plain, without the key
    let v = e.json(&["cp", "--allow-plain", &host(e.path("v3")), "/s.txt"]);
    assert_eq!(sealed_in(&v), false);
    assert_eq!(e.ok(&["cat", "/s.txt"]), "three");
    // over plain content again a new version is plain
    let v = e.json(&["cp", &host(e.local("v4", b"four")), "/s.txt"]);
    assert_eq!(sealed_in(&v), false);
    // an explicit --seal-content needs the key, and contradicts --allow-plain
    e.fails(&["cp", "--seal-content", &host(e.path("v4")), "/s.txt"], "LOCKED");
    let out = e.run(&with(&pw, &["cp", "--seal", "--allow-plain", &host(e.path("v4")), "/s.txt"]));
    assert_eq!(out.status.code(), Some(2));
    // the same within the container, onto a file whose content is sealed
    e.ok(&with(&pw, &["cp", "--seal-content", &host(e.local("v5", b"five")), "/s.txt"]));
    e.ok(&["cp", &host(e.local("p", b"plain")), "/p.txt"]);
    let v = e.json(&with(&pw, &["cp", "/p.txt", "/s.txt"]));
    assert_eq!(sealed_in(&v), true);
    e.fails(&["cp", "/p.txt", "/s.txt"], "LOCKED");
    let v = e.json(&["cp", "--allow-plain", "/p.txt", "/s.txt"]);
    assert_eq!(sealed_in(&v), false);
    assert_eq!(e.ok(&["cat", "/s.txt"]), "plain");
    // sealed content as the source needs the key to be read at all, and
    // its copy onto a plain file is sealed unless --allow-plain
    e.ok(&with(&pw, &["cp", "--seal-content", &host(e.local("q", b"secret")), "/q.txt"]));
    e.fails(&["cp", "/q.txt", "/p.txt"], "LOCKED");
    e.fails(&["cp", "--allow-plain", "/q.txt", "/p.txt"], "LOCKED");
    let v = e.json(&with(&pw, &["cp", "/q.txt", "/p.txt"]));
    assert_eq!(sealed_in(&v), true);
    let v = e.json(&with(&pw, &["cp", "--allow-plain", "/q.txt", "/p.txt"]));
    assert_eq!(sealed_in(&v), false);
    // --allow-plain only into the container
    let out = e.run(&["cp", "--allow-plain", "/p.txt", &host(e.path("out.txt"))]);
    assert_eq!(out.status.code(), Some(2));
}

// Sealing is decided for every target before the first write: a sealed
// file among several targets, without the key, fails the whole cp with
// LOCKED, and nothing before it is written.
#[test]
fn a_sealed_target_among_several_fails_before_the_first_write() {
    let e = with_password();
    let pw = pw(&e);
    e.ok(&["mkdir", "/Docs", "/Plain"]);
    e.ok(&with(&pw, &["cp", "--seal-content", &host(e.local("old", b"old")), "/Docs/b.txt"]));
    e.ok(&["cp", &host(e.local("old", b"old")), "/Docs/c.txt"]);
    // a local directory Docs whose b.txt meets the sealed one
    let a = host(e.local("D/Docs/a.txt", b"a"));
    let b = host(e.local("D/Docs/b.txt", b"b"));
    e.fails(&["cp", &a, &b, "/Docs/"], "LOCKED");
    e.fails(&["cp", "-r", &host(e.path("D/Docs")), "/"], "LOCKED");
    e.fails(&["mv", &host(e.path("D/Docs")), "/"], "LOCKED");
    assert!(e.path("D/Docs/a.txt").exists());
    assert_eq!(e.ok(&["ls", "/"]), "Docs/\nPlain/\n");
    assert_eq!(e.ok(&["ls", "/Docs"]), "b.txt\nc.txt\n");
    // within the container
    e.ok(&["cp", &a, &b, "/Plain"]);
    e.fails(&["cp", "/Plain/a.txt", "/Docs/c.txt", "/Docs/b.txt", "/Plain"], "LOCKED");
    e.fails(&["cp", "/Plain/b.txt", "/Plain/a.txt", "/Docs"], "LOCKED");
    assert_eq!(e.ok(&["ls", "/Plain"]), "a.txt\nb.txt\n");
    assert_eq!(e.ok(&["ls", "/Docs"]), "b.txt\nc.txt\n");
    assert_eq!(e.json(&["log", "/Plain/b.txt"])["versions"].as_array().unwrap().len(), 1);
    // with the key all goes through, the sealed file sealed again
    let v = e.json(&with(&pw, &["cp", &a, &b, "/Docs/"]));
    assert_eq!(v["files"][1]["sealed"], true);
    // --allow-plain: plain over sealed content, without the key, in one import
    let v = e.json(&["cp", "--allow-plain", &a, &b, "/Docs/"]);
    assert_eq!((&v["files"][0]["sealed"], &v["files"][1]["sealed"]), (&false.into(), &false.into()));
    // --seal-content in one import: sealed content, comment and author, plain names
    let v = e.json(&with(&pw, &["cp", "--seal-content", "-m", "note", "--author", "Ann", &a, &b, "/Plain"]));
    assert!(v["files"].as_array().unwrap().iter().all(|f| f["sealed"] == true && f["action"] == "updated"), "{v}");
    assert_eq!(e.ok(&["ls", "/Plain"]), "a.txt\nb.txt\n");
    let log = e.json(&with(&pw, &["log", "/Plain/b.txt"]));
    assert_eq!((&log["versions"][1]["comment"], &log["versions"][1]["author"]), (&"note".into(), &"Ann".into()));
}

// trash restore unlocks as mv does: a name in a folder with sealed names
// needs the key, from the secret given (or asked for). trash list shows
// sealed names only with a secret given, as ls does.
#[test]
fn trash_unlocks_with_a_secret_given() {
    let e = with_password();
    let pw = pw(&e);
    e.ok(&["cp", &host(e.local("in", b"plain")), "/plain.txt"]);
    e.ok(&with(&pw, &["mkdir", "--seal", "/Keep", "/Private"]));
    e.ok(&with(&pw, &["rm", "/plain.txt"]));
    e.ok(&with(&pw, &["rm", "-r", "/Private"]));
    // locked: the sealed name shows as ?ID
    let list = e.json(&["trash"]);
    let paths: Vec<&str> = list["nodes"].as_array().unwrap().iter().map(|n| n["path"].as_str().unwrap()).collect();
    let private = list["nodes"].as_array().unwrap().iter().find(|n| n["type"] == "folder").unwrap();
    let id = private["id"].as_str().unwrap();
    assert!(paths.contains(&"/plain.txt") && paths.contains(&format!("/?{id}").as_str()), "{list}");
    assert!(!e.ok(&["trash"]).contains("Private"));
    // with a secret given: the names
    let list = e.json(&with(&pw, &["trash"]));
    let paths: Vec<&str> = list["nodes"].as_array().unwrap().iter().map(|n| n["path"].as_str().unwrap()).collect();
    assert_eq!(paths, ["/Private", "/plain.txt"], "{list}");
    assert!(e.ok(&with(&pw, &["trash", "list"])).contains("/Private/  "));
    // restore among sealed names: LOCKED says how to give the key
    let m = e.fails(&["trash", "restore", "/plain.txt"], "LOCKED");
    assert!(m.contains("--password-file") && m.contains("sealed names"), "{m}");
    assert_eq!(e.ok(&with(&pw, &["trash", "restore", "/plain.txt"])), "/plain.txt: restored\n");
    // a sealed name by the path it had, and under a new one
    assert_eq!(e.ok(&with(&pw, &["trash", "restore", "/Private", "--as", "Again"])), "/Again: restored\n");
    let key = generated(&e, "k");
    e.ok(&with(&pw, &["keys", "add", "--new-unlock-key-file", &arg(&key)]));
    e.ok(&with(&pw, &["rm", "/plain.txt"]));
    e.ok(&["--unlock-key-file", &arg(&key), "trash", "restore", "/plain.txt"]);
    assert_eq!(e.ok(&with(&pw, &["cat", "/plain.txt"])), "plain");
}
