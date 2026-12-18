//! cp between the host and the container, and cat.

mod common;

use std::fs;

use amqhora::{FileOptions, Id, ReadOptions, VersionOptions};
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
    let f = c.create_file(Id::ROOT, "log.txt", FileOptions::new()).unwrap();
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
    // the variable is no --author where that is refused: out to host:
    let out = e.cmd(&["cp", "/a", &host(e.path("out.txt"))]).env("AMQHORA_AUTHOR", "Bob").output().unwrap();
    assert_ok(&out, &["cp", "/a", "host:out.txt"]);
    assert_eq!(e.run(&["cp", "--author", "Ann", "/a", &host(e.path("again.txt"))]).status.code(), Some(2));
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
    // -p with folders to make: stdin is staged, and imported with them
    let out = e.run_in(&["--json", "cp", "-p", "-m", "note", "host:-", "/P/Q/s.md"], b"# staged");
    assert_ok(&out, &["cp"]);
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(v["files"][0]["path"], "/P/Q/s.md");
    assert_eq!(v["files"][0]["local"], "-");
    assert_eq!(v["files"][0]["media_type"], "text/markdown");
    assert_eq!(e.ok(&["cat", "/P/Q/s.md"]), "# staged");
    assert_eq!(e.json(&["log", "/P/Q/s.md"])["versions"][0]["comment"], "note");
}

// A source that is not a plain file, such as a pipe, is staged as a copy
// of what it reads; a link given is followed.
#[cfg(unix)]
#[test]
fn cp_from_host_stages_pipes_and_links_as_copies_of_what_they_read() {
    let e = Env::init();
    let b = host(e.local("b.txt", b"B"));
    std::os::unix::fs::symlink(e.path("b.txt"), e.path("link.txt")).unwrap();
    e.ok(&["mkdir", "/D"]);
    let out = e.run_in(&["cp", "host:/dev/stdin", &b, &host(e.path("link.txt")), "/D"], b"from a pipe");
    assert_ok(&out, &["cp"]);
    assert_eq!(e.ok(&["ls", "/D"]), "b.txt\nlink.txt\nstdin\n");
    assert_eq!(e.ok(&["cat", "/D/stdin"]), "from a pipe");
    assert_eq!(e.ok(&["cat", "/D/link.txt"]), "B");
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
    let f = c.create_file(Id::ROOT, "ro", FileOptions::new()).unwrap();
    c.set_writable(f, false).unwrap();
    drop(c);
    e.fails(&["cp", &l, "/ro"], "NOT_WRITABLE");
    assert_eq!(e.run(&["cp", &l]).status.code(), Some(2));
    // -p checks the names of the folders it would make, before anything is read
    e.fails(&["cp", "-p", &l, "/New/bad\u{1}name/a.txt"], "INVALID_NAME");
    e.fails(&["ls", "/New"], "NOT_FOUND");
    // a directory goes into a folder, never onto a file
    e.local("Dir/x", b"x");
    e.fails(&["cp", "-r", &host(e.path("Dir")), "/a.txt"], "NOT_A_FOLDER");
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
    e.container().create_file(Id::ROOT, "empty", FileOptions::new()).unwrap();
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
        .create_file(
            Id::ROOT,
            "secret",
            FileOptions::new()
                .content(b"hidden")
                .version(VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)),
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

// A file whose head is sealed stays sealed: without a way to unlock, every
// write onto it fails with LOCKED and the file keeps its versions; with
// --allow-plain each writes a plain version. With the key it is sealed
// (tests/encryption.rs).
#[test]
fn writes_onto_sealed_content_without_the_key_are_locked_unless_allow_plain() {
    let e = Env::init();
    let c = e.container();
    c.encryption().add_key(&[7; 32], "test").unwrap();
    let f = c
        .create_file(
            Id::ROOT,
            "secret",
            FileOptions::new()
                .content(b"hidden")
                .version(VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)),
        )
        .unwrap();
    c.create_file(
        Id::ROOT,
        "plain",
        FileOptions::new().content(b"open").version(VersionOptions::new().media_type("text/plain")),
    )
    .unwrap();
    c.create_file(Id::ROOT, "empty", FileOptions::new()).unwrap();
    drop(c);
    // makes the current version of /secret sealed again
    let reseal = || {
        let c = e.container();
        c.encryption().unlock_with_key(&[7; 32]).unwrap();
        c.write(f, b"hidden", VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed))
            .unwrap();
    };
    let zero = host(e.local("zero", b""));
    let x = host(e.local("x", b"new"));
    let into = host(e.local("dir/secret", b"new"));
    // no content is content too: the empty version would have been sealed
    let writes: [(&[&str], &[u8]); 6] = [
        (&["cp", &x, "/secret"], b""),
        (&["cp", "/plain", "/secret"], b""),
        (&["cp", "/empty", "/secret"], b""),
        (&["cp", &zero, "/secret"], b""),
        (&["cp", "host:-", "/secret"], b"stdin"),
        // into the folder under the local file's name
        (&["cp", &into, "/"], b""),
    ];
    for (args, stdin) in writes {
        reseal();
        let versions = || e.json(&["log", "/secret"])["versions"].as_array().unwrap().len();
        let before = versions();
        let out = e.run_in(args, stdin);
        assert_fails(&out, "LOCKED", args);
        assert_eq!(versions(), before, "{args:?}");
        let plain: Vec<&str> = [&args[..1], &["--allow-plain"], &args[1..]].concat();
        let out = e.run_in(&plain, stdin);
        assert_ok(&out, &plain);
        assert!(out.stderr.is_empty(), "{plain:?}: {}", String::from_utf8_lossy(&out.stderr));
        let stat = e.json(&["stat", "/secret"]);
        assert_eq!(stat["head"]["sealed"], false, "{plain:?}");
        e.ok(&["cat", "/secret"]);
    }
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
    // mv between two places outside the container is the shell's
    let out = e.run(&["mv", &l, &host(e.path("b"))]);
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("use your shell"));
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

