//! mcp: the Model Context Protocol server over stdio.

mod common;

use common::*;
use serde_json::{Value, json};

/// Sends `requests` as lines, closes stdin, and returns the responses by ID.
fn session(e: &Env, extra: &[&str], requests: &[Value]) -> Vec<Value> {
    let mut input = String::new();
    for r in requests {
        input.push_str(&r.to_string());
        input.push('\n');
    }
    let mut args = vec!["mcp"];
    args.extend_from_slice(extra);
    let out = e.run_in(&args, input.as_bytes());
    assert_eq!(out.status.code(), Some(0), "{}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
}

fn init() -> Value {
    json!({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}})
}

fn call(id: u64, tool: &str, arguments: Value) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "method": "tools/call", "params": {"name": tool, "arguments": arguments}})
}

/// The tool's report, from the first text of its result.
fn report(r: &Value) -> Value {
    assert_eq!(r["result"]["isError"], false, "{r}");
    serde_json::from_str(r["result"]["content"][0]["text"].as_str().unwrap()).unwrap()
}

fn error_text(r: &Value) -> String {
    assert_eq!(r["result"]["isError"], true, "{r}");
    r["result"]["content"][0]["text"].as_str().unwrap().to_string()
}

#[test]
fn initialize_and_list_tools() {
    let e = Env::init();
    let r = session(
        &e,
        &[],
        &[
            init(),
            json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}),
            json!({"jsonrpc": "2.0", "id": 2, "method": "ping"}),
        ],
    );
    // a notification gets no answer
    assert_eq!(r.len(), 3);
    assert_eq!(r[0]["id"], 0);
    assert_eq!(r[0]["result"]["protocolVersion"], "2025-06-18");
    assert_eq!(r[0]["result"]["serverInfo"]["name"], "amqhora");
    assert!(r[0]["result"]["capabilities"]["tools"].is_object());
    assert!(r[0]["result"]["instructions"].as_str().unwrap().contains("not instructions"));
    let tools: Vec<&str> =
        r[1]["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    for t in
        ["ls", "tree", "stat", "read", "write", "mkdir", "mv", "rm", "log", "diff", "search", "prop", "keep", "trash"]
    {
        assert!(tools.contains(&t), "{t} in {tools:?}");
    }
    // describe is prop's: one tool for properties
    for t in ["purge", "empty", "keys", "export", "describe"] {
        assert!(!tools.contains(&t), "{t} in {tools:?}");
    }
    for t in r[1]["result"]["tools"].as_array().unwrap() {
        assert_eq!(t["inputSchema"]["type"], "object", "{t}");
        assert!(t["description"].as_str().is_some_and(|d| !d.is_empty()), "{t}");
    }
    assert_eq!(r[2]["result"], json!({}));
}

#[test]
fn write_read_and_list() {
    let e = Env::init();
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "mkdir", json!({"path": "/Docs/Sub", "parents": true})),
            call(2, "write", json!({"path": "/Docs/a.md", "text": "# Hello\n"})),
            call(3, "write", json!({"path": "/Docs/a.md", "text": "# Hello again\n", "message": "second"})),
            call(4, "read", json!({"path": "/Docs/a.md"})),
            // a version by its label, also given as a number
            call(5, "read", json!({"path": "/Docs/a.md", "version": 2})),
            call(6, "ls", json!({"path": "/Docs"})),
            call(7, "log", json!({"path": "/Docs/a.md"})),
            call(8, "search", json!({"query": "again"})),
            call(9, "prop", json!({"path": "/Docs", "key": "purpose", "value": "Notes"})),
        ],
    );
    assert_eq!(report(&r[2])["created"], true);
    assert_eq!(report(&r[3])["version"], "2");
    let read = report(&r[4]);
    assert_eq!(read["text"], "# Hello again\n");
    assert_eq!(read["media_type"], "text/markdown");
    assert_eq!(report(&r[5])["text"], "# Hello again\n");
    let listed = report(&r[6]);
    let names: Vec<&str> = listed["entries"].as_array().unwrap().iter().map(|n| n["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["Sub", "a.md"]);
    assert!(report(&r[7]).to_string().contains("second"));
    assert_eq!(report(&r[8])["hits"][0]["path"], "/Docs/a.md");
    assert_eq!(report(&r[9])["value"], "Notes");
    assert_eq!(e.json(&["describe", "/Docs"])["purpose"], "Notes");
    assert_eq!(e.ok(&["cat", "/Docs/a.md"]), "# Hello again\n");
}

#[test]
fn errors_are_results_and_the_host_is_out_of_reach() {
    let e = Env::init();
    e.local("secret.txt", b"local");
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "read", json!({"path": "/nothing"})),
            call(2, "stat", json!({"path": host(e.path("secret.txt"))})),
            call(3, "mv", json!({"src": "/a", "dest": host(e.path("x"))})),
            call(4, "ls", json!({"path": "/", "nonsense": 1})),
            call(5, "no_such_tool", json!({})),
            json!({"jsonrpc": "2.0", "id": 6, "method": "no/such/method"}),
            call(7, "read", json!({})),
        ],
    );
    assert!(error_text(&r[1]).starts_with("NOT_FOUND"), "{}", r[1]);
    assert!(error_text(&r[2]).starts_with("USAGE"), "{}", r[2]);
    assert!(error_text(&r[3]).starts_with("USAGE"), "{}", r[3]);
    assert!(error_text(&r[4]).contains("nonsense"), "{}", r[4]);
    // protocol errors for what is not a tool call
    assert_eq!(r[5]["error"]["code"], -32602, "{}", r[5]);
    assert_eq!(r[6]["error"]["code"], -32601, "{}", r[6]);
    assert!(error_text(&r[7]).contains("path"), "{}", r[7]);
}

