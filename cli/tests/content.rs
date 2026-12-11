//! cp between the host and the container, and cat.

mod common;

use std::fs;

use amqhora::{Id, NodeOptions, ReadOptions, VersionOptions};
use common::*;

#[test]
fn cp_from_host_creates_a_file_and_cat_prints_it() {
    let e = Env::init();
    let local = e.local("notes.md", b"# Notes\n");
    let v = e.json(&["cp", &host(&local), "/notes.md"]);
    let f = &v["files"][0];
    assert_eq!(f["path"], "/notes.md");
    assert_eq!(f["action"], "created");
    assert_eq!(f["version"], "1");
    assert_eq!(f["size"], 8);
    assert_eq!(f["media_type"], "text/markdown");
    assert_eq!(f["same_content"], false);
    assert_eq!(f["local"], local.to_str().unwrap());
    assert_eq!(f["id"].as_str().unwrap().len(), 36);
    assert_eq!(e.ok(&["cat", "/notes.md"]), "# Notes\n");
    assert_eq!(e.ok(&["cat", "notes.md", "notes.md"]), "# Notes\n# Notes\n");
}

#[test]
fn host_paths_are_relative_to_the_current_directory() {
    let e = Env::init();
    e.local("rel.txt", b"R");
    let out = e.cmd(&["cp", "host:rel.txt", "/rel.txt"]).current_dir(e.dir.path()).output().unwrap();
    assert_ok(&out, &["cp"]);
    let out = e.cmd(&["cp", "/rel.txt", "host:back.txt"]).current_dir(e.dir.path()).output().unwrap();
    assert_ok(&out, &["cp"]);
    assert_eq!(fs::read(e.path("back.txt")).unwrap(), b"R");
}

#[test]
fn cp_from_host_reports_what_happened_in_text() {
    let e = Env::init();
    let l = host(e.local("a.txt", b"abc"));
    assert_eq!(e.ok(&["cp", &l, "/a.txt"]), "created /a.txt (version 1, 3 bytes)\n");
    assert_eq!(e.ok(&["cp", &l, "/a.txt"]), "updated /a.txt: version 2, 3 bytes (same content as version 1)\n");
}

#[test]
fn cp_from_host_guesses_media_types_or_takes_type() {
    let e = Env::init();
    let png = host(e.local("p.PNG", b"x"));
    let bin = host(e.local("data.weird", b"x"));
    let none = host(e.local("README", b"x"));
    let t = |args: &[&str]| e.json(args)["files"][0]["media_type"].as_str().unwrap().to_string();
    assert_eq!(t(&["cp", &png, "/p.PNG"]), "image/png");
    assert_eq!(t(&["cp", &bin, "/data.weird"]), "application/octet-stream");
    assert_eq!(t(&["cp", &none, "/README"]), "application/octet-stream");
    assert_eq!(t(&["cp", "--type", "text/x-own", &none, "/R2"]), "text/x-own");
    // an update keeps the file's media type unless --type is given
    assert_eq!(t(&["cp", &bin, "/R2"]), "text/x-own");
    e.fails(&["cp", "--type", "nope", &none, "/R3"], "INVALID_MEDIA_TYPE");
    e.fails(&["ls", "/R3"], "NOT_FOUND"); // a failed copy leaves no empty file
}

#[test]
fn cp_from_host_to_an_existing_file_writes_versions() {
    let e = Env::init();
    let c = e.container();
    let f = c.create_file(Id::ROOT, "log.txt").unwrap();
    c.set_keep_copies(f, None).unwrap();
    drop(c);
    for (i, text) in ["one", "two", "three"].iter().enumerate() {
        let local = host(e.local("log.txt", text.as_bytes()));
        let v = e.json(&["cp", "-m", &format!("step {i}"), &local, "/log.txt"]);
        assert_eq!(v["files"][0]["action"], "updated");
        assert_eq!(v["files"][0]["version"], (i + 1).to_string());
    }
    let c = e.container();
    let versions = c.versions(f).unwrap();
    let labels: Vec<&str> = versions.iter().map(|v| v.label.as_str()).collect();
    assert_eq!(labels, ["1", "2", "3"]);
    assert_eq!(versions[2].comment.as_deref(), Some("step 2"));
    assert_eq!(c.read(f).unwrap().unwrap(), b"three");
}

