//! The runner of `conformance/open.json`: opening damaged and foreign files
//! (rules R8 to R10 and R12).

use std::path::Path;
use std::sync::atomic::Ordering;

use amqhora::testing::OpenOptionsExt;
use amqhora::{CheckOptions, Container, Id, OpenOptions};
use serde_json::Value;

use super::{common::unhex, conformance_file, new_container_at, run_step, string};

/// Does to the closed file what the case's damage says: its SQL statements in
/// order on one plain connection with the driver's defaults, as another
/// program would, then the file's new content or its new length.
fn damage_file(path: &Path, items: &[Value]) -> Result<(), String> {
    let mut db: Option<rusqlite::Connection> = None;
    for d in items {
        if let Some(sql) = d["sql"].as_str() {
            // one connection: pragmas hold for what follows
            let conn = match &mut db {
                Some(conn) => conn,
                None => db.insert(rusqlite::Connection::open(path).map_err(|e| e.to_string())?),
            };
            conn.execute_batch(sql).map_err(|e| format!("damage {sql:?}: {e}"))?;
            continue;
        }
        if let Some(conn) = db.take() {
            conn.close().map_err(|(_, e)| e.to_string())?;
        }
        if let Some(bytes) = d["file"].as_str() {
            std::fs::write(path, unhex(bytes)).map_err(|e| e.to_string())?;
        } else if let Some(length) = d["truncate"].as_u64() {
            std::fs::OpenOptions::new()
                .write(true)
                .open(path)
                .and_then(|f| f.set_len(length))
                .map_err(|e| e.to_string())?;
        } else {
            return Err(format!("a damage item with nothing to do: {d}"));
        }
    }
    if let Some(conn) = db {
        conn.close().map_err(|(_, e)| e.to_string())?;
    }
    Ok(())
}

/// Runs one case; an error describes the first difference.
fn run_open_case(case: &Value) -> Result<(), String> {
    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("case.amqhora");
    let (c, s) = new_container_at(case, Id::parse("ffffffffffffffffffffffffffffffff").unwrap(), Some(&path));
    let setup = case["setup"].as_array().expect("setup");
    for (n, step) in setup.iter().enumerate() {
        if let Some(now) = step["now"].as_i64() {
            s.clock.0.store(now, Ordering::SeqCst);
        }
        s.random.start_step(n as u64 + 1);
        let got = run_step(&c, &s, step, None);
        if got != string(&step["expect"]) {
            return Err(format!(
                "setup step {} ({} {}): got {got}, want {}",
                n + 1,
                step["op"],
                step["id"],
                step["expect"]
            ));
        }
    }
    c.close().map_err(|e| e.to_string())?;
    damage_file(&path, case["damage"].as_array().expect("damage"))?;

    let options =
        OpenOptions::new().clock(s.clock.clone()).id_source(s.ids.clone()).random(s.random.clone()).argon2(8, 1);
    let opened = Container::open(&path, options);
    let got = match &opened {
        Ok(_) => "ok".to_owned(),
        Err(e) => e.code().map_or_else(|| format!("unexpected error: {e}"), |c| c.as_str().to_owned()),
    };
    if got != string(&case["expect"]) {
        let detail = opened.as_ref().err().map(|e| e.to_string()).unwrap_or_default();
        return Err(format!("open: got {got} ({detail}), want {}", case["expect"]));
    }
    let Ok(c) = opened else { return Ok(()) };

    let problems = c.maintenance().check(CheckOptions::new().content(true)).map_err(|e| format!("check: {e}"))?;
    let mut kinds: Vec<&str> = problems.iter().map(|p| p.kind.as_str()).collect();
    kinds.sort_unstable();
    let want: Vec<&str> = case["check"].as_array().expect("check").iter().map(string).collect();
    if kinds != want {
        let all: Vec<String> = problems.iter().map(|p| p.to_string()).collect();
        return Err(format!("check reports {all:?}, want {want:?}"));
    }
    for (n, step) in case["after"].as_array().expect("after").iter().enumerate() {
        if let Some(now) = step["now"].as_i64() {
            s.clock.0.store(now, Ordering::SeqCst);
        }
        s.random.start_step((setup.len() + n + 1) as u64);
        let expect = string(&step["expect"]);
        let before = (expect != "ok").then(|| c.maintenance().dump().expect("dump"));
        let got = run_step(&c, &s, step, None);
        let what = format!("step {} after opening ({} {})", n + 1, step["op"], step["id"]);
        if got != expect {
            return Err(format!("{what}: got {got}, want {expect}"));
        }
        if let Some(before) = before
            && c.maintenance().dump().expect("dump") != before
        {
            return Err(format!("{what} failed but changed the state"));
        }
    }
    // text that is not UTF-8 where the dump reads it strictly makes it fail
    if let Some(want) = case["dump"].as_str() {
        let got = match c.maintenance().dump() {
            Ok(_) => "ok".to_owned(),
            Err(e) => e.code().map_or_else(|| format!("unexpected error: {e}"), |c| c.as_str().to_owned()),
        };
        if got != want {
            return Err(format!("dump: got {got}, want {want}"));
        }
        return c.close().map_err(|e| e.to_string());
    }
    let got = c.maintenance().dump().map_err(|e| format!("dump: {e}"))?.to_json();
    if got != case["final"] {
        return Err(format!(
            "final state differs\ngot:  {}\nwant: {}",
            serde_json::to_string_pretty(&got).unwrap(),
            serde_json::to_string_pretty(&case["final"]).unwrap()
        ));
    }
    c.close().map_err(|e| e.to_string())
}

#[test]
fn conformance_open() {
    let doc = conformance_file("open.json");
    let cases = doc["cases"].as_array().unwrap();
    let mut failures = Vec::new();
    for case in cases {
        if let Err(e) = run_open_case(case) {
            failures.push(format!("open.json: {}: {e}", string(&case["name"])));
        }
    }
    println!("open.json: {} cases", cases.len());
    assert!(failures.is_empty(), "{} of {} cases fail:\n{}", failures.len(), cases.len(), failures.join("\n\n"));
}