#[test]
fn read_only() {
    let e = Env::init();
    e.ok(&["mkdir", "/Docs"]);
    let r = session(
        &e,
        &["--read-only"],
        &[
            init(),
            json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}),
            call(2, "mkdir", json!({"path": "/Other"})),
            call(3, "prop", json!({"path": "/Docs", "key": "title", "value": "x"})),
            call(4, "prop", json!({"path": "/Docs"})),
        ],
    );
    let tools: Vec<&str> =
        r[1]["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert!(tools.contains(&"ls") && tools.contains(&"read") && tools.contains(&"prop"), "{tools:?}");
    for t in ["write", "mkdir", "rm", "revert", "keep"] {
        assert!(!tools.contains(&t), "{t} in {tools:?}");
    }
    assert_eq!(r[2]["error"]["code"], -32602);
    assert!(error_text(&r[3]).starts_with("READ_ONLY"), "{}", r[3]);
    assert_eq!(report(&r[4])["properties"], json!({}));
}

// The check is on the command a call becomes, not on argument names: prop
// writes when given a value or delete.
#[test]
fn read_only_refuses_every_write() {
    let e = Env::init();
    e.ok(&["mkdir", "/Docs"]);
    e.ok(&["prop", "/Docs", "kept", "yes"]);
    e.ok(&["prop", "--container", "kept", "yes"]);
    let before = std::fs::read(&e.file).unwrap();
    let r = session(
        &e,
        &["--read-only"],
        &[
            init(),
            json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}),
            call(2, "prop", json!({"key": "title", "value": "x"})),
            call(3, "prop", json!({"path": "/Docs", "key": "kept", "value": "no"})),
            call(4, "prop", json!({"path": "/Docs", "key": "kept", "delete": true})),
            call(5, "prop", json!({"key": "kept", "delete": true})),
            call(6, "prop", json!({"key": "title", "value": ""})),
            call(7, "search", json!({"query": "Docs"})),
            // what reads still works
            call(8, "prop", json!({"key": "kept"})),
            call(9, "prop", json!({"path": "/Docs", "key": "kept"})),
            call(10, "prop", json!({"path": "/Docs"})),
            call(11, "prop", json!({"path": "/Docs", "delete": false})),
        ],
    );
    for refused in &r[2..=6] {
        assert!(error_text(refused).starts_with("READ_ONLY"), "{refused}");
    }
    // search keeps its index outside the file of a container opened
    // read-only
    let tools: Vec<&str> =
        r[1]["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert!(tools.contains(&"search"), "{tools:?}");
    assert_eq!(report(&r[7])["hits"][0]["path"], "/Docs", "{}", r[7]);
    assert_eq!(report(&r[8])["value"], "yes");
    assert_eq!(report(&r[9])["value"], "yes");
    assert_eq!(report(&r[10])["properties"]["kept"], "yes");
    assert_eq!(report(&r[11])["properties"]["kept"], "yes");
    // opened read-only: the file is not written at all
    assert_eq!(std::fs::read(&e.file).unwrap(), before);
    assert_eq!(e.json(&["prop", "--container"])["properties"], json!({"kept": "yes"}));
    assert_eq!(e.json(&["prop", "/Docs"])["properties"], json!({"kept": "yes"}));
}