// Names from the container become local names only if they are portable
// file names, by the rules of an export to a folder, on every platform: a
// name with `\` or `:`, one Windows reserves, one ending in a dot or space,
// a sealed name shown as `?<ID>` and two names differing only in case all
// fail with UNPORTABLE_NAME before anything is written.
#[test]
fn cp_to_host_refuses_unportable_names() {
    let e = Env::init();
    let c = e.container();
    let file = |parent: Id, name: &str| {
        c.create_file(
            parent,
            name,
            FileOptions::new().content(b"x").version(VersionOptions::new().media_type("text/plain")),
        )
        .unwrap()
    };
    let names = ["a\\b", "c:d", "C:", "CON", "nul.txt", "com1", "dot.", "space ", "q?", "..\\up"];
    for name in names {
        file(Id::ROOT, name);
    }
    let d = e.path("into");
    fs::create_dir(&d).unwrap();
    for name in names {
        e.fails(&["cp", &format!("/{name}"), &host(&d)], "UNPORTABLE_NAME");
        assert_eq!(fs::read_dir(&d).unwrap().count(), 0, "{name}");
        // a local name of the caller's own choosing is fine
        e.ok(&["cp", "--force", &format!("/{name}"), &host(d.join("ok"))]);
        fs::remove_file(d.join("ok")).unwrap();
    }
    // in a folder copied with -r: nothing is written, not even the folder
    let tree = c.create_folder(Id::ROOT, "tree").unwrap();
    file(tree, "fine.txt");
    e.fails(&["cp", "/tree/fine.txt", "/CON", &host(&d)], "UNPORTABLE_NAME");
    assert_eq!(fs::read_dir(&d).unwrap().count(), 0);
    let sub = c.create_folder(tree, "sub").unwrap();
    file(sub, "aux.c");
    let out = e.path("out");
    e.fails(&["cp", "-r", "/tree", &host(&out)], "UNPORTABLE_NAME");
    assert!(!out.exists());
    c.trash().delete(sub).unwrap();
    // names that differ only in case
    file(tree, "Fine.TXT");
    e.fails(&["cp", "-r", "/tree", &host(&out)], "UNPORTABLE_NAME");
    assert!(!out.exists());
    fs::create_dir(&out).unwrap();
    e.fails(&["cp", "/tree/fine.txt", "/tree/Fine.TXT", &host(&out)], "UNPORTABLE_NAME");
    assert_eq!(fs::read_dir(&out).unwrap().count(), 0);
    // a sealed name needs the key, which unseals it into a local name
    let hidden = c.create_folder(Id::ROOT, "hidden").unwrap();
    c.encryption().add_key(&[7; 32], "test").unwrap();
    c.create_file(hidden, "secret name", FileOptions::new().sealed_name(true)).unwrap();
    c.create_file(hidden, "CON", FileOptions::new().sealed_name(true)).unwrap();
    drop(c);
    let out = e.path("hidden-out");
    e.fails(&["cp", "-r", "/hidden", &host(&out)], "LOCKED");
    assert!(!out.exists());
    let key = e.local("unlock.key", &[7; 32]);
    let key = key.display().to_string();
    let m = e.fails(&["--unlock-key-file", &key, "cp", "-r", "/hidden", &host(&out)], "UNPORTABLE_NAME");
    assert!(m.contains("/hidden/CON"), "{m}");
    assert!(!out.exists());
}

