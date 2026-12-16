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
    // a remote directory that is not there
    fails(&e, &["cp", "/in.txt", &format!("{}/", remote(&e, "server", "nowhere"))], "IO");
}

#[test]
fn what_ssh_refuses() {
    let e = with_ssh();
    e.ok(&["mkdir", "/Docs"]);
    std::fs::create_dir(e.path("remote/dir")).unwrap();
    // a folder needs -r, as on the host
    fails(&e, &["cp", &remote(&e, "server", "dir"), "/"], "IO");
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
    // never into a folder there, unless -f
    fails(&e, &["cp", "-r", "/photos", &remote(&e, "server", "back")], "EXISTS");
    e.ok(&["cp", &host(e.local("new", b"new b")), "/photos/b.txt"]);
    ok(&e, &["cp", "-r", "-f", "/photos", &remote(&e, "server", "back")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/back/b.txt")).unwrap(), "new b");

    // mv of a folder: copied whole, then removed there
    ok(&e, &["mv", &remote(&e, "server", "photos"), "/moved"]);
    assert!(!e.path("remote/photos").exists());
    assert_eq!(e.ok(&["cat", "/moved/2026/a.jpg"]), "jpeg");
    ok(&e, &["mv", "/moved", &remote(&e, "server", "out")]);
    assert_eq!(std::fs::read_to_string(e.path("remote/out/b.txt")).unwrap(), "b");
    e.fails(&["stat", "/moved"], "NOT_FOUND");
}