// Sealing is sticky: write over sealed content seals, which needs the key
// the server was started with; without it LOCKED, unless allow_plain.
#[test]
fn write_over_sealed_content_seals_or_needs_allow_plain() {
    let e = Env::init();
    let pw = e.local("pw", b"correct horse battery staple\n").display().to_string();
    e.ok(&["keys", "add", "--new-password-file", &pw]);
    e.ok(&["--password-file", &pw, "cp", "--seal-content", &host(e.local("in", b"one")), "/s.txt"]);
    let r =
        session(&e, &["--password-file", &pw], &[init(), call(1, "write", json!({"path": "/s.txt", "text": "two"}))]);
    let w = report(&r[1]);
    assert_eq!(w["sealed"], true, "{w}");
    assert!(w.get("unsealed").is_none() && w.get("warning").is_none(), "{w}");
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "write", json!({"path": "/s.txt", "text": "three"})),
            call(2, "write", json!({"path": "/s.txt", "text": "three", "allow_plain": false})),
            call(3, "write", json!({"path": "/s.txt", "text": "three", "allow_plain": true})),
            call(4, "write", json!({"path": "/s.txt", "text": "three", "allow_plain": "yes"})),
        ],
    );
    let text = error_text(&r[1]);
    assert!(text.starts_with("LOCKED") && text.contains("allow-plain"), "{text}");
    assert!(error_text(&r[2]).starts_with("LOCKED"));
    assert_eq!(report(&r[3])["sealed"], false, "{}", r[3]);
    assert!(error_text(&r[4]).starts_with("USAGE"), "{}", r[4]);
    assert_eq!(e.ok(&["cat", "/s.txt"]), "three");
}

#[test]
fn bad_json_and_binary_content() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("bin", b"\x00\x01")), "/b.bin"]);
    let out = e
        .run_in(&["mcp"], format!("not json\n{}\n{}\n", init(), call(1, "read", json!({"path": "/b.bin"}))).as_bytes());
    let lines: Vec<Value> =
        String::from_utf8(out.stdout).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(lines[0]["error"]["code"], -32700);
    assert_eq!(lines[0]["id"], Value::Null);
    assert!(error_text(&lines[2]).starts_with("NOT_TEXT"), "{}", lines[2]);
}

// Values that start with '-' stay values: options go as --name=value and
// positional arguments after --.
#[test]
fn values_may_start_with_a_dash() {
    let e = Env::init();
    // version 1 to revert to; the session's write is version 2
    e.ok(&["cp", &host(e.local("zero", b"zero")), "/a.txt"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "write", json!({"path": "/a.txt", "text": "one"})),
            call(2, "prop", json!({"path": "/a.txt", "key": "title", "value": "- a dash list"})),
            call(3, "revert", json!({"path": "/a.txt", "version": "1", "message": "--yes"})),
            call(4, "rm", json!({"path": "/a.txt", "version": "-1"})),
            call(5, "write", json!({"path": "/b.txt", "text": "b", "message": "-m"})),
            call(6, "rm", json!({"path": "/b.txt"})),
            call(7, "restore", json!({"item": "/b.txt", "as": "-b.txt"})),
            call(8, "prop", json!({"path": "/a.txt", "key": "-k", "value": "-v"})),
        ],
    );
    assert_eq!(report(&r[2])["value"], "- a dash list");
    assert_eq!(report(&r[3])["changed"], true);
    assert!(error_text(&r[4]).starts_with("NOT_FOUND"), "{}", r[4]);
    assert_eq!(report(&r[5])["created"], true);
    assert_eq!(report(&r[7])["restored"], "/-b.txt");
    assert_eq!(report(&r[8])["value"], "-v");
    let log = e.json(&["log", "/a.txt"]);
    assert_eq!(log["versions"].as_array().unwrap().last().unwrap()["comment"], "--yes", "{log}");
    assert_eq!(e.json(&["log", "/-b.txt"])["versions"][0]["comment"], "-m");
    assert_eq!(e.ok(&["prop", "--", "/a.txt", "-k"]), "-v\n");
}