#[test]
fn cp_from_host_sets_the_author_from_option_or_environment() {
    let e = Env::init();
    let l = host(e.local("a.txt", b"a"));
    e.ok(&["cp", "--author", "Ann", &l, "/a"]);
    let out = e.cmd(&["cp", &l, "/b"]).env("AMQHORA_AUTHOR", "Bob").output().unwrap();
    assert_ok(&out, &["cp"]);
    e.ok(&["cp", &l, "/c"]);
    let author = |p: &str| e.json(&["stat", p])["head"]["author"].clone();
    assert_eq!(author("/a"), "Ann");
    assert_eq!(author("/b"), "Bob");
    assert!(author("/c").is_null());
}

#[test]
fn cp_from_host_into_a_folder_creates_or_updates_by_name() {
    let e = Env::init();
    e.ok(&["mkdir", "/Docs"]);
    let a = host(e.local("a.txt", b"A"));
    let b = host(e.local("b ü.txt", b"B"));
    let v = e.json(&["cp", &a, &b, "/Docs"]);
    assert_eq!(v["files"][1]["path"], "/Docs/b ü.txt");
    assert_eq!(e.ok(&["ls", "/Docs"]), "a.txt\nb ü.txt\n");
    let v = e.json(&["cp", &a, "/Docs/"]);
    assert_eq!((v["files"][0]["action"].as_str(), v["files"][0]["version"].as_str()), (Some("updated"), Some("2")));
    assert_eq!(e.ok(&["cat", "/Docs/b ü.txt"]), "B");
    e.fails(&["cp", &a, &b, "/Docs/a.txt"], "NOT_A_FOLDER");
    e.fails(&["cp", &a, &b, "/Nope"], "NOT_FOUND");
}

#[test]
fn cp_from_host_needs_p_for_missing_parents() {
    let e = Env::init();
    let l = host(e.local("a.txt", b"A"));
    e.fails(&["cp", &l, "/X/Y/a.txt"], "NOT_FOUND");
    e.fails(&["cp", &l, "/X/"], "NOT_FOUND");
    e.ok(&["cp", "-p", &l, "/X/Y/a.txt"]);
    e.ok(&["cp", "-p", &l, "/Z/"]);
    assert_eq!(e.ok(&["cat", "/X/Y/a.txt"]), "A");
    assert_eq!(e.ok(&["cat", "/Z/a.txt"]), "A");
    e.ok(&["cp", &l, "/plain"]);
    e.fails(&["cp", "-p", &l, "/plain/x"], "NOT_A_FOLDER");
}

#[test]
fn cp_from_host_stdin() {
    let e = Env::init();
    let out = e.run_in(&["cp", "host:-", "/from stdin.txt"], b"piped");
    assert_ok(&out, &["cp"]);
    assert_eq!(e.ok(&["cat", "/from stdin.txt"]), "piped");
    assert_eq!(e.json(&["stat", "/from stdin.txt"])["head"]["media_type"], "text/plain");
    e.ok(&["mkdir", "/D"]);
    let out = e.run_in(&["cp", "host:-", "/D"], b"x");
    assert_eq!(out.status.code(), Some(2), "{}", String::from_utf8_lossy(&out.stderr));
    let other = host(e.local("o", b"o"));
    assert_eq!(e.run_in(&["cp", "host:-", &other, "/D"], b"x").status.code(), Some(2));
}

#[test]
fn cp_r_copies_a_local_directory_in() {
    let e = Env::init();
    e.local("src/a.txt", b"a");
    e.local("src/sub/b.txt", b"b");
    e.local("src/sub/deeper/c.txt", b"c");
    let s = host(e.path("src"));
    e.fails(&["cp", &s, "/"], "IS_A_FOLDER");
    let v = e.json(&["cp", "-r", &s, "/"]);
    assert_eq!(v["files"].as_array().unwrap().len(), 3);
    assert_eq!(
        e.ok(&["tree"]),
        "/\n└── src/\n    ├── a.txt\n    └── sub/\n        ├── b.txt\n        └── deeper/\n            └── c.txt\n"
    );
    // again: new versions of the same files
    e.local("src/a.txt", b"a2");
    let v = e.json(&["cp", "-r", &s, "/"]);
    assert!(v["files"].as_array().unwrap().iter().all(|f| f["action"] == "updated"));
    assert_eq!(e.ok(&["cat", "/src/a.txt"]), "a2");
    // to a new name
    e.ok(&["cp", "-r", &s, "/copy"]);
    assert_eq!(e.ok(&["cat", "/copy/sub/deeper/c.txt"]), "c");
}

