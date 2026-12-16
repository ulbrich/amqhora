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
    for t in ["ls", "tree", "stat", "read", "write", "mkdir", "mv", "rm", "log", "diff", "search", "describe", "trash"]
    {
        assert!(tools.contains(&t), "{t} in {tools:?}");
    }
    for t in ["purge", "empty", "keys", "export"] {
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
            // only the current version is kept unless the file keeps more
            call(5, "read", json!({"path": "/Docs/a.md", "version": "2"})),
            call(6, "ls", json!({"path": "/Docs"})),
            call(7, "log", json!({"path": "/Docs/a.md"})),
            call(8, "search", json!({"query": "again"})),
            call(9, "describe", json!({"path": "/Docs", "purpose": "Notes"})),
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
    assert_eq!(report(&r[9])["purpose"], "Notes");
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
            call(3, "describe", json!({"path": "/Docs", "title": "x"})),
            call(4, "describe", json!({"path": "/Docs"})),
        ],
    );
    let tools: Vec<&str> =
        r[1]["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert!(tools.contains(&"ls") && tools.contains(&"read") && tools.contains(&"describe"), "{tools:?}");
    assert!(!tools.contains(&"write") && !tools.contains(&"mkdir") && !tools.contains(&"rm"), "{tools:?}");
    assert_eq!(r[2]["error"]["code"], -32602);
    assert!(error_text(&r[3]).starts_with("READ_ONLY"), "{}", r[3]);
    assert_eq!(report(&r[4])["title"], Value::Null);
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