// --force replaces a local file only once the copy is complete: a copy that
// fails halfway leaves the file as it was, and no temporary file.
#[test]
fn cp_force_keeps_the_local_file_when_the_copy_fails() {
    let e = Env::new();
    e.ok(&["init", "--chunk-size", "4"]);
    e.ok(&["cp", &host(e.local("in", b"abcdefghij")), "/f"]);
    let db = rusqlite::Connection::open(&e.file).unwrap();
    db.execute_batch("UPDATE blob_chunks SET data = x'00' WHERE seq = 2").unwrap();
    drop(db);
    let d = e.path("d");
    fs::create_dir(&d).unwrap();
    let target = d.join("f");
    fs::write(&target, b"keep me").unwrap();
    e.fails(&["cp", "--force", "/f", &host(&target)], "CORRUPT");
    assert_eq!(fs::read(&target).unwrap(), b"keep me");
    assert_eq!(fs::read_dir(&d).unwrap().count(), 1, "a temporary file is left");
    e.fails(&["cp", "--force", "/f", &host(&d)], "CORRUPT");
    assert_eq!(fs::read(&target).unwrap(), b"keep me");
    assert_eq!(fs::read_dir(&d).unwrap().count(), 1, "a temporary file is left");
}

// With --force the temporary name is short, so a long name still works.
#[test]
fn cp_force_to_host_with_a_long_name() {
    let e = Env::init();
    let name = "n".repeat(250);
    e.ok(&["cp", &host(e.local("a", b"A")), &format!("/{name}")]);
    fs::create_dir(e.path("out")).unwrap();
    let target = e.path("out").join(&name);
    fs::write(&target, b"old").unwrap();
    e.ok(&["cp", "--force", &format!("/{name}"), &host(e.path("out"))]);
    assert_eq!(fs::read(&target).unwrap(), b"A");
    assert_eq!(fs::read_dir(e.path("out")).unwrap().count(), 1, "a temporary file is left");
}

// Without --force an existing local file anywhere in the plan stops the copy
// before the first write, and no local path is planned twice.
#[test]
fn cp_to_host_checks_every_target_first() {
    let e = Env::init();
    e.local("src/a.txt", b"a");
    e.local("src/sub/b.txt", b"b");
    e.ok(&["cp", "-r", &host(e.path("src")), "/"]);
    let out = e.path("out");
    // out exists: /src goes to out/src
    e.local("out/src/sub/b.txt", b"mine");
    e.fails(&["cp", "-r", "/src", &host(&out)], "EXISTS");
    assert!(!out.join("src/a.txt").exists(), "a file was written before the check");
    assert_eq!(fs::read(out.join("src/sub/b.txt")).unwrap(), b"mine");
    // the root and a folder in it both reach dir/src
    fs::create_dir(e.path("dir")).unwrap();
    e.fails(&["cp", "-r", "/", "/src", &host(e.path("dir"))], "INVALID_ARGUMENT");
    assert_eq!(fs::read_dir(e.path("dir")).unwrap().count(), 0, "something was written");
}

// cp -r from the host does not follow links inside a directory, and checks
// every name before the first write.
#[cfg(unix)]
#[test]
fn cp_r_from_host_skips_links_and_checks_names_first() {
    let e = Env::init();
    e.local("src/a.txt", b"a");
    std::os::unix::fs::symlink(e.path("src"), e.path("src/loop")).unwrap();
    std::os::unix::fs::symlink(e.path("src/a.txt"), e.path("src/link.txt")).unwrap();
    e.ok(&["cp", "-r", &host(e.path("src")), "/"]);
    assert_eq!(e.ok(&["ls", "/src"]), "a.txt\n");
    e.local("bad/a.txt", b"a");
    e.local("bad/sub/x\u{1}y", b"x");
    e.fails(&["cp", "-r", &host(e.path("bad")), "/"], "INVALID_NAME");
    e.fails(&["ls", "/bad"], "NOT_FOUND");
    use std::os::unix::ffi::OsStrExt;
    let odd = e.path("odd");
    fs::create_dir(&odd).unwrap();
    fs::write(odd.join("a.txt"), b"a").unwrap();
    // APFS (macOS) refuses names that are not UTF-8: nothing to test there
    if fs::write(odd.join(std::ffi::OsStr::from_bytes(b"\xff")), b"x").is_ok() {
        e.fails(&["cp", "-r", &host(&odd), "/"], "INVALID_NAME");
        e.fails(&["ls", "/odd"], "NOT_FOUND");
    }
}

