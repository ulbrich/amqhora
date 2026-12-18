//! Locations other than the container: `ssh:` paths, and `mv` between
//! locations. The tests point `AMQHORA_SSH` at a script that stands in for
//! ssh: it notes the host and runs the remote command with `sh` here.

#![cfg(unix)]

mod common;

use std::os::unix::fs::PermissionsExt;
use std::process::Output;

use common::*;

/// An environment with a fake ssh next to the container, and a directory
/// `remote` that the "other machine" writes to.
fn with_ssh() -> Env {
    let e = Env::init();
    let script = e.path("fake-ssh");
    std::fs::write(
        &script,
        "#!/bin/sh\n# stands in for ssh: notes the host, runs the command here\n\
         echo \"$1\" >> \"$(dirname \"$0\")/ssh-hosts\"\nshift\nexec sh -c \"$*\"\n",
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::create_dir(e.path("remote")).unwrap();
    e
}

fn run(e: &Env, args: &[&str]) -> Output {
    e.cmd(args).env("AMQHORA_SSH", e.path("fake-ssh")).output().unwrap()
}

fn ok(e: &Env, args: &[&str]) -> String {
    let out = run(e, args);
    assert_ok(&out, args);
    String::from_utf8(out.stdout).unwrap()
}

fn fails(e: &Env, args: &[&str], code: &str) -> String {
    assert_fails(&run(e, args), code, args)
}

/// `ssh:HOST:` and the path of `name` in the remote directory.
fn remote(e: &Env, host: &str, name: &str) -> String {
    format!("ssh:{host}:{}", e.path("remote").join(name).display())
}

#[test]
fn cp_from_and_to_ssh() {
    let e = with_ssh();
    std::fs::write(e.path("remote/in.txt"), "from afar").unwrap();
    let out = ok(&e, &["--json", "cp", &remote(&e, "server", "in.txt"), "/"]);
    let report: serde_json::Value = serde_json::from_str(&out).unwrap();
    assert_eq!(report["files"][0]["local"], remote(&e, "server", "in.txt"), "the ssh: path, not the staged copy");
    assert_eq!(e.ok(&["cat", "/in.txt"]), "from afar");
    assert_eq!(std::fs::read_to_string(e.path("ssh-hosts")).unwrap(), "server\n");

    // a name with a space and a quote survives the remote shell
    let odd = remote(&e, "jane@server", "it's here.txt");
    ok(&e, &["cp", "/in.txt", &odd]);
    assert_eq!(std::fs::read_to_string(e.path("remote/it's here.txt")).unwrap(), "from afar");
    // never over a file there, unless -f
    fails(&e, &["cp", "/in.txt", &odd], "EXISTS");
    e.ok(&["cp", &host(e.local("new", b"newer")), "/in.txt"]);
    ok(&e, &["cp", "-f", "/in.txt", &odd]);
    assert_eq!(std::fs::read_to_string(e.path("remote/it's here.txt")).unwrap(), "newer");

    // several files into a remote directory, named by a trailing /
    e.ok(&["cp", &host(e.local("two", b"2")), "/two.txt"]);
    std::fs::create_dir(e.path("remote/sub")).unwrap();
    ok(&e, &["cp", "/in.txt", "/two.txt", &format!("{}/", remote(&e, "server", "sub"))]);
    assert_eq!(std::fs::read_to_string(e.path("remote/sub/in.txt")).unwrap(), "newer");
    assert_eq!(std::fs::read_to_string(e.path("remote/sub/two.txt")).unwrap(), "2");
    // a trailing / names a directory that must exist, also for a folder
    fails(&e, &["cp", "/in.txt", &format!("{}/", remote(&e, "server", "nowhere"))], "NOT_FOUND");
    e.ok(&["mkdir", "/F"]);
    fails(&e, &["cp", "-r", "/F", &format!("{}/", remote(&e, "server", "nowhere"))], "NOT_FOUND");
    assert!(!e.path("remote/nowhere").exists());
    fails(&e, &["cp", "/in.txt", &format!("{}/", remote(&e, "server", "sub/in.txt"))], "NOT_A_FOLDER");
}

#[test]
fn what_ssh_refuses() {
    let e = with_ssh();
    e.ok(&["mkdir", "/Docs"]);
    std::fs::create_dir(e.path("remote/dir")).unwrap();
    // a folder needs -r, as on the host
    let err = fails(&e, &["cp", &remote(&e, "server", "dir"), "/"], "IS_A_FOLDER");
    assert!(err.contains("use -r"), "{err}");
    e.fails(&["cp", &host(e.path("remote/dir")), "/"], "IS_A_FOLDER");
    fails(&e, &["cp", &remote(&e, "server", "missing.txt"), "/"], "IO");
    // a host that would be an ssh option, no host, no path
    for bad in ["ssh:-oProxyCommand=x:/etc/passwd", "ssh::/x", "ssh:server", "ssh:server:"] {
        assert_eq!(run(&e, &["cp", bad, "/"]).status.code(), Some(2), "{bad}");
    }
    // between two places outside the container
    assert_eq!(run(&e, &["cp", &remote(&e, "a", "x"), &host(e.path("y"))]).status.code(), Some(2));
    // other commands stay in the container
    assert_eq!(run(&e, &["ls", &remote(&e, "server", "")]).status.code(), Some(2));
    // other prefixes are still unknown
    assert_eq!(run(&e, &["cp", "server:x", "/"]).status.code(), Some(2));
}

#[test]
fn mv_between_host_and_container() {
    let e = with_ssh();
    let local = e.local("note.txt", b"note");
    let r = e.json(&["mv", &host(&local), "/note.txt"]);
    assert!(!local.exists(), "the host file is gone");
    assert_eq!(e.ok(&["cat", "/note.txt"]), "note");
    assert_eq!(r["removed"], host(&local));

    let back = e.path("back.txt");
    e.ok(&["mv", "/note.txt", &host(&back)]);
    assert_eq!(std::fs::read_to_string(&back).unwrap(), "note");
    // the container's file went to the trash, as rm does
    let trash = e.json(&["trash"]);
    assert_eq!(trash["nodes"][0]["path"], "/note.txt");

    // a failed copy removes nothing
    let again = e.local("again.txt", b"y");
    e.fails(&["mv", &host(&again), "/Nowhere/again.txt"], "NOT_FOUND");
    assert!(again.exists());
    e.local("there.txt", b"x");
    e.ok(&["cp", &host(e.local("t", b"t")), "/t.txt"]);
    e.fails(&["mv", "/t.txt", &host(e.path("there.txt"))], "EXISTS");
    assert_eq!(e.ok(&["cat", "/t.txt"]), "t");
}

#[test]
fn mv_a_folder_from_and_to_host() {
    let e = Env::init();
    e.local("tree/a/one.txt", b"1");
    e.local("tree/two.txt", b"2");
    e.ok(&["mv", &host(e.path("tree")), "/Tree"]);
    assert!(!e.path("tree").exists());
    assert_eq!(e.ok(&["cat", "/Tree/a/one.txt"]), "1");
    e.ok(&["mv", "/Tree", &host(e.path("out"))]);
    assert_eq!(std::fs::read_to_string(e.path("out/a/one.txt")).unwrap(), "1");
    e.fails(&["stat", "/Tree"], "NOT_FOUND");
}

#[test]
fn mv_from_and_to_ssh() {
    let e = with_ssh();
    std::fs::write(e.path("remote/far.txt"), "far").unwrap();
    ok(&e, &["mv", &remote(&e, "server", "far.txt"), "/far.txt"]);
    assert!(!e.path("remote/far.txt").exists());
    ok(&e, &["mv", "/far.txt", &remote(&e, "server", "again.txt")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/again.txt")).unwrap(), "far");
    e.fails(&["stat", "/far.txt"], "NOT_FOUND");
}

#[test]
fn folders_over_ssh() {
    let e = with_ssh();
    std::fs::create_dir_all(e.path("remote/photos/2026")).unwrap();
    std::fs::write(e.path("remote/photos/2026/a.jpg"), "jpeg").unwrap();
    std::fs::write(e.path("remote/photos/b.txt"), "b").unwrap();
    ok(&e, &["cp", "-r", &remote(&e, "server", "photos"), "/"]);
    assert_eq!(e.ok(&["cat", "/photos/2026/a.jpg"]), "jpeg");
    assert_eq!(e.ok(&["cat", "/photos/b.txt"]), "b");

    ok(&e, &["cp", "-r", "/photos", &remote(&e, "server", "back")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/back/2026/a.jpg")).unwrap(), "jpeg");
    // a directory there takes the folder, as on the host
    ok(&e, &["cp", "-r", "/photos", &remote(&e, "server", "back")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/back/photos/b.txt")).unwrap(), "b");
    // and again: the files are there now, which only -f replaces
    fails(&e, &["cp", "-r", "/photos", &remote(&e, "server", "back")], "EXISTS");
    e.ok(&["cp", &host(e.local("new", b"new b")), "/photos/b.txt"]);
    ok(&e, &["cp", "-r", "-f", "/photos", &remote(&e, "server", "back")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/back/photos/b.txt")).unwrap(), "new b");
    assert_eq!(std::fs::read_to_string(e.path("remote/back/b.txt")).unwrap(), "b");
    assert_eq!(hidden(&e.path("remote/back")), Vec::<String>::new());

    // mv of a folder: copied whole, then removed there
    ok(&e, &["mv", &remote(&e, "server", "photos"), "/moved"]);
    assert!(!e.path("remote/photos").exists());
    assert_eq!(e.ok(&["cat", "/moved/2026/a.jpg"]), "jpeg");
    ok(&e, &["mv", "/moved", &remote(&e, "server", "out")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/out/b.txt")).unwrap(), "b");
    e.fails(&["stat", "/moved"], "NOT_FOUND");
}

/// The hidden names in `dir` and below: what a copy left behind.
fn hidden(dir: &std::path::Path) -> Vec<String> {
    let mut found = Vec::new();
    for entry in std::fs::read_dir(dir).unwrap() {
        let entry = entry.unwrap();
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            found.push(name);
        } else if entry.file_type().unwrap().is_dir() {
            found.extend(hidden(&entry.path()));
        }
    }
    found
}

#[test]
fn ipv6_hosts_go_to_ssh_without_brackets() {
    let e = with_ssh();
    e.ok(&["cp", &host(e.local("in", b"six")), "/in.txt"]);
    ok(&e, &["cp", "/in.txt", &remote(&e, "[::1]", "a.txt")]);
    ok(&e, &["cp", "/in.txt", &remote(&e, "jane@[fe80::1]", "b.txt")]);
    // a listing, then the copy
    assert_eq!(std::fs::read_to_string(e.path("ssh-hosts")).unwrap(), "::1\n::1\njane@fe80::1\njane@fe80::1\n");
    assert_eq!(std::fs::read_to_string(e.path("remote/b.txt")).unwrap(), "six");
}

// -f replaces the file there by a rename, as on the host: what was there
// stays whole until the new content is complete, and a link there is
// replaced itself rather than written through.
#[test]
fn cp_force_to_ssh_replaces_by_rename() {
    let e = with_ssh();
    e.ok(&["cp", &host(e.local("in", b"new")), "/in.txt"]);
    std::fs::write(e.path("remote/target.txt"), "old").unwrap();
    std::os::unix::fs::symlink(e.path("remote/target.txt"), e.path("remote/link.txt")).unwrap();
    ok(&e, &["cp", "-f", "/in.txt", &remote(&e, "server", "link.txt")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/target.txt")).unwrap(), "old");
    assert!(std::fs::symlink_metadata(e.path("remote/link.txt")).unwrap().is_file());
    assert_eq!(std::fs::read_to_string(e.path("remote/link.txt")).unwrap(), "new");
    let left: Vec<_> = std::fs::read_dir(e.path("remote")).unwrap().map(|e| e.unwrap().file_name()).collect();
    assert_eq!(left.len(), 2, "no temporary file left: {left:?}");
}

#[test]
fn remote_paths_may_start_with_a_dash() {
    let e = with_ssh();
    e.ok(&["mkdir", "/Docs"]);
    e.ok(&["cp", &host(e.local("in", b"x")), "/Docs/in.txt"]);
    // relative remote paths start in the current directory of the fake ssh
    let run_in_remote = |args: &[&str]| {
        let out = e.cmd(args).env("AMQHORA_SSH", e.path("fake-ssh")).current_dir(e.path("remote")).output().unwrap();
        assert_ok(&out, args);
    };
    run_in_remote(&["cp", "-r", "/Docs", "ssh:server:-new"]);
    run_in_remote(&["cp", "-r", "-f", "/Docs", "ssh:server:-new"]);
    assert_eq!(std::fs::read_to_string(e.path("remote/-new/in.txt")).unwrap(), "x");
}

// Remote stderr is read while the transfer runs: a chatty other side does
// not block it.
#[test]
fn much_remote_stderr_does_not_block_a_folder_copy() {
    let e = with_ssh();
    let script = e.path("noisy-ssh");
    std::fs::write(
        &script,
        "#!/bin/sh\n# ssh that says much on stderr first\nshift\n\
         i=0; while [ $i -lt 20000 ]; do echo 'warning: a long line of noise from the other side' >&2; \
         i=$((i+1)); done\nexec sh -c \"$*\"\n",
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::create_dir_all(e.path("remote/d")).unwrap();
    std::fs::write(e.path("remote/d/a.txt"), "a").unwrap();
    let from = remote(&e, "server", "d");
    let mut child = e
        .cmd(&["cp", "-r", &from, "/"])
        .env("AMQHORA_SSH", &script)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .unwrap();
    let start = std::time::Instant::now();
    let status = loop {
        if let Some(s) = child.try_wait().unwrap() {
            break s;
        }
        if start.elapsed() > std::time::Duration::from_secs(20) {
            child.kill().unwrap();
            panic!("cp -r from ssh: blocked");
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    };
    assert!(status.success());
    assert_eq!(e.ok(&["cat", "/d/a.txt"]), "a");
}

// mv of a folder removes only what it copied: a link stays, and so does
// the folder that holds it.
#[test]
fn mv_of_a_folder_keeps_what_it_did_not_copy() {
    let e = with_ssh();
    e.local("tree/a/one.txt", b"1");
    e.local("tree/b/two.txt", b"2");
    std::os::unix::fs::symlink("/etc/hostname", e.path("tree/a/link")).unwrap();
    let r = e.json(&["mv", &host(e.path("tree")), "/Tree"]);
    assert_eq!(r["kept"], true, "{r}");
    assert!(std::fs::symlink_metadata(e.path("tree/a/link")).is_ok());
    assert!(!e.path("tree/a/one.txt").exists() && !e.path("tree/b").exists());
    assert_eq!(e.ok(&["cat", "/Tree/a/one.txt"]), "1");
    let out = e.run(&["mv", &host(e.path("tree")), "/Again"]);
    assert_ok(&out, &["mv"]);
    // over ssh
    std::fs::create_dir_all(e.path("remote/far/sub")).unwrap();
    std::fs::write(e.path("remote/far/sub/x.txt"), "x").unwrap();
    std::fs::write(e.path("remote/far/y.txt"), "y").unwrap();
    std::os::unix::fs::symlink("y.txt", e.path("remote/far/link")).unwrap();
    let out = ok(&e, &["--json", "mv", &remote(&e, "server", "far"), "/Far"]);
    let r: serde_json::Value = serde_json::from_str(&out).unwrap();
    assert_eq!(r["kept"], true, "{r}");
    assert!(std::fs::symlink_metadata(e.path("remote/far/link")).is_ok());
    assert!(!e.path("remote/far/y.txt").exists() && !e.path("remote/far/sub").exists());
    assert_eq!(e.ok(&["cat", "/Far/sub/x.txt"]), "x");
    // a folder that held only what was copied goes whole
    std::fs::create_dir_all(e.path("remote/plain/empty")).unwrap();
    std::fs::write(e.path("remote/plain/z.txt"), "z").unwrap();
    let out = ok(&e, &["--json", "mv", &remote(&e, "server", "plain"), "/Plain"]);
    let r: serde_json::Value = serde_json::from_str(&out).unwrap();
    assert_eq!(r["kept"], false, "{r}");
    assert!(!e.path("remote/plain").exists());
}

/// What is in `dir`, sorted: each path below it with its content, `/` for a
/// directory, `-> target` for a link.
fn snapshot(dir: &std::path::Path) -> Vec<(String, String)> {
    let mut found = Vec::new();
    let mut walk = vec![dir.to_path_buf()];
    while let Some(d) = walk.pop() {
        for entry in std::fs::read_dir(&d).unwrap() {
            let p = entry.unwrap().path();
            let rel = p.strip_prefix(dir).unwrap().display().to_string();
            let meta = std::fs::symlink_metadata(&p).unwrap();
            let what = if meta.file_type().is_symlink() {
                format!("-> {}", std::fs::read_link(&p).unwrap().display())
            } else if meta.is_dir() {
                walk.push(p.clone());
                "/".to_string()
            } else {
                std::fs::read_to_string(&p).unwrap()
            };
            found.push((rel, what));
        }
    }
    found.sort();
    found
}

/// The code of a failed run, `OK` for a successful one.
fn outcome(out: &Output) -> String {
    if out.status.success() {
        return "OK".into();
    }
    let err = String::from_utf8_lossy(&out.stderr);
    err.strip_prefix("amqhora: ").and_then(|e| e.split(':').next()).unwrap_or(&err).to_string()
}

// cp to ssh: decides and checks as cp to host: does: into a directory there
// (also without a trailing /, also with -f), a folder merging into one of
// the same name, everything checked before the first write, so a refused
// copy leaves the other side as it was.
#[test]
fn ssh_and_host_destinations_agree() {
    let e = with_ssh();
    e.ok(&["cp", &host(e.local("in", b"one")), "/in.txt"]);
    e.ok(&["cp", &host(e.local("two", b"2")), "/two.txt"]);
    e.ok(&["mkdir", "-p", "/photos/2026"]);
    e.ok(&["cp", &host(e.local("b", b"b")), "/photos/b.txt"]);
    e.ok(&["cp", &host(e.local("a", b"jpeg")), "/photos/2026/a.jpg"]);
    type Setup = fn(&std::path::Path);
    let none: Setup = |_| {};
    let dir: Setup = |d| std::fs::create_dir(d.join("dir")).unwrap();
    let file: Setup = |d| std::fs::write(d.join("in.txt"), "old").unwrap();
    let in_dir: Setup = |d| {
        std::fs::create_dir(d.join("dir")).unwrap();
        std::fs::write(d.join("dir/two.txt"), "old").unwrap();
    };
    let photos: Setup = |d| {
        std::fs::create_dir_all(d.join("dir/photos")).unwrap();
        std::fs::write(d.join("dir/photos/extra.txt"), "extra").unwrap();
    };
    let clash: Setup = |d| {
        std::fs::create_dir_all(d.join("dir/photos")).unwrap();
        std::fs::write(d.join("dir/photos/b.txt"), "old").unwrap();
    };
    let link: Setup = |d| {
        std::fs::create_dir(d.join("dir")).unwrap();
        std::os::unix::fs::symlink("dir", d.join("link")).unwrap();
    };
    let cases: &[(Setup, &[&str], &str)] = &[
        (none, &["cp", "/in.txt"], "new.txt"),
        (file, &["cp", "/in.txt"], "in.txt"),
        (file, &["cp", "-f", "/in.txt"], "in.txt"),
        (dir, &["cp", "/in.txt"], "dir"),
        (dir, &["cp", "-f", "/in.txt"], "dir"),
        (dir, &["cp", "/in.txt"], "dir/"),
        (dir, &["cp", "-r", "/photos"], "dir"),
        (photos, &["cp", "-r", "/photos"], "dir"),
        (clash, &["cp", "-r", "/photos"], "dir"),
        (clash, &["cp", "-r", "-f", "/photos"], "dir"),
        (none, &["cp", "-r", "/photos"], "copy"),
        (file, &["cp", "-r", "/photos"], "in.txt"),
        (file, &["cp", "-r", "-f", "/photos"], "in.txt"),
        (in_dir, &["cp", "/in.txt", "/two.txt"], "dir"),
        (in_dir, &["cp", "-f", "/in.txt", "/two.txt"], "dir"),
        (file, &["cp", "/in.txt", "/two.txt"], "in.txt"),
        (dir, &["cp", "-r", "/"], "dir"),
        (none, &["cp", "-r", "/"], "all"),
        (link, &["cp", "-f", "/in.txt"], "link"),
        (in_dir, &["cp", "/in.txt", "/photos/b.txt"], "dir/two.txt"),
    ];
    for (i, (setup, args, dest)) in cases.iter().enumerate() {
        let here = e.path(&format!("here{i}"));
        let there = e.path(&format!("remote/there{i}"));
        for d in [&here, &there] {
            std::fs::create_dir(d).unwrap();
            setup(d);
        }
        let run_to = |to: String| {
            let mut a: Vec<&str> = args.to_vec();
            a.push(&to);
            run(&e, &a)
        };
        let local = run_to(host(here.join(dest)));
        let far = run_to(format!("ssh:server:{}", there.join(dest).display()));
        let case = format!("case {i}: {args:?} to {dest}: {}", String::from_utf8_lossy(&far.stderr));
        assert_eq!(outcome(&far), outcome(&local), "{case}");
        assert_eq!(snapshot(&there), snapshot(&here), "{case}");
    }
}

// cp -r -f over ssh puts files in place by a rename: tar fills a hidden
// directory there first, so a transfer that fails leaves every file as it
// was, and nothing hidden behind.
#[test]
fn a_failed_folder_copy_over_ssh_changes_nothing_there() {
    let e = with_ssh();
    e.ok(&["mkdir", "/photos"]);
    e.ok(&["cp", &host(e.local("b", b"new b")), "/photos/b.txt"]);
    std::fs::create_dir_all(e.path("remote/photos")).unwrap();
    std::fs::write(e.path("remote/photos/b.txt"), "old b").unwrap();
    // a tar there that extracts everything, then fails
    let real =
        std::env::split_paths(&std::env::var_os("PATH").unwrap()).map(|d| d.join("tar")).find(|p| p.is_file()).unwrap();
    std::fs::create_dir(e.path("badbin")).unwrap();
    std::fs::write(
        e.path("badbin/tar"),
        format!("#!/bin/sh\n'{}' \"$@\"\necho 'tar: unexpected end of archive' >&2\nexit 2\n", real.display()),
    )
    .unwrap();
    std::fs::set_permissions(e.path("badbin/tar"), std::fs::Permissions::from_mode(0o755)).unwrap();
    let script = e.path("bad-ssh");
    std::fs::write(
        &script,
        format!("#!/bin/sh\nshift\nPATH='{}':\"$PATH\" exec sh -c \"$*\"\n", e.path("badbin").display()),
    )
    .unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    let out =
        e.cmd(&["cp", "-r", "-f", "/photos", &remote(&e, "server", "")]).env("AMQHORA_SSH", &script).output().unwrap();
    assert_fails(&out, "IO", &["cp", "-r", "-f"]);
    assert_eq!(std::fs::read_to_string(e.path("remote/photos/b.txt")).unwrap(), "old b");
    assert_eq!(hidden(&e.path("remote")), Vec::<String>::new());
    // with a tar that works, the same copy replaces the file
    ok(&e, &["cp", "-r", "-f", "/photos", &remote(&e, "server", "")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/photos/b.txt")).unwrap(), "new b");
    assert_eq!(hidden(&e.path("remote")), Vec::<String>::new());
}