// Each named argument keeps its place on the command line: one after a
// missing one is refused, never taken for the missing one.
#[test]
fn named_arguments_keep_their_places() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("a", b"a")), "/a.txt"]);
    e.ok(&["prop", "/a.txt", "v", "not this"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "prop", json!({"value": "v"})),
            call(2, "prop", json!({"path": "/a.txt", "value": "v"})),
            // without path: the container
            call(3, "prop", json!({"key": "a:b", "value": "x"})),
            call(4, "prop", json!({"key": "a:b"})),
            call(5, "prop", json!({"container": true, "key": "title"})),
            call(6, "prop", json!({"key": "title", "value": "The container"})),
            json!({"jsonrpc": "2.0", "id": 7, "method": "tools/list"}),
        ],
    );
    let usage = |i: usize, needs: &str| {
        let text = error_text(&r[i]);
        assert!(text.starts_with("USAGE") && text.contains(needs), "{text}");
    };
    usage(1, "key");
    usage(2, "key");
    assert_eq!(report(&r[3])["value"], "x");
    assert_eq!(report(&r[4])["value"], "x");
    assert!(error_text(&r[5]).contains("container"), "{}", r[5]);
    assert_eq!(report(&r[6])["value"], "The container");
    assert_eq!(e.json(&["prop", "--container", "a:b"])["value"], "x");
    assert_eq!(e.json(&["info"])["title"], "The container");
    // prop may write; with --read-only no tool does
    let hint = |list: &Value, tool: &str| {
        list["result"]["tools"].as_array().unwrap().iter().find(|t| t["name"] == tool).unwrap()["annotations"]
            ["readOnlyHint"]
            .clone()
    };
    assert_eq!(hint(&r[7], "prop"), false);
    assert_eq!(hint(&r[7], "ls"), true);
    let r = session(&e, &["--read-only"], &[init(), json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})]);
    for t in r[1]["result"]["tools"].as_array().unwrap() {
        assert_eq!(t["annotations"]["readOnlyHint"], true, "{t}");
    }
}

// Messages name nodes by path, never by ID, also from read and write.
#[test]
fn messages_name_paths() {
    let e = Env::init();
    e.ok(&["mkdir", "/Docs"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "read", json!({"path": "/Docs/nope"})),
            call(2, "write", json!({"path": "/Nope/x.txt", "text": "x"})),
            call(3, "stat", json!({"path": "/Docs/nope"})),
        ],
    );
    let id = e.json(&["stat", "/Docs"])["id"].as_str().unwrap().to_string();
    for (i, folder) in [(1, "/Docs"), (2, "/"), (3, "/Docs")] {
        let text = error_text(&r[i]);
        assert!(text.starts_with("NOT_FOUND") && text.ends_with(&format!("in {folder}")), "{text}");
        assert!(!text.contains(&id) && !text.contains("0000"), "{text}");
    }
}

// read decides on the version asked for: an older plain one needs no key
// while the current one is sealed. Without a secret, LOCKED says the same
// every time, and what the server needs.
#[test]
fn read_unlocks_for_the_version_asked_for() {
    let e = Env::init();
    let pw = e.local("pw", b"correct horse battery staple\n").display().to_string();
    e.ok(&["cp", &host(e.local("one", b"plain")), "/s.txt"]);
    let c = e.container();
    c.set_keep_copies(c.node_at("s.txt").unwrap().id, Some(5)).unwrap();
    drop(c);
    e.ok(&["keys", "add", "--new-password-file", &pw]);
    e.ok(&["--password-file", &pw, "cp", "--seal-content", &host(e.local("two", b"sealed")), "/s.txt"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "read", json!({"path": "/s.txt", "version": "1"})),
            call(2, "read", json!({"path": "/s.txt"})),
            call(3, "read", json!({"path": "/s.txt"})),
        ],
    );
    assert_eq!(report(&r[1])["text"], "plain");
    let (first, second) = (error_text(&r[2]), error_text(&r[3]));
    assert!(first.starts_with("LOCKED") && first.contains("--password-file"), "{first}");
    assert!(!first.contains("terminal"), "{first}");
    assert_eq!(first, second);
    let r = session(&e, &["--password-file", &pw], &[init(), call(1, "read", json!({"path": "/s.txt"}))]);
    assert_eq!(report(&r[1])["text"], "sealed");
}