// cp to host: never writes over the open container, by its own path, a link
// to it, or (on Unix) a hard link; with or without --force.
#[test]
fn cp_to_host_refuses_the_container_itself() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("x", b"x")), "/x"]);
    let before = fs::read(&e.file).unwrap();
    let mut targets = vec![e.file.clone()];
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&e.file, e.path("link.amqhora")).unwrap();
        fs::hard_link(&e.file, e.path("hard.amqhora")).unwrap();
        targets.push(e.path("link.amqhora"));
        targets.push(e.path("hard.amqhora"));
    }
    for t in &targets {
        e.fails(&["cp", "-f", "/x", &host(t)], "SAME_FILE");
        e.fails(&["cp", "/x", &host(t)], "SAME_FILE");
    }
    assert_eq!(fs::read(&e.file).unwrap(), before);
    assert_eq!(e.ok(&["cat", "/x"]), "x");
}

// cp from host: never reads the open container into itself, by its own
// path, a link to it, a hard link (on Unix), or in a directory copied with
// -r; nothing is copied.
#[test]
fn cp_from_host_refuses_the_container_itself() {
    let e = Env::init();
    let before = e.ok(&["ls", "-a", "/"]);
    let mut sources = vec![e.file.clone()];
    let inner = e.path("inner");
    fs::create_dir(&inner).unwrap();
    fs::write(inner.join("a.txt"), b"a").unwrap();
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&e.file, e.path("link.amqhora")).unwrap();
        fs::hard_link(&e.file, inner.join("hard.amqhora")).unwrap();
        sources.push(e.path("link.amqhora"));
        sources.push(inner.join("hard.amqhora"));
    }
    for s in &sources {
        e.fails(&["cp", &host(s), "/"], "SAME_FILE");
        e.fails(&["cp", &host(s), "/copy.amqhora"], "SAME_FILE");
    }
    e.fails(&["cp", "-r", &host(e.dir.path()), "/"], "SAME_FILE");
    #[cfg(unix)]
    e.fails(&["cp", "-r", &host(&inner), "/"], "SAME_FILE");
    assert_eq!(e.ok(&["ls", "-a", "/"]), before);
}

// cp to host: never writes the container's journal, WAL or shared-memory
// file, with or without --force.
#[test]
fn cp_to_host_refuses_the_containers_side_files() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("x", b"x")), "/x"]);
    let name = e.file.file_name().unwrap().to_str().unwrap().to_string();
    for suffix in ["-journal", "-wal", "-shm"] {
        let side = e.path(&format!("{name}{suffix}"));
        e.fails(&["cp", "-f", "/x", &host(&side)], "SAME_FILE");
        e.fails(&["cp", "/x", &host(&side)], "SAME_FILE");
        assert!(!side.exists(), "{suffix} written");
        fs::write(&side, b"").unwrap();
        e.fails(&["cp", "-f", "/x", &host(&side)], "SAME_FILE");
        assert_eq!(fs::read(&side).unwrap(), b"", "{suffix} overwritten");
        fs::remove_file(&side).unwrap();
    }
    // into a directory: the planned name is checked too
    e.ok(&["mkdir", "/d"]);
    e.ok(&["cp", "/x", &format!("/d/{name}-wal")]);
    e.fails(&["cp", "-f", &format!("/d/{name}-wal"), &host(e.dir.path())], "SAME_FILE");
    assert!(!e.path(&format!("{name}-wal")).exists());
    assert_eq!(e.ok(&["cat", "/x"]), "x");
}

// cp host:… into a folder checks what it can before the first write: no
// two sources with the same name, a directory not meeting a file, the depth.
#[test]
fn cp_from_host_checks_targets_first() {
    let e = Env::init();
    let a = host(e.local("a/x", b"a"));
    let b = host(e.local("b/x", b"b"));
    e.ok(&["mkdir", "/in"]);
    e.fails(&["cp", &a, &b, "/in"], "INVALID_ARGUMENT");
    assert_eq!(e.ok(&["ls", "/in"]), "");
    e.fails(&["cp", "-p", &a, &b, "/new/"], "INVALID_ARGUMENT");
    e.fails(&["ls", "/new"], "NOT_FOUND");
    // a local directory meets a file deep inside: nothing written
    e.local("d/a.txt", b"a");
    e.local("d/sub/b.txt", b"b");
    e.local("d/sub2/c.txt", b"c");
    e.ok(&["mkdir", "/d", "/d/sub"]);
    e.ok(&["cp", &host(e.local("f", b"f")), "/d/sub2"]);
    e.fails(&["cp", "-r", &host(e.path("d")), "/"], "NOT_A_FOLDER");
    assert_eq!(e.ok(&["ls", "/d"]), "sub/\nsub2\n");
    assert_eq!(e.ok(&["ls", "/d/sub"]), "");
    // too deep: nothing written
    let deep = "/q".repeat(254);
    e.ok(&["mkdir", "-p", &deep]);
    e.local("t/u/v.txt", b"v");
    e.fails(&["cp", "-r", &host(e.path("t")), &deep], "NESTED_TOO_DEEP");
    e.fails(&["ls", &format!("{deep}/t")], "NOT_FOUND");
}