#[test]
fn cp_from_host_errors() {
    let e = Env::init();
    let l = host(e.local("a.txt", b"A"));
    e.fails(&["cp", &host(e.path("missing")), "/m"], "IO");
    e.fails(&["ls", "/m"], "NOT_FOUND");
    e.ok(&["cp", &l, "/"]); // the root is a folder: by name into it
    assert_eq!(e.ok(&["cat", "/a.txt"]), "A");
    e.fails(&["cp", &l, "/bad\u{1}name"], "INVALID_NAME");
    let c = e.container();
    let f = c.create_file(Id::ROOT, "ro").unwrap();
    c.set_writable(f, false).unwrap();
    drop(c);
    e.fails(&["cp", &l, "/ro"], "NOT_WRITABLE");
    assert_eq!(e.run(&["cp", &l]).status.code(), Some(2));
}

#[test]
fn options_of_the_other_direction_are_usage_errors() {
    let e = Env::init();
    let l = host(e.local("a.txt", b"A"));
    e.ok(&["cp", &l, "/a.txt"]);
    for args in [
        &["cp", "-m", "x", "/a.txt", &host(e.path("x"))][..],
        &["cp", "-p", "/a.txt", &host(e.path("x"))],
        &["cp", "-p", "/a.txt", "/b.txt"],
        &["cp", "--type", "text/plain", "/a.txt", "/b.txt"],
        &["cp", "--type", "text/plain", "/a.txt", &host(e.path("x"))],
        &["cp", "-f", &l, "/a.txt"],
        &["cp", "-f", "/a.txt", "/c.txt"],
    ] {
        assert_eq!(e.run(args).status.code(), Some(2), "{args:?}");
    }
}

#[test]
fn cat_edge_cases() {
    let e = Env::init();
    e.container().create_file(Id::ROOT, "empty").unwrap();
    e.ok(&["mkdir", "/D"]);
    assert_eq!(e.ok(&["cat", "/empty"]), "");
    e.fails(&["cat", "/D"], "NOT_A_FILE");
    e.fails(&["cat", "/nope"], "NOT_FOUND");
    assert_eq!(e.run(&["cat"]).status.code(), Some(2));
}

#[test]
fn sealed_content_is_locked() {
    let e = Env::init();
    let c = e.container();
    c.encryption().add_key(&[7; 32], "test").unwrap();
    let f = c
        .create_file_with_content(
            Id::ROOT,
            "secret",
            b"hidden",
            "text/plain",
            NodeOptions::new(),
            VersionOptions::new().sealed(true),
        )
        .unwrap();
    assert_eq!(c.read(f).unwrap().unwrap(), b"hidden");
    drop(c);
    e.fails(&["cat", "/secret"], "LOCKED");
    e.fails(&["cp", "/secret", &host(e.path("out"))], "LOCKED");
    assert!(!e.path("out").exists(), "a failed copy leaves no local file");
    let v = e.json(&["ls", "-l"]);
    assert_eq!(v["entries"][0]["sealed"], true);
}