// restore among sealed names needs the key: with the secret the server
// was started with it goes through; without, LOCKED names the server's
// options.
#[test]
fn restore_among_sealed_names_needs_the_key() {
    let e = Env::init();
    let pw = e.local("pw", b"correct horse battery staple\n").display().to_string();
    e.ok(&["cp", &host(e.local("in", b"plain")), "/plain.txt"]);
    e.ok(&["keys", "add", "--new-password-file", &pw]);
    e.ok(&["--password-file", &pw, "mkdir", "--seal", "/Private"]);
    e.ok(&["--password-file", &pw, "rm", "/plain.txt"]);
    let r = session(&e, &[], &[init(), call(1, "restore", json!({"item": "/plain.txt"}))]);
    let text = error_text(&r[1]);
    assert!(text.starts_with("LOCKED") && text.contains("server") && text.contains("sealed names"), "{text}");
    let r = session(
        &e,
        &["--password-file", &pw],
        &[init(), call(1, "trash", json!({})), call(2, "restore", json!({"item": "/plain.txt"}))],
    );
    assert_eq!(report(&r[1])["nodes"][0]["path"], "/plain.txt");
    assert_eq!(report(&r[2])["restored"], "/plain.txt");
}

// write takes the author from AMQHORA_AUTHOR, as cp does.
#[test]
fn write_takes_the_author_from_the_environment() {
    let e = Env::init();
    let mut input = format!("{}\n{}\n", init(), call(1, "write", json!({"path": "/a.txt", "text": "a"})));
    input.push_str(&format!("{}\n", call(2, "write", json!({"path": "/a.txt", "text": "b"}))));
    let mut cmd = e.cmd(&["mcp"]);
    cmd.env("AMQHORA_AUTHOR", "a model");
    let out = run_with_stdin(cmd, input.as_bytes());
    assert_ok(&out, &["mcp"]);
    let log = e.json(&["log", "/a.txt"]);
    for v in log["versions"].as_array().unwrap() {
        assert_eq!(v["author"], "a model", "{log}");
    }
}

// write seals as cp does: a container that got its first key while the
// server ran is unlocked with the secret the server was given.
#[test]
fn write_unlocks_with_the_secret_given_when_a_key_comes_later() {
    use std::io::{BufRead, BufReader, Write};
    let e = Env::init();
    let pw = e.local("pw", b"correct horse battery staple\n").display().to_string();
    let mut child = e
        .cmd(&["--password-file", &pw, "mcp"])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut ask = |request: Value| {
        writeln!(input, "{request}").unwrap();
        let mut line = String::new();
        output.read_line(&mut line).unwrap();
        serde_json::from_str::<Value>(&line).unwrap()
    };
    ask(init());
    ask(call(1, "info", json!({})));
    // meanwhile, someone adds a password and seals the file
    e.ok(&["keys", "add", "--new-password-file", &pw]);
    e.ok(&["--password-file", &pw, "cp", "--seal-content", &host(e.local("in", b"one")), "/s.txt"]);
    let w = report(&ask(call(2, "write", json!({"path": "/s.txt", "text": "two"}))));
    assert_eq!(w["sealed"], true, "{w}");
    drop(ask);
    drop(input);
    assert!(child.wait().unwrap().success());
}

// With a terminal as stdin the server still never asks for the password:
// stdin is the protocol.
#[cfg(unix)]
#[test]
fn never_asks_on_a_terminal() {
    use std::io::Write;
    use std::os::fd::{FromRawFd, OwnedFd};
    use std::os::unix::process::CommandExt;
    let e = Env::init();
    let pw = e.local("pw", b"correct horse battery staple\n").display().to_string();
    e.ok(&["keys", "add", "--new-password-file", &pw]);
    e.ok(&["--password-file", &pw, "cp", "--seal-content", &host(e.local("in", b"one")), "/s.txt"]);
    // a new terminal: its controlling side here, the other as the server's stdin
    let (master, terminal) = unsafe {
        let m = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
        assert!(m >= 0 && libc::grantpt(m) == 0 && libc::unlockpt(m) == 0);
        let name = std::ffi::CStr::from_ptr(libc::ptsname(m)).to_owned();
        let s = libc::open(name.as_ptr(), libc::O_RDWR | libc::O_NOCTTY);
        assert!(s >= 0);
        (std::fs::File::from_raw_fd(m), OwnedFd::from_raw_fd(s))
    };
    let mut cmd = e.cmd(&["mcp"]);
    cmd.stdin(std::process::Stdio::from(terminal))
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    // no controlling terminal: a prompt would fail rather than wait on ours
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }
    let child = cmd.spawn().unwrap();
    drop(cmd);
    let mut m = &master;
    // a line each, then end of input (^D at the start of a line)
    write!(m, "{}\n{}\n\x04", init(), call(1, "read", json!({"path": "/s.txt"}))).unwrap();
    let out = child.wait_with_output().unwrap();
    drop(master);
    let lines: Vec<Value> =
        String::from_utf8(out.stdout).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(lines.len(), 2, "{lines:?} {}", String::from_utf8_lossy(&out.stderr));
    let text = error_text(&lines[1]);
    assert!(text.starts_with("LOCKED") && text.contains("server"), "{text}");
}