// --force keeps the permission bits of the file it replaces.
#[cfg(unix)]
#[test]
fn cp_force_keeps_the_mode() {
    use std::os::unix::fs::PermissionsExt;
    let e = Env::init();
    e.ok(&["cp", &host(e.local("in", b"new")), "/f"]);
    let target = e.local("out", b"old");
    fs::set_permissions(&target, fs::Permissions::from_mode(0o640)).unwrap();
    e.ok(&["cp", "-f", "/f", &host(&target)]);
    assert_eq!(fs::read(&target).unwrap(), b"new");
    assert_eq!(fs::metadata(&target).unwrap().permissions().mode() & 0o7777, 0o640);
}

// Files without content and empty local files in every direction: out to a
// 0-byte local file (with -f over an existing one), in -r folders, and a
// 0-byte local file in as a new version.
#[test]
fn empty_content_in_every_direction() {
    let e = Env::init();
    e.ok(&["mkdir", "/D"]);
    let c = e.container();
    let d = c.node_at("D").unwrap().id;
    c.create_file(d, "none", FileOptions::new()).unwrap();
    c.create_file(Id::ROOT, "none", FileOptions::new()).unwrap();
    drop(c);
    e.ok(&["cp", &host(e.local("a.txt", b"a")), "/D/a.txt"]);
    // out: a 0-byte file, and with -f over an existing one
    let out = e.path("none");
    let j = e.json(&["cp", "/none", &host(&out)]);
    assert_eq!(j["files"][0]["size"], 0);
    assert_eq!(fs::read(&out).unwrap(), b"");
    fs::write(&out, b"old").unwrap();
    e.fails(&["cp", "/none", &host(&out)], "EXISTS");
    e.ok(&["cp", "-f", "/none", &host(&out)]);
    assert_eq!(fs::read(&out).unwrap(), b"");
    // a folder with such a file, out and back in
    let dir = e.path("out");
    e.ok(&["cp", "-r", "/D", &host(&dir)]);
    assert_eq!(fs::read(dir.join("none")).unwrap(), b"");
    assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"a");
    e.ok(&["cp", "-r", "/D", "/E"]);
    assert_eq!(e.json(&["stat", "/E/none"])["head"], serde_json::Value::Null);
    let j = e.json(&["cp", "-r", &host(&dir), "/D"]);
    assert_eq!(j["files"].as_array().unwrap().len(), 2);
    // in: a 0-byte local file onto a file with content, and onto one without
    let zero = e.local("zero", b"");
    let text = e.ok(&["cp", &host(&zero), "/D/a.txt"]);
    assert!(text.starts_with("updated /D/a.txt: version "), "{text}");
    assert!(text.contains(", 0 bytes"), "{text}");
    assert_eq!(e.ok(&["cat", "/D/a.txt"]), "");
    assert_eq!(e.json(&["stat", "/D/a.txt"])["head"]["media_type"], "text/plain");
    let j = e.json(&["cp", &host(&zero), "/none"]);
    assert_eq!(j["files"][0]["action"], "updated");
    assert_eq!(j["files"][0]["size"], 0);
    assert_eq!(j["files"][0]["same_content"], false);
    let j = e.json(&["cp", &host(&zero), "/new"]);
    assert_eq!(j["files"][0]["action"], "created");
    assert_eq!(j["files"][0]["size"], 0);
}

// The side-file guard resolves a container reached through a link: the
// journal, WAL and shared-memory files next to the link and next to the real
// file are both refused, also when the link has another name.
#[cfg(unix)]
#[test]
fn cp_to_host_refuses_side_files_of_a_linked_container() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("x", b"x")), "/x"]);
    let links = e.path("links");
    fs::create_dir(&links).unwrap();
    let link = links.join("other.amqhora");
    std::os::unix::fs::symlink(&e.file, &link).unwrap();
    let real = e.file.file_name().unwrap().to_str().unwrap().to_string();
    let run = |args: &[&str]| {
        let mut full = vec!["-f", link.to_str().unwrap()];
        full.extend_from_slice(args);
        bare(&full).output().unwrap()
    };
    for suffix in ["-journal", "-wal", "-shm"] {
        for side in [e.path(&format!("{real}{suffix}")), links.join(format!("other.amqhora{suffix}"))] {
            for force in [false, true] {
                let mut args = vec!["cp"];
                if force {
                    args.push("-f");
                }
                let target = host(&side);
                args.extend(["/x", &target]);
                let out = run(&args);
                assert_fails(&out, "SAME_FILE", &args);
                assert!(!side.exists(), "{} written", side.display());
            }
        }
    }
    // a file of another name next to the real file is fine
    let fine = e.path(&format!("{real}-other"));
    let target = host(&fine);
    assert_ok(&run(&["cp", "/x", &target]), &["cp", "/x", &target]);
    assert_eq!(fs::read(&fine).unwrap(), b"x");
}