#[test]
fn cp_to_host_copies_out() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("a.txt", b"A")), "/ü x.txt"]);
    assert_eq!(e.run(&["cp", "/ü x.txt", "host:-"]).stdout, b"A");
    let target = e.path("out.txt");
    let t = host(&target);
    let v = e.json(&["cp", "/ü x.txt", &t]);
    assert_eq!(v["files"][0]["local"], target.to_str().unwrap());
    assert_eq!(v["files"][0]["path"], "/ü x.txt");
    assert_eq!(v["files"][0]["size"], 1);
    assert_eq!(fs::read(&target).unwrap(), b"A");
    // never overwrite without -f/--force
    e.fails(&["cp", "/ü x.txt", &t], "EXISTS");
    assert_eq!(fs::read(&target).unwrap(), b"A");
    e.ok(&["cp", &host(e.local("b", b"B")), "/ü x.txt"]);
    e.ok(&["cp", "--force", "/ü x.txt", &t]);
    assert_eq!(fs::read(&target).unwrap(), b"B");
    e.ok(&["cp", &host(e.local("c", b"C")), "/ü x.txt"]);
    e.ok(&["cp", "-f", "/ü x.txt", &t]);
    assert_eq!(fs::read(&target).unwrap(), b"C");
    // into an existing directory under the file's name
    fs::create_dir(e.path("dir")).unwrap();
    e.ok(&["cp", "/ü x.txt", &host(e.path("dir"))]);
    assert_eq!(fs::read(e.path("dir/ü x.txt")).unwrap(), b"C");
    e.fails(&["cp", "/nope", &t], "NOT_FOUND");
    e.fails(&["cp", "/", "host:-"], "IS_A_FOLDER");
}

#[test]
fn cp_of_several_sources_to_host_needs_a_directory() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("a", b"A")), "/a"]);
    e.ok(&["cp", &host(e.local("b", b"B")), "/b"]);
    assert_eq!(e.run(&["cp", "/a", "/b", "host:-"]).stdout, b"AB");
    e.fails(&["cp", "/a", "/b", &host(e.path("nodir"))], "NOT_A_FOLDER");
    fs::create_dir(e.path("d")).unwrap();
    let v = e.json(&["cp", "/a", "/b", &host(e.path("d"))]);
    assert_eq!(v["files"].as_array().unwrap().len(), 2);
    assert_eq!(fs::read(e.path("d/b")).unwrap(), b"B");
}

#[test]
fn cp_r_copies_a_folder_out() {
    let e = Env::init();
    e.local("src/a.txt", b"a");
    e.local("src/sub/b.txt", b"b");
    e.ok(&["cp", "-r", &host(e.path("src")), "/"]);
    e.container().create_folder(e.container().node_at("src").unwrap().id, "empty").unwrap();
    e.fails(&["cp", "/src", &host(e.path("x"))], "IS_A_FOLDER");
    let out = e.path("out");
    let o = host(&out);
    let v = e.json(&["cp", "-r", "/src", &o]);
    assert_eq!(v["files"].as_array().unwrap().len(), 2);
    assert_eq!(fs::read(out.join("a.txt")).unwrap(), b"a");
    assert_eq!(fs::read(out.join("sub/b.txt")).unwrap(), b"b");
    assert!(out.join("empty").is_dir());
    // into an existing directory: under the folder's name
    e.ok(&["cp", "-r", "/src", &o]);
    assert_eq!(fs::read(out.join("src/sub/b.txt")).unwrap(), b"b");
    // never overwrite without --force
    e.fails(&["cp", "-r", "/src", &o], "EXISTS");
    e.ok(&["cp", "-r", "--force", "/src", &o]);
    assert_eq!(e.run(&["cp", "-r", "/src", "host:-"]).status.code(), Some(2));
}

#[test]
fn location_prefixes() {
    let e = Env::init();
    let l = host(e.local("a.txt", b"A"));
    // a container name that looks like a prefix needs a leading /
    e.ok(&["cp", &l, "/host:notes"]);
    assert_eq!(e.ok(&["cat", "/host:notes"]), "A");
    assert_eq!(e.ok(&["ls"]), "host:notes\n");
    e.ok(&["cp", "/host:notes", "/x:y"]);
    e.ok(&["mv", "/x:y", "/z:w"]);
    e.ok(&["rm", "/z:w"]);
    // an unknown prefix is a usage error
    for args in [&["cp", "server:a", "/b"][..], &["cp", "/a.txt", "x:y"], &["ls", "s3:x"], &["cat", "host+x:y"]] {
        let out = e.run(args);
        assert_eq!(out.status.code(), Some(2), "{args:?}");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains("unknown location") && err.contains("must start with '/'"), "{err}");
    }
    // host: on the other commands is a usage error with a hint
    for cmd in ["cat", "ls", "tree", "stat", "mkdir", "rm", "rmdir"] {
        let out = e.run(&[cmd, "host:x"]);
        assert_eq!(out.status.code(), Some(2), "{cmd}");
        assert!(String::from_utf8_lossy(&out.stderr).contains("cp"), "{cmd}: no hint");
    }
    let out = e.run(&["mv", &l, "/b"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("not yet supported"));
    let out = e.run(&["cp", &l, &host(e.path("b"))]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("use your shell"));
    let out = e.run(&["cp", &l, "/host:notes", "/"]);
    assert_eq!(out.status.code(), Some(2), "sources in two locations");
    for gone in ["put", "get"] {
        assert_eq!(e.run(&[gone, "/a"]).status.code(), Some(2), "{gone} still exists");
    }
}