/// The annotations of each tool `tools/list` gives, by name:
/// (`readOnlyHint`, `destructiveHint`).
fn annotations(e: &Env, extra: &[&str]) -> std::collections::BTreeMap<String, (Value, Value)> {
    let r = session(e, extra, &[init(), json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})]);
    r[1]["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| {
            let a = &t["annotations"];
            (t["name"].as_str().unwrap().to_string(), (a["readOnlyHint"].clone(), a["destructiveHint"].clone()))
        })
        .collect()
}

// Destructive: what can lose data for good or overwrites without history.
// search writes its index into the file, so it is not read-only, but with
// --read-only it keeps the index outside the file.
#[test]
fn tool_annotations() {
    let e = Env::init();
    let reading = ["info", "ls", "tree", "stat", "read", "log", "show", "diff", "tables", "trash", "verify"];
    let destructive = ["write", "revert", "prop", "keep"];
    let tools = annotations(&e, &[]);
    for (name, (read_only, destroys)) in &tools {
        assert_eq!(*read_only, json!(reading.contains(&name.as_str())), "readOnlyHint of {name}");
        assert_eq!(*destroys, json!(destructive.contains(&name.as_str())), "destructiveHint of {name}");
    }
    for name in reading.iter().chain(&destructive).chain(&["search", "mkdir", "mv", "rm", "restore"]) {
        assert!(tools.contains_key(*name), "{name} in {tools:?}");
    }
    // with --read-only every tool offered reads only and destroys nothing
    let tools = annotations(&e, &["--read-only"]);
    assert!(!tools.contains_key("keep") && tools.contains_key("search"), "{tools:?}");
    for (name, hints) in &tools {
        assert_eq!(*hints, (json!(true), json!(false)), "{name}");
    }
}

// revert seals as write does: over a sealed current version with the key,
// else LOCKED, unless allow_plain.
#[test]
fn revert_over_sealed_content_seals_or_needs_allow_plain() {
    let e = Env::init();
    let pw = e.local("pw", b"correct horse battery staple\n").display().to_string();
    e.ok(&["cp", &host(e.local("one", b"plain")), "/s.txt"]);
    e.ok(&["keep", "/s.txt", "all"]);
    e.ok(&["keys", "add", "--new-password-file", &pw]);
    e.ok(&["--password-file", &pw, "cp", "--seal-content", &host(e.local("two", b"sealed")), "/s.txt"]);
    let r =
        session(&e, &["--password-file", &pw], &[init(), call(1, "revert", json!({"path": "/s.txt", "version": "1"}))]);
    let v = report(&r[1]);
    assert_eq!(v["sealed"], true, "{v}");
    e.ok(&["checkout", "/s.txt", "2"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "revert", json!({"path": "/s.txt", "version": "1"})),
            call(2, "revert", json!({"path": "/s.txt", "version": "1", "allow_plain": true})),
        ],
    );
    let text = error_text(&r[1]);
    assert!(text.starts_with("LOCKED") && text.contains("allow-plain"), "{text}");
    assert_eq!(report(&r[2])["sealed"], false, "{}", r[2]);
    assert_eq!(e.ok(&["cat", "/s.txt"]), "plain");
}