// On file systems that usually ignore case, a side file's name in other
// case is the side file.
#[cfg(any(target_os = "macos", windows))]
#[test]
fn cp_to_host_refuses_side_files_in_other_case() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("x", b"x")), "/x"]);
    let name = e.file.file_name().unwrap().to_str().unwrap().to_ascii_uppercase();
    for suffix in ["-JOURNAL", "-Wal", "-shm"] {
        let side = e.path(&format!("{name}{suffix}"));
        e.fails(&["cp", "-f", "/x", &host(&side)], "SAME_FILE");
        e.fails(&["cp", "/x", &host(&side)], "SAME_FILE");
    }
}

/// Whether this process can read a file it took every permission from:
/// as root it can, so a test of an unreadable file cannot run.
#[cfg(unix)]
fn unreadable(p: &std::path::Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(p, fs::Permissions::from_mode(0o000)).unwrap();
    fs::File::open(p).is_err()
}

// cp and mv from the host write everything in one import: an unreadable
// file in the middle leaves the container as it was, and mv keeps its
// source.
#[cfg(unix)]
#[test]
fn a_failed_cp_from_host_leaves_nothing_in_the_container() {
    let e = Env::init();
    e.local("D/a", b"a");
    let b = e.local("D/sub/b", b"b");
    e.local("D/sub/c", b"c");
    e.ok(&["mkdir", "/In"]);
    e.ok(&["cp", &host(e.local("old", b"old")), "/In/a"]);
    if !unreadable(&b) {
        return;
    }
    e.fails(&["cp", "-r", &host(e.path("D")), "/"], "IO");
    e.fails(&["mv", &host(e.path("D")), "/"], "IO");
    assert_eq!(e.ok(&["ls", "/"]), "In/\n");
    assert!(e.path("D/a").exists());
    // several sources, one of them an update: nothing written
    e.fails(&["cp", &host(e.path("D/a")), &host(&b), &host(e.path("D/sub/c")), "/In"], "IO");
    assert_eq!(e.ok(&["ls", "/In"]), "a\n");
    assert_eq!(e.ok(&["cat", "/In/a"]), "old");
    assert_eq!(e.json(&["log", "/In/a"])["versions"].as_array().unwrap().len(), 1);
    // -p: the folders it would make are not made
    e.fails(&["cp", "-p", &host(e.path("D/a")), &host(&b), "/New/Deep/"], "IO");
    e.fails(&["ls", "/New"], "NOT_FOUND");
    assert_eq!(e.ok(&["trash"]), "");
}

/// What a test compares before and after a failed copy: the tree, each
/// file's versions (also those in the trash), what `stat` says of it, and
/// the trash.
fn state(e: &Env, files: &[&str]) -> Vec<serde_json::Value> {
    let mut all = vec![e.json(&["tree", "/"]), e.json(&["trash"])];
    for f in files {
        all.push(e.json(&["log", "-a", f]));
        all.push(e.json(&["stat", f]));
    }
    all
}

/// The names in the container's directory that a copy stages in.
fn staged_left(e: &Env) -> Vec<String> {
    let names = fs::read_dir(e.dir.path()).unwrap().map(|d| d.unwrap().file_name().to_string_lossy().into_owned());
    names.filter(|n| n.starts_with(".amq")).collect()
}

