//! SQL over Hrana (the libSQL HTTP protocol) at `/sql/<bucket>`: the app's
//! own tables in the bucket's container, with a guard for the core tables.

mod common;

use aws_sdk_s3::primitives::ByteStream;
use common::*;
use serde_json::{Value, json};

struct Sql {
    http: reqwest::Client,
    url: String,
}

impl Sql {
    fn new(s: &Server, bucket: &str) -> Sql {
        Sql { http: reqwest::Client::new(), url: format!("{}/sql/{bucket}", s.url()) }
    }

    /// Sends a pipeline; the HTTP status and the body.
    async fn pipeline(&self, baton: Option<&str>, requests: Value) -> (u16, Value) {
        let r = self
            .http
            .post(format!("{}/v2/pipeline", self.url))
            .bearer_auth(SECRET_KEY)
            .json(&json!({ "baton": baton, "requests": requests }))
            .send()
            .await
            .unwrap();
        let status = r.status().as_u16();
        let text = r.text().await.unwrap();
        (status, serde_json::from_str(&text).unwrap_or(Value::String(text)))
    }

    /// Runs statements in one closed stream; the results.
    async fn run(&self, stmts: &[Value]) -> Vec<Value> {
        let mut requests: Vec<Value> = stmts.iter().map(|s| json!({"type": "execute", "stmt": s})).collect();
        requests.push(json!({"type": "close"}));
        let (status, body) = self.pipeline(None, Value::Array(requests)).await;
        assert_eq!(status, 200, "{body}");
        assert!(body["baton"].is_null());
        let mut results = body["results"].as_array().unwrap().clone();
        results.pop();
        results
    }

    /// Runs one statement and returns its result, panicking on an error.
    async fn ok(&self, sql: &str) -> Value {
        let r = self.run(&[json!({ "sql": sql })]).await.remove(0);
        assert_eq!(r["type"], "ok", "{sql}: {r}");
        r["response"]["result"].clone()
    }

    /// Runs one statement that must fail; the error message.
    async fn err(&self, sql: &str) -> String {
        let r = self.run(&[json!({ "sql": sql })]).await.remove(0);
        assert_eq!(r["type"], "error", "{sql} should fail: {r}");
        r["error"]["message"].as_str().unwrap().to_string()
    }
}

async fn setup() -> (Server, aws_sdk_s3::Client, Sql) {
    let s = Server::start().await;
    let c = s.client();
    c.create_bucket().bucket("box").send().await.unwrap();
    let q = Sql::new(&s, "box");
    (s, c, q)
}

#[tokio::test]
async fn select() {
    let (_s, _c, q) = setup().await;
    let r = q.ok("SELECT 1 AS one, 'a' AS t, 2.5, NULL, x'00ff'").await;
    assert_eq!(r["cols"][0]["name"], "one");
    assert_eq!(
        r["rows"][0],
        json!([
            {"type": "integer", "value": "1"},
            {"type": "text", "value": "a"},
            {"type": "float", "value": 2.5},
            {"type": "null"},
            {"type": "blob", "base64": "AP8="}
        ])
    );
    assert_eq!(r["affected_row_count"], 0);
}