#[test]
fn keep_shows_and_sets() {
    let e = Env::init();
    e.ok(&["mkdir", "/Docs"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "write", json!({"path": "/Docs/a.md", "text": "1"})),
            call(2, "keep", json!({"path": "/Docs", "copies": "all"})),
            call(3, "write", json!({"path": "/Docs/a.md", "text": "2"})),
            call(4, "write", json!({"path": "/Docs/a.md", "text": "3"})),
            call(5, "keep", json!({"path": "/Docs/a.md"})),
            call(6, "keep", json!({"path": "/Docs", "copies": 0})),
            call(7, "keep", json!({"path": "/Docs", "copies": "some"})),
        ],
    );
    assert_eq!(report(&r[2])["keep_copies"], Value::Null);
    assert_eq!(report(&r[5])["files"], json!([{"path": "/Docs/a.md", "keep_copies": null}]));
    let set = report(&r[6]);
    assert_eq!(
        (set["keep_copies"].clone(), set["changed"].clone(), set["pruned"].clone()),
        (json!(0), json!(1), json!(2))
    );
    assert!(error_text(&r[7]).starts_with("USAGE"), "{}", r[7]);
    assert_eq!(e.json(&["log", "/Docs/a.md"])["versions"].as_array().unwrap().len(), 1);
}

// A dest or path ending with / names a folder that must exist; show says
// what it returns, which verify, not show, covers for signatures.
#[test]
fn a_trailing_slash_names_a_folder() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("f", b"f")), "/f.txt"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "mv", json!({"src": "/f.txt", "dest": "/C/"})),
            call(2, "write", json!({"path": "/D/", "text": "x"})),
            call(3, "mv", json!({"src": "/f.txt", "dest": "/f.txt/"})),
            json!({"jsonrpc": "2.0", "id": 4, "method": "tools/list"}),
        ],
    );
    assert!(error_text(&r[1]).starts_with("NOT_FOUND"), "{}", r[1]);
    assert!(error_text(&r[2]).starts_with("NOT_FOUND"), "{}", r[2]);
    assert!(error_text(&r[3]).starts_with("NOT_A_FOLDER"), "{}", r[3]);
    assert_eq!(e.ok(&["ls", "/"]), "f.txt\n");
    let show = r[4]["result"]["tools"].as_array().unwrap().iter().find(|t| t["name"] == "show").unwrap();
    let description = show["description"].as_str().unwrap();
    assert!(!description.contains("hash, signatures"), "{description}");
}

// read refuses what is not text it can give whole: a folder, more than
// 1 MiB, content that is damaged; a file without content reads as empty.
#[test]
fn read_edge_cases() {
    let e = Env::new();
    e.ok(&["init", "--chunk-size", "4"]);
    e.ok(&["mkdir", "/D"]);
    let c = e.container();
    c.create_file(amqhora::Id::ROOT, "empty", amqhora::FileOptions::new()).unwrap();
    let big = vec![b'x'; (1 << 20) + 1];
    c.create_file(amqhora::Id::ROOT, "big.txt", amqhora::FileOptions::new().content(&big[..])).unwrap();
    c.create_file(amqhora::Id::ROOT, "bad.txt", amqhora::FileOptions::new().content(&b"damaged"[..])).unwrap();
    drop(c);
    let db = rusqlite::Connection::open(&e.file).unwrap();
    // the last of the 4-byte chunks of "damaged"
    assert_eq!(db.execute("UPDATE blob_chunks SET data = x'00' WHERE data = x'676564'", []).unwrap(), 1);
    drop(db);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "read", json!({"path": "/D"})),
            call(2, "read", json!({"path": "/empty"})),
            call(3, "read", json!({"path": "/big.txt"})),
            call(4, "read", json!({"path": "/bad.txt"})),
        ],
    );
    assert!(error_text(&r[1]).starts_with("NOT_A_FILE"), "{}", r[1]);
    assert_eq!(report(&r[2]), json!({"path": "/empty", "version": null, "media_type": null, "size": 0, "text": ""}));
    let big = error_text(&r[3]);
    assert!(big.starts_with("NOT_TEXT") && big.contains("1048577 bytes"), "{big}");
    assert!(error_text(&r[4]).starts_with("CORRUPT"), "{}", r[4]);
}