// cp -r from the host is one import: when it gives existing files new
// versions and then fails at a later file, every file keeps its versions
// and head, also the oldest one that a new version prunes (3 copies are
// kept besides the current one), nothing new is made, and the staged
// directory is gone. The message names the local file, not where it was
// staged.
#[cfg(unix)]
#[test]
fn a_cp_from_host_that_fails_after_updates_changes_nothing() {
    let e = Env::init();
    let d = e.path("D");
    for k in 1..=4 {
        e.local("D/a.txt", format!("a{k}").as_bytes());
        e.local("D/b.txt", format!("b{k}").as_bytes());
        e.local("D/sub/z.txt", format!("z{k}").as_bytes());
        e.ok(&["cp", "-r", &host(&d), "/"]);
    }
    e.local("D/a.txt", b"a5");
    e.local("D/b.txt", b"b5");
    e.local("D/new.txt", b"new");
    e.local("D/sub/deeper/n.txt", b"n");
    let z = e.local("D/sub/z.txt", b"z5");
    let files = ["/D/a.txt", "/D/b.txt", "/D/sub/z.txt"];
    let before = state(&e, &files);
    let labels = |log: &serde_json::Value| -> Vec<String> {
        log["versions"].as_array().unwrap().iter().map(|v| v["label"].as_str().unwrap().to_string()).collect()
    };
    assert_eq!(labels(&before[2]), ["1", "2", "3", "4"]);
    // a read that fails after the file opened (Linux's /proc/self/mem), after
    // a file that gets a new version
    #[cfg(target_os = "linux")]
    {
        e.fails(&["cp", &host(e.path("D/a.txt")), "host:/proc/self/mem", &host(e.path("D/b.txt")), "/D"], "IO");
        assert_eq!(state(&e, &files), before);
    }
    if !unreadable(&z) {
        return;
    }
    // into the folder that exists, as it is
    let err = e.fails(&["cp", "-r", "-m", "four", &host(&d), "/"], "IO");
    assert!(err.contains(&z.display().to_string()), "{err}");
    assert_eq!(state(&e, &files), before);
    // staged: several sources, a new name, -p
    for args in [
        vec!["cp", "-r", &host(e.path("D/a.txt")), &host(e.path("D/sub")), "/D"],
        vec!["cp", "-r", &host(&d), "/Copy"],
        vec!["cp", "-r", "-p", &host(&d), "/New/Deeper/"],
        vec!["mv", &host(&d), "/"],
    ] {
        let err = e.fails(&args.iter().map(|s| s.as_ref()).collect::<Vec<&str>>(), "IO");
        assert!(err.contains(&z.display().to_string()) && !err.contains(".amq"), "{args:?}: {err}");
        assert_eq!(state(&e, &files), before, "{args:?}");
    }
    assert!(e.path("D/a.txt").exists(), "mv keeps its source");
    assert_eq!(staged_left(&e), Vec::<String>::new());
    // readable again: all of it, each update pruning the oldest version
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(&z, fs::Permissions::from_mode(0o644)).unwrap();
    let v = e.json(&["cp", "-r", "-m", "four", &host(&d), "/"]);
    let actions: Vec<(&str, &str)> = v["files"]
        .as_array()
        .unwrap()
        .iter()
        .map(|f| (f["path"].as_str().unwrap(), f["action"].as_str().unwrap()))
        .collect();
    assert_eq!(
        actions,
        [
            ("/D/a.txt", "updated"),
            ("/D/b.txt", "updated"),
            ("/D/new.txt", "created"),
            ("/D/sub/deeper/n.txt", "created"),
            ("/D/sub/z.txt", "updated")
        ]
    );
    assert_eq!(labels(&e.json(&["log", "-a", "/D/sub/z.txt"])), ["2", "3", "4", "5"], "the first is pruned now");
    assert_eq!(e.ok(&["cat", "/D/sub/z.txt"]), "z5");
    assert_eq!(staged_left(&e), Vec::<String>::new());
}

// A read that fails after the file opened (Linux's /proc/self/mem opens but
// cannot be read from its start): nothing is made, also not the folders -p
// would make.
#[cfg(target_os = "linux")]
#[test]
fn a_cp_from_host_that_fails_while_reading_makes_nothing() {
    let e = Env::init();
    let a = host(e.local("a", b"a"));
    let c = host(e.local("c", b"c"));
    e.ok(&["mkdir", "/In"]);
    e.fails(&["cp", &a, "host:/proc/self/mem", &c, "/In"], "IO");
    assert_eq!(e.ok(&["ls", "/In"]), "");
    e.fails(&["cp", "-p", &a, "host:/proc/self/mem", "/New/Deep/"], "IO");
    assert_eq!(e.ok(&["ls", "/"]), "In/\n");
    // a single file: one write, which fails as a whole
    let err = e.fails(&["cp", "host:/proc/self/mem", "/In/m"], "IO");
    assert!(err.contains("/proc/self/mem"), "{err}");
    assert_eq!(e.ok(&["ls", "/In"]), "");
    assert_eq!(e.ok(&["trash"]), "");
}