/// The peak resident memory of a process in KiB while it runs (Linux only),
/// polled until it exits.
#[cfg(target_os = "linux")]
fn watch_peak(pid: u32) -> std::thread::JoinHandle<u64> {
    std::thread::spawn(move || {
        let mut peak = 0;
        while let Ok(status) = fs::read_to_string(format!("/proc/{pid}/status")) {
            let Some(line) = status.lines().find(|l| l.starts_with("VmHWM:")) else { break };
            let kib: u64 = line.split_whitespace().nth(1).unwrap().parse().unwrap();
            peak = peak.max(kib);
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        peak
    })
}

/// Runs `args` with `input` piped to stdin in 64 KiB pieces and returns
/// stdout and the peak resident memory in KiB (0 where it cannot be seen).
fn piped(e: &Env, args: &[&str], input: &[u8]) -> (Vec<u8>, u64) {
    use std::io::{Read, Write};
    use std::process::Stdio;
    let mut child = e.cmd(args).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    #[cfg(target_os = "linux")]
    let peak = watch_peak(child.id());
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = child.stdout.take().unwrap();
    let reader = std::thread::spawn(move || {
        let mut out = Vec::new();
        stdout.read_to_end(&mut out).unwrap();
        out
    });
    for piece in input.chunks(64 << 10) {
        stdin.write_all(piece).unwrap();
    }
    drop(stdin);
    let out = reader.join().unwrap();
    assert!(child.wait().unwrap().success(), "{args:?} failed");
    #[cfg(target_os = "linux")]
    let kib = peak.join().unwrap();
    #[cfg(not(target_os = "linux"))]
    let kib = 0;
    (out, kib)
}

#[test]
fn large_put_and_cat_stream_through_pipes() {
    use std::io::Read;
    const SIZE: usize = 20 << 20;
    let e = Env::new();
    e.ok(&["init", "--chunk-size", "1048576"]);
    let data: Vec<u8> = (0..SIZE).map(|i| (i % 251) as u8 ^ (i >> 16) as u8).collect();

    // what the binary needs anyway, to compare with
    let (_, put_base) = piped(&e, &["cp", "host:-", "/small.bin"], b"small");
    let (_, cat_base) = piped(&e, &["cp", "/small.bin", "host:-"], b"");
    let (_, put_peak) = piped(&e, &["cp", "host:-", "/big.bin"], &data);
    let (out, cat_peak) = piped(&e, &["cp", "/big.bin", "host:-"], b"");
    assert!(out == data, "cp to host:- returned other bytes");
    let (out, _) = piped(&e, &["cat", "/big.bin"], b"");
    assert!(out == data, "cat returned other bytes");
    // holding the 20 MiB anywhere would need 20 MiB more than the baseline
    assert!(put_peak < put_base + (10 << 10), "cp in: {put_peak} KiB, {put_base} KiB for 5 bytes");
    assert!(cat_peak < cat_base + (10 << 10), "cp out: {cat_peak} KiB, {cat_base} KiB for 5 bytes");

    let c = e.container();
    let f = c.node_at("big.bin").unwrap();
    assert_eq!(c.version(f.head.unwrap()).unwrap().size, SIZE as u64);
    let mut r = c.open_reader(f.id, ReadOptions::new().range(SIZE as u64 - 3, SIZE as u64)).unwrap();
    let mut tail = Vec::new();
    r.read_to_end(&mut tail).unwrap();
    assert_eq!(tail, data[SIZE - 3..]);
}