#[tokio::test]
async fn tables_and_arguments() {
    let (s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_items (id INTEGER PRIMARY KEY, name TEXT, score REAL, data BLOB)").await;
    let args = json!([
        {"type": "text", "value": "first"},
        {"type": "float", "value": 1.5},
        {"type": "blob", "base64": "AQID"}
    ]);
    let r = q.run(&[json!({"sql": "INSERT INTO x_items (name, score, data) VALUES (?, ?, ?)", "args": args})]).await;
    assert_eq!(r[0]["response"]["result"]["affected_row_count"], 1);
    assert_eq!(r[0]["response"]["result"]["last_insert_rowid"], "1");
    let named = json!([{"name": ":n", "value": {"type": "text", "value": "second"}}, {"name": ":s", "value": {"type": "integer", "value": "7"}}]);
    q.run(&[json!({"sql": "INSERT INTO x_items (name, score) VALUES (:n, :s)", "named_args": named})]).await;
    let r = q.ok("SELECT name, score, data FROM x_items ORDER BY id").await;
    assert_eq!(r["rows"][0][2], json!({"type": "blob", "base64": "AQID"}));
    assert_eq!(r["rows"][1][0], json!({"type": "text", "value": "second"}));
    assert_eq!(r["rows"][1][1], json!({"type": "float", "value": 7.0}));
    // the table is registered, so `check` finds nothing wrong
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    assert!(ct.extensions().get("x_items").unwrap().is_some());
    assert!(ct.maintenance().check(amqhora::CheckOptions::new()).unwrap().is_empty());
}

#[tokio::test]
async fn the_guard() {
    let (_s, _c, q) = setup().await;
    for sql in [
        "INSERT INTO nodes (id) VALUES (x'00')",
        "UPDATE meta SET value = 'x'",
        "DELETE FROM versions",
        "CREATE TABLE items (id INTEGER)",
        "CREATE TABLE x_a (id INTEGER); CREATE TRIGGER t AFTER INSERT ON x_a BEGIN SELECT 1; END",
        "CREATE VIEW x_v AS SELECT 1",
        "CREATE TEMP TABLE x_t (id INTEGER)",
        "ATTACH DATABASE ':memory:' AS other",
        "PRAGMA writable_schema = 1",
        "PRAGMA journal_mode = DELETE",
        "SELECT * FROM encryption_keys",
        "DROP TABLE nodes",
        "CREATE INDEX x_i ON nodes (name)",
        "ALTER TABLE nodes ADD COLUMN x INTEGER",
        "CREATE VIRTUAL TABLE x_r USING rtree (id, a, b)",
        "CREATE VIRTUAL TABLE plain USING fts5 (body)",
    ] {
        let message = q.err(sql).await;
        assert!(!message.is_empty(), "{sql}");
    }
    // the guard, not only the parser: one statement at a time
    q.ok("CREATE TABLE x_a (id INTEGER)").await;
    for sql in ["CREATE TRIGGER x_t AFTER INSERT ON x_a BEGIN SELECT 1; END", "CREATE VIEW x_v AS SELECT 1"] {
        let m = q.err(sql).await;
        assert!(m.starts_with("not authorized"), "{sql}: {m}");
    }
    // reading the tree is fine, and so are pragmas that only read
    q.ok("SELECT count(*) FROM nodes").await;
    q.ok("PRAGMA table_info(nodes)").await;
    q.ok("CREATE VIRTUAL TABLE x_find USING fts5 (body)").await;
    q.ok("INSERT INTO x_find (body) VALUES ('hello world')").await;
    let r = q.ok("SELECT count(*) FROM x_find WHERE x_find MATCH 'hello'").await;
    assert_eq!(r["rows"][0][0]["value"], "1");
}

// R12: a foreign key to a core table is to its primary key and cascades.
#[tokio::test]
async fn foreign_keys_to_core_tables() {
    let (s, c, q) = setup().await;
    let m = q.err("CREATE TABLE x_bad (node BLOB REFERENCES nodes(id))").await;
    assert!(m.contains("R12"), "{m}");
    q.err("CREATE TABLE x_bad2 (node BLOB REFERENCES nodes(parent_id) ON DELETE CASCADE)").await;
    let r = q.ok("SELECT count(*) FROM sqlite_schema WHERE name LIKE 'x_bad%'").await;
    assert_eq!(r["rows"][0][0]["value"], "0", "nothing of a refused table is left");
    q.ok("CREATE TABLE x_meta (node BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, note TEXT)").await;
    // rows that point at a file S3 wrote go with it
    c.put_object().bucket("box").key("a.txt").body(ByteStream::from_static(b"x")).send().await.unwrap();
    q.ok("INSERT INTO x_meta SELECT id, 'tagged' FROM nodes WHERE name = 'a.txt'").await;
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    let id = ct.node_at("a.txt").unwrap().id;
    ct.trash().delete(id).unwrap();
    ct.trash().purge(id).unwrap();
    let r = q.ok("SELECT count(*) FROM x_meta").await;
    assert_eq!(r["rows"][0][0]["value"], "0");
}

#[tokio::test]
async fn batches() {
    let (_s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_n (v INTEGER UNIQUE)").await;
    let step = |sql: &str, cond: Value| json!({"stmt": {"sql": sql}, "condition": cond});
    let steps = json!([
        step("BEGIN", Value::Null),
        step("INSERT INTO x_n VALUES (1)", json!({"type": "ok", "step": 0})),
        step("INSERT INTO x_n VALUES (1)", json!({"type": "ok", "step": 1})),
        step(
            "COMMIT",
            json!({"type": "and", "conds": [{"type": "ok", "step": 2}, {"type": "not", "cond": {"type": "is_autocommit"}}]})
        ),
        step("ROLLBACK", json!({"type": "or", "conds": [{"type": "error", "step": 1}, {"type": "error", "step": 2}]})),
    ]);
    let (status, body) =
        q.pipeline(None, json!([{"type": "batch", "batch": {"steps": steps}}, {"type": "close"}])).await;
    assert_eq!(status, 200);
    let res = &body["results"][0]["response"]["result"];
    assert!(res["step_results"][0].is_object() && res["step_results"][1].is_object());
    assert!(res["step_errors"][2].is_object(), "{res}");
    assert!(res["step_results"][3].is_null() && res["step_errors"][3].is_null(), "skipped");
    assert!(res["step_results"][4].is_object(), "rolled back");
    let r = q.ok("SELECT count(*) FROM x_n").await;
    assert_eq!(r["rows"][0][0]["value"], "0", "all or nothing");
}

// A stream keeps its connection between requests: interactive transactions.
#[tokio::test]
async fn streams() {
    let (_s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_s (v INTEGER)").await;
    let exec = |sql: &str| json!({"type": "execute", "stmt": {"sql": sql}});
    let (_, body) = q.pipeline(None, json!([exec("BEGIN"), exec("INSERT INTO x_s VALUES (1)")])).await;
    let baton = body["baton"].as_str().expect("an open stream has a baton").to_string();
    // another stream does not see what is not committed
    let r = q.ok("SELECT count(*) FROM x_s").await;
    assert_eq!(r["rows"][0][0]["value"], "0");
    let (_, body) =
        q.pipeline(Some(&baton), json!([{"type": "get_autocommit"}, exec("SELECT count(*) FROM x_s")])).await;
    assert_eq!(body["results"][0]["response"]["is_autocommit"], false);
    assert_eq!(body["results"][1]["response"]["result"]["rows"][0][0]["value"], "1");
    let baton = body["baton"].as_str().unwrap().to_string();
    let (_, body) = q.pipeline(Some(&baton), json!([exec("COMMIT"), {"type": "close"}])).await;
    assert!(body["baton"].is_null());
    assert_eq!(q.ok("SELECT count(*) FROM x_s").await["rows"][0][0]["value"], "1");
    // a closed or unknown stream is gone
    let (status, _) = q.pipeline(Some(&baton), json!([exec("SELECT 1")])).await;
    assert_eq!(status, 400);
}

// Writers queue: many at once all succeed. A transaction left open across
// pipelines does not hold the queue, and finishes while a writer that is
// first in the queue waits for its lock: neither waits for the other.
#[tokio::test]
async fn writers_queue() {
    let (_s, _c, q) = setup().await;
    let q = std::sync::Arc::new(q);
    q.ok("CREATE TABLE x_w (v INTEGER)").await;
    let mut writers = Vec::new();
    for n in 0..32 {
        let q = q.clone();
        writers.push(tokio::spawn(async move {
            for k in 0..5 {
                q.ok(&format!("INSERT INTO x_w VALUES ({})", n * 10 + k)).await;
            }
        }));
    }
    for w in writers {
        w.await.unwrap();
    }
    assert_eq!(q.ok("SELECT count(*) FROM x_w").await["rows"][0][0]["value"], "160");
    let exec = |sql: &str| json!({"type": "execute", "stmt": {"sql": sql}});
    let (_, body) = q.pipeline(None, json!([exec("BEGIN IMMEDIATE"), exec("INSERT INTO x_w VALUES (-1)")])).await;
    let baton = body["baton"].as_str().unwrap().to_string();
    let waiting = {
        let q = q.clone();
        tokio::spawn(async move { q.ok("INSERT INTO x_w VALUES (-2)").await })
    };
    tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    let started = std::time::Instant::now();
    let (_, body) =
        q.pipeline(Some(&baton), json!([exec("INSERT INTO x_w VALUES (-3)"), exec("COMMIT"), {"type": "close"}])).await;
    assert_eq!(body["results"][1]["type"], "ok", "{body}");
    assert!(started.elapsed() < std::time::Duration::from_secs(1));
    waiting.await.unwrap();
    assert_eq!(q.ok("SELECT count(*) FROM x_w WHERE v < 0").await["rows"][0][0]["value"], "3");
}

// A stream left open is rolled back after a while, so it does not hold the
// file's write lock for ever.
#[tokio::test]
async fn idle_streams_end() {
    let s = Server::start_with(|c| c.sql_stream_timeout = std::time::Duration::from_millis(300)).await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let q = Sql::new(&s, "box");
    q.ok("CREATE TABLE x_s (v INTEGER)").await;
    let exec = |sql: &str| json!({"type": "execute", "stmt": {"sql": sql}});
    let (_, body) = q.pipeline(None, json!([exec("BEGIN IMMEDIATE"), exec("INSERT INTO x_s VALUES (1)")])).await;
    let baton = body["baton"].as_str().unwrap().to_string();
    tokio::time::sleep(std::time::Duration::from_millis(900)).await;
    // the write lock is free again
    q.ok("INSERT INTO x_s VALUES (2)").await;
    assert_eq!(q.ok("SELECT group_concat(v) FROM x_s").await["rows"][0][0]["value"], "2");
    assert_eq!(q.pipeline(Some(&baton), json!([exec("SELECT 1")])).await.0, 400);
}

#[tokio::test]
async fn sequences_stored_sql_and_errors_in_between() {
    let (_s, _c, q) = setup().await;
    let (status, body) = q
        .pipeline(
            None,
            json!([
                {"type": "sequence", "sql": "CREATE TABLE x_q (v INTEGER); INSERT INTO x_q VALUES (1); INSERT INTO x_q VALUES (2)"},
                {"type": "execute", "stmt": {"sql": "SELECT nonsense FROM nowhere"}},
                {"type": "store_sql", "sql_id": 1, "sql": "SELECT sum(v) FROM x_q"},
                {"type": "execute", "stmt": {"sql_id": 1}},
                {"type": "close_sql", "sql_id": 1},
                {"type": "execute", "stmt": {"sql_id": 1}},
                {"type": "close"}
            ]),
        )
        .await;
    assert_eq!(status, 200);
    let r = body["results"].as_array().unwrap();
    assert_eq!(r[0]["type"], "ok");
    assert_eq!(r[1]["type"], "error", "an error does not stop the pipeline");
    assert_eq!(r[3]["response"]["result"]["rows"][0][0]["value"], "3");
    assert_eq!(r[5]["type"], "error", "the stored statement is gone");
}

#[tokio::test]
async fn access() {
    let (s, _c, q) = setup().await;
    let http = reqwest::Client::new();
    let body = json!({"requests": [{"type": "close"}]});
    let r = http.post(format!("{}/v2/pipeline", q.url)).json(&body).send().await.unwrap();
    assert_eq!(r.status(), 401);
    let r = http.post(format!("{}/v2/pipeline", q.url)).bearer_auth("wrong").json(&body).send().await.unwrap();
    assert_eq!(r.status(), 401);
    let r = http.post(format!("{}/v3/pipeline", q.url)).bearer_auth(SECRET_KEY).json(&body).send().await.unwrap();
    assert_eq!(r.status(), 200, "v3 too");
    let r = http.get(format!("{}/v2", q.url)).send().await.unwrap();
    assert_eq!(r.status(), 200, "the version check needs no keys");
    let r = http
        .post(format!("{}/sql/nobox/v2/pipeline", s.url()))
        .bearer_auth(SECRET_KEY)
        .json(&body)
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 404);
    let r = http.post(format!("{}/v2/pipeline", q.url)).bearer_auth(SECRET_KEY).body("not json").send().await.unwrap();
    assert_eq!(r.status(), 400);
    let r = http
        .post(format!("{}/v2/pipeline", q.url))
        .bearer_auth(SECRET_KEY)
        .json(&json!({"requests": [{"type": "no_such_request"}]}))
        .send()
        .await
        .unwrap();
    let body: Value = r.json().await.unwrap();
    assert_eq!(body["results"][0]["error"]["code"], "NOT_SUPPORTED", "{body}");
}

// Without --sql there is no SQL endpoint, and `sql` is no bucket name.
#[tokio::test]
async fn off_unless_asked() {
    let s = Server::start_with(|c| c.sql = false).await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let r = reqwest::Client::new()
        .post(format!("{}/sql/box/v2/pipeline", s.url()))
        .bearer_auth(SECRET_KEY)
        .json(&json!({"requests": []}))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_client_error());
    assert!(!amqhorad::valid_bucket_name("sql"));
}

// The same file serves S3 and SQL at once.
#[tokio::test]
async fn sql_while_uploading() {
    let (_s, c, q) = setup().await;
    q.ok("CREATE TABLE x_log (n INTEGER)").await;
    let uploads = tokio::spawn(async move {
        for n in 0..10 {
            let body = vec![n as u8; 2_000_000];
            c.put_object().bucket("box").key(format!("f{n}")).body(ByteStream::from(body)).send().await.unwrap();
        }
    });
    for n in 0..50 {
        q.ok(&format!("INSERT INTO x_log VALUES ({n})")).await;
    }
    uploads.await.unwrap();
    assert_eq!(q.ok("SELECT count(*) FROM x_log").await["rows"][0][0]["value"], "50");
}

// With --wal the container is in WAL mode while the server has it open.
#[tokio::test]
async fn wal_while_open() {
    let s = Server::start_with(|c| c.wal = true).await;
    s.client().create_bucket().bucket("box").send().await.unwrap();
    let conn = amqhora::rusqlite::Connection::open(s.data().join("box.amqhora")).unwrap();
    let mode: String = conn.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap();
    assert_eq!(mode, "wal");
}

// Names the register refuses, and renames to them, are refused; renames and
// drops keep the register in step, so `check` finds nothing wrong.
#[tokio::test]
async fn names_renames_and_drops() {
    let (s, _c, q) = setup().await;
    for sql in
        ["CREATE TABLE x_Items (id INTEGER)", "CREATE TABLE \"x_a b\" (id INTEGER)", "CREATE TABLE x_ (id INTEGER)"]
    {
        let m = q.err(sql).await;
        assert!(m.contains("R12"), "{sql}: {m}");
    }
    q.ok("CREATE TABLE x_old (id INTEGER)").await;
    let m = q.err("ALTER TABLE x_old RENAME TO notes").await;
    assert!(m.contains("R12"), "{m}");
    q.ok("ALTER TABLE x_old RENAME TO x_new").await;
    q.ok("ALTER TABLE x_new ADD COLUMN body TEXT").await;
    q.ok("CREATE TABLE x_gone (id INTEGER)").await;
    q.ok("DROP TABLE x_gone").await;
    q.ok("CREATE VIRTUAL TABLE x_find USING fts5 (body)").await;
    q.ok("DROP TABLE x_find").await;
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    let names: Vec<String> = ct.extensions().all().unwrap().into_iter().map(|e| e.name).collect();
    assert_eq!(names, ["x_amqhorad_headers", "x_amqhorad_objects", "x_new"]);
    assert!(ct.maintenance().check(amqhora::CheckOptions::new()).unwrap().is_empty());
}

// A table made inside a transaction that rolls back is not registered.
#[tokio::test]
async fn rolled_back_tables_are_not_registered() {
    let (s, _c, q) = setup().await;
    let exec = |sql: &str| json!({"type": "execute", "stmt": {"sql": sql}});
    let (_, body) = q
        .pipeline(
            None,
            json!([exec("BEGIN"), exec("CREATE TABLE x_t (id INTEGER)"), exec("ROLLBACK"), {"type": "close"}]),
        )
        .await;
    assert!(body["results"].as_array().unwrap().iter().all(|r| r["type"] == "ok"), "{body}");
    let ct = amqhora::Container::open(s.data().join("box.amqhora"), amqhora::OpenOptions::new()).unwrap();
    assert!(ct.extensions().get("x_t").unwrap().is_none());
    assert!(ct.maintenance().check(amqhora::CheckOptions::new()).unwrap().is_empty());
}

// Many writes at once share commits (group commit): each pipeline still gets
// its own results, a statement that fails is undone alone, and everything
// that succeeded is there afterwards.
#[tokio::test(flavor = "multi_thread", worker_threads = 8)]
async fn writes_at_once_keep_their_own_results() {
    let (_s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_t (id INTEGER PRIMARY KEY, v TEXT NOT NULL)").await;
    let q = std::sync::Arc::new(q);
    let tasks: Vec<_> = (0..64)
        .map(|n| {
            let q = q.clone();
            tokio::spawn(async move {
                // every eighth one breaks NOT NULL in its second statement
                let second = if n % 8 == 0 { "NULL".to_string() } else { format!("'b{n}'") };
                let stmts = [
                    json!({"sql": "INSERT INTO x_t (id, v) VALUES (?, ?)", "args": [
                        {"type": "integer", "value": (n * 2).to_string()}, {"type": "text", "value": format!("a{n}")}]}),
                    json!({"sql": format!("INSERT INTO x_t (id, v) VALUES ({}, {second})", n * 2 + 1)}),
                ];
                (n, q.run(&stmts).await)
            })
        })
        .collect();
    for t in tasks {
        let (n, results) = t.await.unwrap();
        assert_eq!(results[0]["type"], "ok", "{n}: {results:?}");
        assert_eq!(results[0]["response"]["result"]["last_insert_rowid"], (n * 2).to_string());
        assert_eq!(results[1]["type"], if n % 8 == 0 { "error" } else { "ok" }, "{n}: {results:?}");
    }
    let count = q.ok("SELECT count(*) FROM x_t").await;
    assert_eq!(count["rows"][0][0]["value"], (64 * 2 - 8).to_string());
}

// `describe` tells a statement's parameters and columns without running it,
// and the guard still decides what it may name.
#[tokio::test]
async fn describe_runs_nothing() {
    let (_s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, at REAL)").await;
    let (status, body) = q
        .pipeline(
            None,
            json!([
                {"type": "describe", "sql": "SELECT id, body AS text, 1 + 1 FROM x_notes WHERE id = ?1 AND body = :b"},
                {"type": "store_sql", "sql_id": 7, "sql": "INSERT INTO x_notes (body) VALUES (?)"},
                {"type": "describe", "sql_id": 7},
                {"type": "describe", "sql": "EXPLAIN SELECT 1"},
                {"type": "describe", "sql": "DELETE FROM nodes"},
                {"type": "close"}
            ]),
        )
        .await;
    assert_eq!(status, 200, "{body}");
    let r = &body["results"];
    assert_eq!(r[0]["type"], "ok", "{body}");
    let d = &r[0]["response"]["result"];
    assert_eq!(d["params"], json!([{"name": "?1"}, {"name": ":b"}]));
    assert_eq!(
        d["cols"],
        json!([
            {"name": "id", "decltype": "INTEGER"},
            {"name": "text", "decltype": "TEXT"},
            {"name": "1 + 1", "decltype": null}
        ])
    );
    assert_eq!(d["is_explain"], false);
    assert_eq!(d["is_readonly"], true);
    let d = &r[2]["response"]["result"];
    assert_eq!(d["params"], json!([{"name": null}]));
    assert_eq!(d["cols"], json!([]));
    assert_eq!(d["is_readonly"], false);
    assert_eq!(r[3]["response"]["result"]["is_explain"], true);
    assert_eq!(r[4]["type"], "error", "the guard refuses the core tables: {body}");
    // nothing ran
    assert_eq!(q.ok("SELECT count(*) FROM x_notes").await["rows"][0][0]["value"], "0");
}

impl Sql {
    /// Runs a batch through a cursor: the HTTP status and the lines of the
    /// body, each a JSON value.
    async fn cursor(&self, baton: Option<&str>, steps: Value) -> (u16, Vec<Value>) {
        let r = self
            .http
            .post(format!("{}/v3/cursor", self.url))
            .bearer_auth(SECRET_KEY)
            .json(&json!({ "baton": baton, "batch": { "steps": steps } }))
            .send()
            .await
            .unwrap();
        let status = r.status().as_u16();
        let text = r.text().await.unwrap();
        let lines = text.lines().map(|l| serde_json::from_str(l).unwrap_or(Value::String(l.to_string()))).collect();
        (status, lines)
    }
}

// A cursor sends a batch's results as they come, one JSON value a line:
// first the baton, then for each step that runs its columns, its rows and
// its end, or its error. Skipped steps send nothing. The stream goes on
// under the baton.
#[tokio::test]
async fn cursors() {
    let (_s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_n (v INTEGER)").await;
    q.ok("INSERT INTO x_n VALUES (1), (2), (3)").await;
    let (status, lines) = q
        .cursor(
            None,
            json!([
                {"stmt": {"sql": "SELECT v FROM x_n ORDER BY v"}},
                {"stmt": {"sql": "SELECT nothing FROM nowhere"}},
                {"condition": {"type": "ok", "step": 1}, "stmt": {"sql": "DELETE FROM x_n"}},
                {"stmt": {"sql": "INSERT INTO x_n VALUES (?)", "args": [{"type": "integer", "value": "4"}]}}
            ]),
        )
        .await;
    assert_eq!(status, 200, "{lines:?}");
    let baton = lines[0]["baton"].as_str().expect("the first line holds the baton").to_string();
    let kinds: Vec<&str> = lines[1..].iter().map(|l| l["type"].as_str().unwrap()).collect();
    assert_eq!(
        kinds,
        ["step_begin", "row", "row", "row", "step_end", "step_error", "step_begin", "step_end"],
        "{lines:?}"
    );
    assert_eq!(lines[1]["step"], 0);
    assert_eq!(lines[1]["cols"], json!([{"name": "v", "decltype": "INTEGER"}]));
    assert_eq!(lines[2]["row"], json!([{"type": "integer", "value": "1"}]));
    assert_eq!(lines[6]["step"], 1);
    assert_eq!(lines[7]["step"], 3);
    assert_eq!(lines[8]["affected_row_count"], 1);

    // the stream goes on under the baton
    let (status, body) = q
        .pipeline(
            Some(&baton),
            json!([{"type": "execute", "stmt": {"sql": "SELECT count(*) FROM x_n"}}, {"type": "close"}]),
        )
        .await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(body["results"][0]["response"]["result"]["rows"][0][0]["value"], "4");

    // an ended stream is refused before anything is sent
    let (status, _) = q.cursor(Some(&baton), json!([{"stmt": {"sql": "SELECT 1"}}])).await;
    assert_eq!(status, 400);
}

// Many rows stream through without the server holding them all.
#[tokio::test]
async fn cursors_stream_many_rows() {
    let (_s, _c, q) = setup().await;
    let (status, lines) = q
        .cursor(
            None,
            json!([{"stmt": {"sql": "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 50000) SELECT i FROM n"}}]),
        )
        .await;
    assert_eq!(status, 200);
    assert_eq!(lines.iter().filter(|l| l["type"] == "row").count(), 50_000);
    assert_eq!(lines.last().unwrap()["type"], "step_end");
}

/// A write transaction as libSQL clients send it in one batch.
fn txn(stmts: &[String]) -> Value {
    let mut steps = vec![json!({"stmt": {"sql": "BEGIN IMMEDIATE"}})];
    for (i, s) in stmts.iter().enumerate() {
        steps.push(json!({"stmt": {"sql": s}, "condition": {"type": "ok", "step": i}}));
    }
    steps.push(json!({"stmt": {"sql": "COMMIT"}, "condition": {"type": "ok", "step": stmts.len()}}));
    steps.push(json!({"stmt": {"sql": "ROLLBACK"}, "condition": {"type": "not", "cond": {"type": "is_autocommit"}}}));
    json!([{"type": "batch", "batch": {"steps": steps}}, {"type": "close"}])
}

// Transactions sent at once, each in a batch of its own, keep their own
// outcome: one that fails in the middle or at its COMMIT (a deferred
// foreign key) is rolled back whole, the others are kept whole.
#[tokio::test]
async fn transactions_at_once_keep_their_own_outcome() {
    let (_s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_parent (id INTEGER PRIMARY KEY)").await;
    q.ok("CREATE TABLE x_t (id INTEGER PRIMARY KEY, v TEXT NOT NULL, \
          parent INTEGER REFERENCES x_parent(id) DEFERRABLE INITIALLY DEFERRED)")
        .await;
    let q = std::sync::Arc::new(q);
    let tasks: Vec<_> = (0..48)
        .map(|n: i64| {
            let q = q.clone();
            tokio::spawn(async move {
                // every sixth breaks NOT NULL in its third statement, every
                // sixth but three points at no parent, found only at COMMIT
                let third = match n % 6 {
                    0 => format!("INSERT INTO x_t (id, v) VALUES ({}, NULL)", n * 10 + 2),
                    3 => format!("INSERT INTO x_t (id, v, parent) VALUES ({}, 'c', 999999)", n * 10 + 2),
                    _ => format!("INSERT INTO x_t (id, v) VALUES ({}, 'c')", n * 10 + 2),
                };
                let stmts = [
                    format!("INSERT INTO x_t (id, v) VALUES ({}, 'a')", n * 10),
                    format!("INSERT INTO x_t (id, v) VALUES ({}, 'b')", n * 10 + 1),
                    third,
                ];
                (n, q.pipeline(None, txn(&stmts)).await)
            })
        })
        .collect();
    for t in tasks {
        let (n, (status, body)) = t.await.unwrap();
        assert_eq!(status, 200, "{body}");
        let r = &body["results"][0]["response"]["result"];
        let errors = r["step_errors"].as_array().unwrap();
        let results = r["step_results"].as_array().unwrap();
        match n % 6 {
            0 => {
                assert!(!errors[3].is_null(), "{n}: the NULL fails: {r}");
                assert!(results[4].is_null() && errors[4].is_null(), "{n}: COMMIT is skipped: {r}");
                assert!(!results[5].is_null(), "{n}: ROLLBACK runs: {r}");
            }
            3 => {
                assert!(errors[3].is_null(), "{n}: {r}");
                let e = &errors[4];
                assert!(e["message"].as_str().unwrap_or("").contains("FOREIGN KEY"), "{n}: COMMIT fails: {r}");
                assert!(!results[5].is_null(), "{n}: ROLLBACK runs: {r}");
            }
            _ => {
                assert!(errors.iter().all(Value::is_null), "{n}: {r}");
                assert!(!results[4].is_null(), "{n}: COMMIT: {r}");
                assert!(results[5].is_null(), "{n}: no ROLLBACK after a COMMIT: {r}");
            }
        }
    }
    let rows = q.ok("SELECT id / 10, count(*) FROM x_t GROUP BY 1 ORDER BY 1").await;
    let kept: Vec<i64> =
        rows["rows"].as_array().unwrap().iter().map(|r| r[0]["value"].as_str().unwrap().parse().unwrap()).collect();
    let expected: Vec<i64> = (0..48).filter(|n| n % 6 != 0 && n % 6 != 3).collect();
    assert_eq!(kept, expected);
    assert!(rows["rows"].as_array().unwrap().iter().all(|r| r[1]["value"] == "3"), "{rows}");
}

// A statement in autocommit that breaks a deferred foreign key fails, as its
// own commit would, also when it runs in a group with others.
#[tokio::test]
async fn deferred_keys_fail_their_own_statement() {
    let (_s, _c, q) = setup().await;
    q.ok("CREATE TABLE x_parent (id INTEGER PRIMARY KEY)").await;
    q.ok("INSERT INTO x_parent VALUES (1)").await;
    q.ok("CREATE TABLE x_t (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES x_parent(id) DEFERRABLE INITIALLY DEFERRED)")
        .await;
    let q = std::sync::Arc::new(q);
    let tasks: Vec<_> = (0..32)
        .map(|n: i64| {
            let q = q.clone();
            tokio::spawn(async move {
                let parent = if n % 4 == 0 { 999 } else { 1 };
                let r = q.run(&[json!({"sql": format!("INSERT INTO x_t VALUES ({n}, {parent})")})]).await;
                (n, r)
            })
        })
        .collect();
    for t in tasks {
        let (n, r) = t.await.unwrap();
        assert_eq!(r[0]["type"], if n % 4 == 0 { "error" } else { "ok" }, "{n}: {r:?}");
    }
    assert_eq!(q.ok("SELECT count(*) FROM x_t").await["rows"][0][0]["value"], "24");
}