// cp and mv to the host write every file under a temporary name and put
// them in place only once all are complete: damaged content in the middle
// leaves nothing behind, in a new directory or an existing one.
#[test]
fn a_failed_cp_to_host_leaves_nothing_behind() {
    let e = Env::new();
    e.ok(&["init", "--chunk-size", "4"]);
    e.ok(&["mkdir", "/Docs", "/Docs/s"]);
    for (name, text) in [("a", "content a"), ("b", "content b"), ("c", "content c"), ("s/d", "content d")] {
        e.ok(&["cp", &host(e.local(name, text.as_bytes())), &format!("/Docs/{name}")]);
    }
    let db = rusqlite::Connection::open(&e.file).unwrap();
    // the last of the 4-byte chunks of "content b"
    assert_eq!(db.execute("UPDATE blob_chunks SET data = x'00' WHERE data = x'62'", []).unwrap(), 1);
    drop(db);
    let out = e.path("out");
    e.fails(&["cp", "-r", "/Docs", &host(&out)], "CORRUPT");
    e.fails(&["mv", "/Docs", &host(&out)], "CORRUPT");
    assert!(!out.exists());
    fs::create_dir(&out).unwrap();
    e.fails(&["cp", "-r", "/Docs", &host(&out)], "CORRUPT");
    e.fails(&["cp", "/Docs/a", "/Docs/b", "/Docs/c", &host(&out)], "CORRUPT");
    e.fails(&["cp", "-r", "/Docs/s", "/Docs/b", &host(&out)], "CORRUPT");
    assert_eq!(fs::read_dir(&out).unwrap().count(), 0, "something is left");
    // -f: the files that were there stay as they were
    fs::write(out.join("a"), b"mine").unwrap();
    e.fails(&["cp", "-f", "/Docs/a", "/Docs/b", &host(&out)], "CORRUPT");
    assert_eq!(fs::read(out.join("a")).unwrap(), b"mine");
    assert_eq!(fs::read_dir(&out).unwrap().count(), 1, "something is left");
    assert_eq!(e.ok(&["ls", "/Docs"]), "a\nb\nc\ns/\n");
    // a copy that goes through puts everything in place, and only that
    e.ok(&["cp", "-r", "-f", "/Docs/s", "/Docs/a", "/Docs/c", &host(&out)]);
    let mut names: Vec<_> = fs::read_dir(&out).unwrap().map(|e| e.unwrap().file_name()).collect();
    names.sort();
    assert_eq!(names, ["a", "c", "s"]);
    assert_eq!(fs::read(out.join("s/d")).unwrap(), b"content d");
    assert_eq!(fs::read(out.join("a")).unwrap(), b"content a");
}

// A trailing / on a destination names a folder or directory that must
// exist: NOT_FOUND if it is missing, NOT_A_FOLDER if it is a file, in every
// direction; -p makes it from the host.
#[test]
fn a_trailing_slash_names_a_folder_that_must_exist() {
    let e = Env::init();
    let a = host(e.local("a", b"a"));
    e.ok(&["cp", &a, "/f.txt"]);
    e.ok(&["mkdir", "/F"]);
    for (args, code) in [
        (vec!["cp", "/f.txt", "/New/"], "NOT_FOUND"),
        (vec!["cp", "-r", "/F", "/New/"], "NOT_FOUND"),
        (vec!["cp", "/f.txt", "/f.txt/"], "NOT_A_FOLDER"),
        (vec!["mv", "/f.txt", "/New/"], "NOT_FOUND"),
        (vec!["mv", "/F", "/New/"], "NOT_FOUND"),
        (vec!["mv", "/F", "/f.txt/"], "NOT_A_FOLDER"),
        (vec!["cp", &a, "/New/"], "NOT_FOUND"),
        (vec!["cp", &a, "/f.txt/"], "NOT_A_FOLDER"),
    ] {
        e.fails(&args, code);
    }
    assert_eq!(e.ok(&["ls", "/"]), "F/\nf.txt\n");
    // an existing folder with a trailing /: into it
    e.ok(&["cp", "/f.txt", "/F/"]);
    e.ok(&["mv", "/f.txt", "/F/g.txt"]);
    e.ok(&["cp", "-p", &a, "/P/Q/"]);
    assert_eq!(e.ok(&["ls", "/F"]), "f.txt\ng.txt\n");
    assert_eq!(e.ok(&["ls", "/P/Q"]), "a\n");
    // to the host
    let out = format!("{}/", e.path("out").display());
    e.fails(&["cp", "/F/f.txt", &format!("host:{out}")], "NOT_FOUND");
    e.fails(&["cp", "-r", "/F", &format!("host:{out}")], "NOT_FOUND");
    e.fails(&["mv", "/F", &format!("host:{out}")], "NOT_FOUND");
    e.fails(&["cp", "/F/f.txt", &format!("{}/", host(e.path("a")))], "NOT_A_FOLDER");
    assert!(!e.path("out").exists());
    fs::create_dir(e.path("out")).unwrap();
    e.ok(&["cp", "-r", "/F", &format!("host:{out}")]);
    assert_eq!(fs::read(e.path("out/F/g.txt")).unwrap(), b"a");
}