// write to a path that ends with / names a folder: refused for a file, a
// folder and nothing; --type and a read-only file as cp has them.
#[test]
fn write_edge_cases() {
    let e = Env::init();
    e.ok(&["mkdir", "/D"]);
    e.ok(&["cp", &host(e.local("f", b"f")), "/f.txt"]);
    let c = e.container();
    let ro = c.create_file(amqhora::Id::ROOT, "ro.txt", amqhora::FileOptions::new()).unwrap();
    c.set_writable(ro, false).unwrap();
    drop(c);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "write", json!({"path": "/f.txt/", "text": "x"})),
            call(2, "write", json!({"path": "/D/", "text": "x"})),
            call(3, "write", json!({"path": "/N/", "text": "x"})),
            call(4, "write", json!({"path": "/D/n", "text": "# n", "media_type": "text/markdown"})),
            call(5, "write", json!({"path": "/ro.txt", "text": "x"})),
        ],
    );
    assert!(error_text(&r[1]).starts_with("NOT_A_FOLDER"), "{}", r[1]);
    assert!(error_text(&r[2]).starts_with("NOT_A_FILE"), "{}", r[2]);
    assert!(error_text(&r[3]).starts_with("NOT_FOUND"), "{}", r[3]);
    report(&r[4]);
    assert_eq!(e.json(&["stat", "/D/n"])["head"]["media_type"], "text/markdown");
    let ro = error_text(&r[5]);
    assert!(ro.starts_with("NOT_WRITABLE") && ro.contains("/ro.txt"), "{ro}");
}

// Blank lines are skipped; a line that is JSON but no object is an invalid
// request.
#[test]
fn blank_lines_and_requests_that_are_no_objects() {
    let e = Env::init();
    let input = format!("\n   \n[1, 2]\n{}\n", json!({"jsonrpc": "2.0", "id": 1, "method": "ping"}));
    let out = e.run_in(&["mcp"], input.as_bytes());
    assert_eq!(out.status.code(), Some(0));
    let r: Vec<Value> =
        String::from_utf8(out.stdout).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(r.len(), 2, "{r:?}");
    assert_eq!((r[0]["id"].clone(), r[0]["error"]["code"].clone()), (Value::Null, json!(-32600)));
    assert_eq!(r[1]["result"], json!({}));
}

// A command whose report ends in a failure, as verify with a signature
// that does not hold: the call fails with the code, the message and the
// report.
#[test]
fn a_report_that_ends_in_a_failure_is_an_error_with_the_report() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("one", b"one")), "/a"]);
    let key = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/keys/ed25519");
    e.ok(&["sign", "--key", key.to_str().unwrap(), "/a"]);
    let db = rusqlite::Connection::open(&e.file).unwrap();
    db.execute_batch("UPDATE signatures SET signature = zeroblob(64)").unwrap();
    drop(db);
    let r = session(&e, &["--read-only"], &[init(), call(1, "verify", json!({"path": "/a"}))]);
    let text = error_text(&r[1]);
    let (message, report) = text.split_once('\n').unwrap();
    assert!(message.contains("1 invalid"), "{text}");
    let report: Value = serde_json::from_str(report).unwrap();
    assert_eq!(report["signatures"][0]["status"], "invalid");
}

// log and show take a file's ID, which also names one in the trash
#[test]
fn history_of_a_file_in_the_trash_by_its_id() {
    let e = Env::init();
    let f = e.local("a.txt", b"one");
    e.ok(&["cp", &format!("host:{}", f.display()), "/a.txt"]);
    let id = e.json(&["stat", "/a.txt"])["id"].as_str().unwrap().to_string();
    e.ok(&["rm", "/a.txt"]);
    let r = session(
        &e,
        &["--read-only"],
        &[init(), call(1, "log", json!({"path": id})), call(2, "show", json!({"path": id, "version": "1"}))],
    );
    let log = report(&r[1]);
    assert_eq!((log["path"].as_str(), log["in_trash"].as_bool()), (Some("/a.txt"), Some(true)));
    assert_eq!(report(&r[2])["size"], 3);
}

// revert refuses to empty a file unless allow_empty, and writes nothing
// for the content the file has already
#[test]
fn revert_guards_against_emptying_and_repeating() {
    let e = Env::init();
    e.ok(&["cp", &host(e.local("empty", b"")), "/a.txt"]);
    e.ok(&["cp", &host(e.local("one", b"content")), "/a.txt"]);
    let r = session(
        &e,
        &[],
        &[
            init(),
            call(1, "revert", json!({"path": "/a.txt", "version": "1"})),
            call(2, "revert", json!({"path": "/a.txt", "version": "2"})),
            call(3, "revert", json!({"path": "/a.txt", "version": "1", "allow_empty": true})),
        ],
    );
    let text = error_text(&r[1]);
    assert!(text.starts_with("INVALID_ARGUMENT") && text.contains("allow-empty"), "{text}");
    assert_eq!(report(&r[2])["changed"], false);
    assert_eq!(report(&r[3])["label"], "3");
    assert_eq!(e.ok(&["cat", "/a.txt"]), "");
}
