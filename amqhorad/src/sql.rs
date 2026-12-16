//! SQL at `/sql/<bucket>`, over Hrana (the libSQL HTTP protocol, versions 2
//! and 3, JSON): the app's own tables in the bucket's container, so that a
//! libSQL client can use the file as its database.
//!
//! Each stream has its own connection on the file. A guard (SQLite's
//! authorizer) lets it write only extension tables (`x_…`, `cache_…`),
//! make no triggers, views or temporary objects, attach nothing and change
//! no settings, and read everything but `encryption_keys`. A statement that
//! makes or alters a table runs in a savepoint and is undone if a foreign
//! key of the table breaks R12; tables made this way are registered in
//! `extension_tables`.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use amqhora::rusqlite::{self, Connection, types::ValueRef};
use amqhora::valid_extension_name;
use base64::Engine;
use rusqlite::hooks::{AuthAction, AuthContext, Authorization};
use serde_json::{Value, json};

use crate::access::Who;
use crate::store::{Bucket, Store, StoreError};

pub mod ws;

/// How many idle connections a bucket keeps for requests without a stream.
const POOL: usize = 64;

/// Pragmas a statement may read.
const SAFE_PRAGMAS: &[&str] = &[
    "table_info",
    "table_xinfo",
    "table_list",
    "index_list",
    "index_info",
    "index_xinfo",
    "foreign_key_list",
    "foreign_key_check",
    "user_version",
    "schema_version",
    "page_count",
    "page_size",
    "freelist_count",
    "data_version",
    "compile_options",
    "function_list",
    "module_list",
    "pragma_list",
    "collation_list",
    "database_list",
];

/// What the guard saw while a statement was prepared.
#[derive(Default)]
struct Seen {
    /// Tables made or altered: their foreign keys are checked.
    tables: Vec<String>,
    /// Whether the statement changes the schema's tables.
    ddl: bool,
    /// Why the guard refused, if it did.
    refused: Option<String>,
    /// Whether the stream's key may only read; kept between statements.
    read_only: bool,
}

/// A connection with the guard.
pub struct Guarded {
    conn: Connection,
    /// The bucket's queue for SQL writes, and whether this connection is
    /// first in it until its pipeline ends.
    gate: Arc<Gate>,
    holding: bool,
    seen: Arc<Mutex<Seen>>,
    /// Tables made, and tables dropped or renamed, since the connection was
    /// last in autocommit: registered and unregistered then.
    made: HashSet<String>,
    gone: HashSet<String>,
    /// Whether it runs a group of writes ([`SqlGroup`]): the group's
    /// transaction is SQLite's, and a pipeline's own BEGIN … COMMIT is a
    /// savepoint in it.
    in_group: bool,
    /// Whether that savepoint is open: the pipeline's transaction, as far
    /// as the pipeline can tell.
    job_tx: bool,
}

impl Guarded {
    /// Whether the connection is in autocommit as its pipeline sees it.
    fn autocommit(&self) -> bool {
        if self.in_group { !self.job_tx } else { self.conn.is_autocommit() }
    }
}

/// Whether a table is the app's.
fn extension(name: &str) -> bool {
    name.starts_with("x_") || name.starts_with("cache_")
}

/// The guard's decision.
fn authorize(ctx: AuthContext<'_>, seen: &Mutex<Seen>) -> Authorization {
    use Authorization::{Allow, Deny};
    let mut s = seen.lock().unwrap_or_else(PoisonError::into_inner);
    let read_only = s.read_only;
    let mut refuse = |why: String| {
        s.refused.get_or_insert(why);
        Deny
    };
    // statements of the schema's own triggers, which the library made
    if ctx.accessor.is_some() {
        return Allow;
    }
    let reads = matches!(
        ctx.action,
        AuthAction::Read { .. }
            | AuthAction::Select
            | AuthAction::Recursive
            | AuthAction::Transaction { .. }
            | AuthAction::Savepoint { .. }
            | AuthAction::Function { .. }
            | AuthAction::Pragma { .. }
    );
    if read_only && !reads {
        return refuse("this key may only read".into());
    }
    match ctx.action {
        AuthAction::Read { table_name: "encryption_keys", .. } => refuse("encryption_keys cannot be read".into()),
        AuthAction::Read { .. }
        | AuthAction::Select
        | AuthAction::Recursive
        | AuthAction::Transaction { .. }
        | AuthAction::Savepoint { .. }
        | AuthAction::Analyze { .. }
        | AuthAction::Reindex { .. } => Allow,
        AuthAction::Function { function_name } if function_name.eq_ignore_ascii_case("load_extension") => {
            refuse("extensions cannot be loaded".into())
        }
        AuthAction::Function { .. } => Allow,
        AuthAction::Insert { table_name }
        | AuthAction::Delete { table_name }
        | AuthAction::Update { table_name, .. } => {
            // sqlite_… tables change when the schema does
            if extension(table_name) || table_name.starts_with("sqlite_") {
                Allow
            } else {
                refuse(format!("{table_name} is a core table: change it through the library"))
            }
        }
        AuthAction::CreateTable { table_name } => {
            if valid_extension_name(table_name) {
                drop(refuse);
                s.tables.push(table_name.to_string());
                s.ddl = true;
                Allow
            } else {
                refuse(format!("{table_name}: the app's tables are named x_… or cache_… with a-z, 0-9 and _ (R12)"))
            }
        }
        AuthAction::AlterTable { table_name, .. } => {
            if extension(table_name) {
                drop(refuse);
                s.tables.push(table_name.to_string());
                s.ddl = true;
                Allow
            } else {
                refuse(format!("{table_name} is a core table"))
            }
        }
        AuthAction::CreateVtable { table_name, module_name } => {
            if valid_extension_name(table_name) && module_name.eq_ignore_ascii_case("fts5") {
                drop(refuse);
                s.tables.push(table_name.to_string());
                s.ddl = true;
                Allow
            } else {
                refuse(format!("{table_name}: only fts5 virtual tables named x_… or cache_… (R9)"))
            }
        }
        AuthAction::DropTable { table_name } | AuthAction::DropVtable { table_name, .. } => {
            if extension(table_name) {
                drop(refuse);
                s.ddl = true;
                Allow
            } else {
                refuse(format!("{table_name} is a core table"))
            }
        }
        AuthAction::CreateIndex { table_name, .. } | AuthAction::DropIndex { table_name, .. } => {
            if extension(table_name) { Allow } else { refuse(format!("{table_name} is a core table")) }
        }
        AuthAction::Pragma { pragma_name, pragma_value } => {
            let name = pragma_name.to_ascii_lowercase();
            let reads = pragma_value.is_none() || name.ends_with("_list") || name.ends_with("_info");
            if reads && SAFE_PRAGMAS.contains(&name.as_str()) {
                Allow
            } else {
                refuse(format!("PRAGMA {pragma_name} cannot be used here"))
            }
        }
        _ => refuse("triggers, views, temporary objects and attached databases are not allowed (R12)".into()),
    }
}

impl Guarded {
    /// A new connection with the guard on the bucket's file.
    fn open(b: &Bucket) -> Result<Guarded, String> {
        let mut conn = b.container.open_app_connection().map_err(|e| e.to_string())?;
        crate::store::tune(&mut conn).map_err(|e| e.to_string())?;
        let seen = Arc::new(Mutex::new(Seen::default()));
        let s = seen.clone();
        conn.authorizer(Some(move |ctx: AuthContext<'_>| authorize(ctx, &s))).map_err(|e| e.to_string())?;
        conn.set_prepared_statement_cache_capacity(64);
        Ok(Guarded {
            conn,
            gate: b.sql_gate.clone(),
            holding: false,
            seen,
            made: HashSet::new(),
            gone: HashSet::new(),
            in_group: false,
            job_tx: false,
        })
    }

    /// Lets the next writer go, if this connection was first.
    fn leave(&mut self) {
        if std::mem::take(&mut self.holding) {
            self.gate.leave();
        }
    }

    fn seen(&self) -> std::sync::MutexGuard<'_, Seen> {
        self.seen.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Drop for Guarded {
    fn drop(&mut self) {
        self.leave();
    }
}

/// A queue for the SQL writes of one bucket. Writers on separate
/// connections otherwise meet in SQLite's busy handler, which polls: the
/// unlucky ones waited far longer than the lock was held, and many writers
/// polling took CPU from the one writing. A connection that is about to
/// write, or to begin a transaction, while it holds no lock waits here
/// first; its pipeline ends its turn. A transaction left open across
/// pipelines holds no turn, and the next pipeline of its stream does not
/// queue (it may hold SQLite's lock that the first in the queue waits for).
#[derive(Default)]
pub struct Gate {
    busy: Mutex<bool>,
    freed: std::sync::Condvar,
}

impl Gate {
    /// Waits for the turn, up to 5 s; whether it got it (else the busy
    /// handler decides).
    fn enter(&self) -> bool {
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut busy = self.busy.lock().unwrap_or_else(PoisonError::into_inner);
        while *busy {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            busy = self.freed.wait_timeout(busy, left).unwrap_or_else(PoisonError::into_inner).0;
        }
        *busy = true;
        true
    }

    fn leave(&self) {
        *self.busy.lock().unwrap_or_else(PoisonError::into_inner) = false;
        self.freed.notify_one();
    }
}

/// Group commit for SQL writes: pipelines that only write in autocommit
/// (`INSERT`, `UPDATE`, `DELETE`, `REPLACE`; no transaction of their own)
/// wait here, and one of them runs all that wait on its connection in one
/// transaction, so that they share one commit and one sync of the disk.
/// Every pipeline gets its own results, as if it had run alone: a statement
/// that fails is undone alone, as in autocommit. Each returns only after the
/// commit; if the commit fails, so does every pipeline of the group.
#[derive(Default)]
pub struct SqlGroup {
    queue: Mutex<Vec<Arc<Job>>>,
    /// Held by the pipeline that runs a group.
    lead: Mutex<()>,
}

/// A pipeline waiting in a [`SqlGroup`].
struct Job {
    requests: Vec<Value>,
    /// The stream's stored SQL, before and after.
    sqls: Mutex<HashMap<i64, String>>,
    /// The results of its requests, or why the group failed.
    done: Mutex<Option<Result<Vec<Value>, String>>>,
}

/// The first word of `sql`, in capitals.
fn first_word(sql: &str) -> String {
    sql.trim_start().chars().take_while(|c| c.is_ascii_alphabetic()).collect::<String>().to_ascii_uppercase()
}

/// A statement that begins, commits or rolls back a transaction.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Tx {
    Begin,
    Commit,
    Rollback,
}

/// Which of [`Tx`] `sql` is, if it is one plainly: `BEGIN [DEFERRED |
/// IMMEDIATE | EXCLUSIVE] [TRANSACTION]`, `COMMIT` or `END [TRANSACTION]`,
/// `ROLLBACK [TRANSACTION]` (not `ROLLBACK TO`), with or without a `;`.
fn tx_word(sql: &str) -> Option<Tx> {
    let words: Vec<String> =
        sql.trim().trim_end_matches(';').split_whitespace().map(|w| w.to_ascii_uppercase()).collect();
    let words: Vec<&str> = words.iter().map(String::as_str).collect();
    let words = match words.split_last() {
        Some((&"TRANSACTION", rest)) if !rest.is_empty() => rest,
        _ => &words[..],
    };
    match words {
        ["BEGIN"] | ["BEGIN", "DEFERRED" | "IMMEDIATE" | "EXCLUSIVE"] => Some(Tx::Begin),
        ["COMMIT"] | ["END"] => Some(Tx::Commit),
        ["ROLLBACK"] => Some(Tx::Rollback),
        _ => None,
    }
}

/// Whether a pipeline can run in a group: it only writes rows, and asks
/// nothing about the connection's state, in autocommit or in transactions
/// that end in the batch that begins them (as libSQL clients send a write
/// transaction: BEGIN first, then writes and COMMIT, and last a ROLLBACK
/// unless in autocommit). Statements are judged by their first word; one
/// that is not plainly a write runs alone.
fn groupable(requests: &[Value], sqls: &HashMap<i64, String>) -> bool {
    let mut sqls = sqls.clone();
    let mut writes = 0;
    let sql_of = |stmt: &Value, sqls: &HashMap<i64, String>| match (stmt["sql"].as_str(), stmt["sql_id"].as_i64()) {
        (Some(s), _) => Some(s.to_string()),
        (None, Some(id)) => sqls.get(&id).cloned(),
        _ => None,
    };
    let writes_rows = |sql: &str| matches!(first_word(sql).as_str(), "INSERT" | "UPDATE" | "DELETE" | "REPLACE");
    let rollback_unless_done = json!({"type": "not", "cond": {"type": "is_autocommit"}});
    for req in requests {
        match req["type"].as_str() {
            Some("execute") if sql_of(&req["stmt"], &sqls).is_some_and(|s| writes_rows(&s)) => writes += 1,
            Some("batch") => {
                let steps = req["batch"]["steps"].as_array().map(Vec::as_slice).unwrap_or_default();
                let Some(first) = steps.first() else { return false };
                let txn = sql_of(&first["stmt"], &sqls).and_then(|s| tx_word(&s)) == Some(Tx::Begin);
                let last = steps.len() - 1;
                for (i, step) in steps.iter().enumerate() {
                    let Some(sql) = sql_of(&step["stmt"], &sqls) else { return false };
                    let asks = step["condition"].to_string().contains("is_autocommit");
                    let fine = match (txn, tx_word(&sql)) {
                        (true, Some(Tx::Begin)) => i == 0 && step["condition"].is_null(),
                        (true, Some(Tx::Commit)) => i > 0 && i < last && !asks,
                        (true, Some(Tx::Rollback)) => i == last && step["condition"] == rollback_unless_done,
                        (_, None) => writes_rows(&sql) && !asks,
                        (false, Some(_)) => false,
                    };
                    if !fine {
                        return false;
                    }
                }
                if txn && sql_of(&steps[last]["stmt"], &sqls).and_then(|s| tx_word(&s)) != Some(Tx::Rollback) {
                    return false;
                }
                writes += 1;
            }
            Some("store_sql") => {
                if let Some(id) = req["sql_id"].as_i64() {
                    sqls.insert(id, req["sql"].as_str().unwrap_or("").to_string());
                }
            }
            Some("close_sql") => {
                if let Some(id) = req["sql_id"].as_i64() {
                    sqls.remove(&id);
                }
            }
            Some("close") => {}
            _ => return false,
        }
    }
    writes > 0
}

/// Whether `sql` begins a transaction or a savepoint (which reads nothing
/// and writes nothing yet, but then holds the connection's lock).
fn begins(sql: &str) -> bool {
    let word: String = sql.trim_start().chars().take_while(|c| c.is_ascii_alphabetic()).collect();
    word.eq_ignore_ascii_case("begin") || word.eq_ignore_ascii_case("savepoint")
}

/// An error of a statement, as Hrana sends it.
fn error(message: impl Into<String>, code: &str) -> Value {
    json!({ "message": message.into(), "code": code })
}

/// A failed statement; the guard's reason if it refused.
fn sql_error(g: &Guarded, e: rusqlite::Error) -> Value {
    if let Some(why) = g.seen().refused.take() {
        return error(format!("not authorized: {why}"), "SQLITE_AUTH");
    }
    let code = match &e {
        rusqlite::Error::SqliteFailure(f, _) => format!("SQLITE_{:?}", f.code).to_uppercase(),
        _ => "SQLITE_ERROR".to_string(),
    };
    error(e.to_string(), &code)
}

/// A Hrana value as SQLite's.
fn to_sql(v: &Value) -> Result<rusqlite::types::Value, String> {
    use rusqlite::types::Value as V;
    let bad = || format!("not a Hrana value: {v}");
    Ok(match v["type"].as_str().ok_or_else(bad)? {
        "null" => V::Null,
        "integer" => match &v["value"] {
            Value::String(s) => V::Integer(s.parse().map_err(|_| bad())?),
            Value::Number(n) => V::Integer(n.as_i64().ok_or_else(bad)?),
            _ => return Err(bad()),
        },
        "float" => V::Real(v["value"].as_f64().ok_or_else(bad)?),
        "text" => V::Text(v["value"].as_str().ok_or_else(bad)?.to_string()),
        "blob" => V::Blob(
            base64::engine::general_purpose::STANDARD.decode(v["base64"].as_str().unwrap_or("")).map_err(|_| bad())?,
        ),
        _ => return Err(bad()),
    })
}

/// A value of SQLite as Hrana's.
fn from_sql(v: ValueRef<'_>) -> Value {
    match v {
        ValueRef::Null => json!({"type": "null"}),
        ValueRef::Integer(i) => json!({"type": "integer", "value": i.to_string()}),
        ValueRef::Real(f) => json!({"type": "float", "value": f}),
        ValueRef::Text(t) => json!({"type": "text", "value": String::from_utf8_lossy(t)}),
        ValueRef::Blob(b) => json!({"type": "blob", "base64": base64::engine::general_purpose::STANDARD.encode(b)}),
    }
}

/// Why a table's foreign keys break R12, if they do: one to a core table
/// must be to its primary key and cascade on delete.
fn r12(conn: &Connection, table: &str) -> rusqlite::Result<Option<String>> {
    let mut keys: Vec<(i64, i64, String, String, Option<String>, String)> = Vec::new();
    let mut stmt =
        conn.prepare("SELECT id, seq, \"table\", \"from\", \"to\", on_delete FROM pragma_foreign_key_list(?)")?;
    for row in stmt.query_map([table], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)))? {
        keys.push(row?);
    }
    let mut by_id: HashMap<i64, Vec<_>> = HashMap::new();
    for k in keys {
        by_id.entry(k.0).or_default().push(k);
    }
    for (_, mut cols) in by_id {
        cols.sort_by_key(|c| c.1);
        let parent = cols[0].2.clone();
        if extension(&parent) {
            continue;
        }
        let from: Vec<&str> = cols.iter().map(|c| c.3.as_str()).collect();
        let why = || {
            format!(
                "{table}: the foreign key ({}) to {parent} breaks R12: a foreign key to a core table must be to its primary key with ON DELETE CASCADE",
                from.join(", ")
            )
        };
        if cols.iter().any(|c| !c.5.eq_ignore_ascii_case("CASCADE")) {
            return Ok(Some(why()));
        }
        let mut pk: Vec<(i64, String)> = Vec::new();
        let mut info = conn.prepare("SELECT pk, name FROM pragma_table_info(?) WHERE pk > 0")?;
        for row in info.query_map([&parent], |r| Ok((r.get(0)?, r.get(1)?)))? {
            pk.push(row?);
        }
        pk.sort();
        let to_pk = cols.len() == pk.len()
            && cols.iter().zip(&pk).all(|(c, p)| c.4.as_deref().is_none_or(|t| t.eq_ignore_ascii_case(&p.1)));
        if !to_pk {
            return Ok(Some(why()));
        }
    }
    Ok(None)
}

/// The names of the tables in the file.
fn table_names(conn: &Connection) -> rusqlite::Result<HashSet<String>> {
    let mut stmt = conn.prepare("SELECT name FROM sqlite_schema WHERE type = 'table'")?;
    let mut names = HashSet::new();
    for name in stmt.query_map([], |r| r.get(0))? {
        names.insert(name?);
    }
    Ok(names)
}

/// Checks what a statement did to the tables: every new table (a renamed
/// one too) has a name the register accepts, and the foreign keys of new
/// and altered tables keep R12. The tables made and the tables gone.
fn schema_change(
    conn: &Connection,
    before: &HashSet<String>,
    altered: &[String],
) -> Result<(Vec<String>, Vec<String>), Value> {
    let after = table_names(conn).map_err(|e| error(e.to_string(), "SQLITE_ERROR"))?;
    let made: Vec<String> = after.difference(before).cloned().collect();
    let gone: Vec<String> = before.difference(&after).cloned().collect();
    if let Some(bad) = made.iter().find(|t| !valid_extension_name(t)) {
        return Err(error(
            format!("not authorized: {bad}: the app's tables are named x_… or cache_… with a-z, 0-9 and _ (R12)"),
            "SQLITE_AUTH",
        ));
    }
    for t in made.iter().chain(altered).filter(|t| after.contains(*t)) {
        if let Some(why) = r12(conn, t).map_err(|e| error(e.to_string(), "SQLITE_ERROR"))? {
            return Err(error(why, "SQLITE_CONSTRAINT"));
        }
    }
    Ok((made, gone))
}

/// Runs one statement: its result, or an error.
fn execute(g: &mut Guarded, stmt: &Value, sqls: &HashMap<i64, String>) -> Result<Value, Value> {
    let sql = statement_sql(stmt, sqls)?;
    if g.in_group {
        return execute_in_group(g, &sql, stmt);
    }
    run(g, &sql, &stmt["args"], &stmt["named_args"], stmt["want_rows"].as_bool().unwrap_or(true))
}

/// How many deferred foreign key violations the connection's transaction
/// holds: SQLite fails a COMMIT while there are any.
fn deferred_violations(conn: &Connection) -> i32 {
    let (mut now, mut highest) = (0, 0);
    // SAFETY: the handle is the open connection's, and the call only reads
    // a counter of it.
    unsafe {
        rusqlite::ffi::sqlite3_db_status(
            conn.handle(),
            rusqlite::ffi::SQLITE_DBSTATUS_DEFERRED_FKS,
            &mut now,
            &mut highest,
            0,
        );
    }
    now
}

/// The error of a COMMIT that deferred foreign keys refuse, as SQLite gives
/// it.
fn deferred_failed(g: &Guarded) -> Value {
    let e = rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CONSTRAINT_FOREIGNKEY),
        Some("FOREIGN KEY constraint failed".into()),
    );
    sql_error(g, e)
}

/// The result of a statement that changes no rows and returns none.
fn empty_result() -> Value {
    json!({"cols": [], "rows": [], "affected_row_count": 0, "last_insert_rowid": null, "rows_read": 0, "rows_written": 0})
}

/// Runs a statement of a pipeline in a group as it would run alone. The
/// pipeline's BEGIN, COMMIT and ROLLBACK open, release and roll back a
/// savepoint, and COMMIT fails as SQLite's would if deferred foreign keys
/// are broken. A statement in autocommit runs in a savepoint of its own, so
/// that a deferred violation undoes it alone, as its own commit would.
fn execute_in_group(g: &mut Guarded, sql: &str, stmt: &Value) -> Result<Value, Value> {
    let batch = |g: &Guarded, sql: &str| g.conn.execute_batch(sql).map_err(|e| sql_error(g, e));
    match tx_word(sql) {
        Some(Tx::Begin) if g.job_tx => Err(error("cannot start a transaction within a transaction", "SQLITE_ERROR")),
        Some(Tx::Begin) => {
            batch(g, "SAVEPOINT amqhorad_job")?;
            g.job_tx = true;
            Ok(empty_result())
        }
        Some(Tx::Commit) if !g.job_tx => Err(error("cannot commit - no transaction is active", "SQLITE_ERROR")),
        Some(Tx::Commit) => {
            if deferred_violations(&g.conn) > 0 {
                // the transaction stays open, as after SQLite's failed COMMIT
                return Err(deferred_failed(g));
            }
            batch(g, "RELEASE amqhorad_job")?;
            g.job_tx = false;
            Ok(empty_result())
        }
        Some(Tx::Rollback) if !g.job_tx => Err(error("cannot rollback - no transaction is active", "SQLITE_ERROR")),
        Some(Tx::Rollback) => {
            batch(g, "ROLLBACK TO amqhorad_job; RELEASE amqhorad_job")?;
            g.job_tx = false;
            Ok(empty_result())
        }
        None if g.job_tx => {
            run(g, sql, &stmt["args"], &stmt["named_args"], stmt["want_rows"].as_bool().unwrap_or(true))
        }
        None => {
            batch(g, "SAVEPOINT amqhorad_stmt")?;
            let mut r = run(g, sql, &stmt["args"], &stmt["named_args"], stmt["want_rows"].as_bool().unwrap_or(true));
            if r.is_ok() && deferred_violations(&g.conn) > 0 {
                r = Err(deferred_failed(g));
            }
            let end =
                if r.is_ok() { "RELEASE amqhorad_stmt" } else { "ROLLBACK TO amqhorad_stmt; RELEASE amqhorad_stmt" };
            batch(g, end)?;
            r
        }
    }
}

/// The SQL a statement names: its own, or stored under its `sql_id`.
fn statement_sql(stmt: &Value, sqls: &HashMap<i64, String>) -> Result<String, Value> {
    match (stmt["sql"].as_str(), stmt["sql_id"].as_i64()) {
        (Some(s), _) => Ok(s.to_string()),
        (None, Some(id)) => {
            sqls.get(&id).cloned().ok_or_else(|| error(format!("no stored SQL {id}"), "SQL_NO_STATEMENT"))
        }
        _ => Err(error("a statement needs sql or sql_id", "SQL_NO_STATEMENT")),
    }
}

/// What a statement takes and gives, without running it: its parameters,
/// its columns with their declared types, and whether it is an `EXPLAIN` and
/// only reads. The guard decides at preparing, so it refuses here what it
/// would refuse to run.
fn describe(g: &mut Guarded, sql: &str) -> Result<Value, Value> {
    let read_only = g.seen().read_only;
    *g.seen() = Seen { read_only, ..Seen::default() };
    let st = match g.conn.prepare(sql) {
        Ok(st) => st,
        Err(e) => return Err(sql_error(g, e)),
    };
    g.seen().tables.clear();
    let params: Vec<Value> = (1..=st.parameter_count()).map(|i| json!({ "name": st.parameter_name(i) })).collect();
    let cols: Vec<Value> = st.columns().map(|c| json!({"name": c.name(), "decltype": c.decl_type()})).collect();
    Ok(json!({
        "params": params,
        "cols": cols,
        "is_explain": st.is_explain() != 0,
        "is_readonly": st.readonly(),
    }))
}

/// Prepares, binds and runs `sql`, in a savepoint if it makes or alters a
/// table: its result, rows included.
fn run(g: &mut Guarded, sql: &str, args: &Value, named: &Value, want_rows: bool) -> Result<Value, Value> {
    let mut rows = Vec::new();
    let mut result = run_into(g, sql, args, named, want_rows, &mut |e| {
        if let Emit::Row(r) = e {
            rows.push(r);
        }
        true
    })?;
    result["rows"] = Value::Array(rows);
    Ok(result)
}

/// What [`run_into`] hands on while a statement runs.
enum Emit<'a> {
    /// Its columns, before the first row.
    Cols(&'a [Value]),
    Row(Value),
}

/// The client went away while a cursor sent rows.
fn cursor_closed() -> Value {
    error("the cursor was closed before its rows were read", "CURSOR_CLOSED")
}

/// Runs `sql` as [`run`] does, but hands its columns and each row to `emit`
/// as they come; `emit` returns `false` to stop. The result has no rows.
fn run_into(
    g: &mut Guarded,
    sql: &str,
    args: &Value,
    named: &Value,
    want_rows: bool,
    emit: &mut dyn FnMut(Emit<'_>) -> bool,
) -> Result<Value, Value> {
    let read_only = g.seen().read_only;
    *g.seen() = Seen { read_only, ..Seen::default() };
    let prepared = g.conn.prepare_cached(sql);
    let mut st = match prepared {
        Ok(st) => st,
        Err(e) => {
            let refused = g.seen().refused.take();
            return Err(match refused {
                Some(why) => error(format!("not authorized: {why}"), "SQLITE_AUTH"),
                None => {
                    let code = match &e {
                        rusqlite::Error::SqliteFailure(f, _) => format!("SQLITE_{:?}", f.code).to_uppercase(),
                        _ => "SQLITE_ERROR".into(),
                    };
                    error(e.to_string(), &code)
                }
            });
        }
    };
    let (tables, ddl) = {
        let mut seen = g.seen();
        (std::mem::take(&mut seen.tables), seen.ddl)
    };
    for (i, a) in args.as_array().into_iter().flatten().enumerate() {
        let v = to_sql(a).map_err(|m| error(m, "ARGS_INVALID"))?;
        st.raw_bind_parameter(i + 1, v).map_err(|e| error(e.to_string(), "ARGS_INVALID"))?;
    }
    for a in named.as_array().into_iter().flatten() {
        let name = a["name"].as_str().unwrap_or("");
        let v = to_sql(&a["value"]).map_err(|m| error(m, "ARGS_INVALID"))?;
        let index = [name.to_string(), format!(":{name}"), format!("@{name}"), format!("${name}")]
            .iter()
            .find_map(|n| st.parameter_index(n).ok().flatten())
            .ok_or_else(|| error(format!("no parameter {name}"), "ARGS_INVALID"))?;
        st.raw_bind_parameter(index, v).map_err(|e| error(e.to_string(), "ARGS_INVALID"))?;
    }
    let cols: Vec<Value> = st.columns().map(|c| json!({"name": c.name(), "decltype": c.decl_type()})).collect();
    if !emit(Emit::Cols(&cols)) {
        return Err(cursor_closed());
    }
    let readonly = st.readonly();
    if !g.holding && g.conn.is_autocommit() && (!readonly || begins(sql)) {
        g.holding = g.gate.enter();
    }
    // the statement and the savepoint share the connection
    let conn = &g.conn;
    let mut before = HashSet::new();
    if ddl {
        conn.execute_batch("SAVEPOINT amqhorad_ddl").map_err(|e| error(e.to_string(), "SQLITE_ERROR"))?;
        before = table_names(conn).map_err(|e| error(e.to_string(), "SQLITE_ERROR"))?;
    }
    let mut gone_away = false;
    let stepped = (|| -> rusqlite::Result<()> {
        let mut q = st.raw_query();
        while let Some(row) = q.next()? {
            if want_rows
                && !emit(Emit::Row(Value::Array((0..cols.len()).map(|i| from_sql(row.get_ref_unwrap(i))).collect())))
            {
                gone_away = true;
                break;
            }
        }
        Ok(())
    })();
    drop(st);
    if stepped.is_err() || gone_away {
        if ddl {
            let _ = conn.execute_batch("ROLLBACK TO amqhorad_ddl; RELEASE amqhorad_ddl");
        }
        return Err(match stepped {
            Err(e) => sql_error(g, e),
            Ok(()) => cursor_closed(),
        });
    }
    let mut changed = (Vec::new(), Vec::new());
    if ddl {
        match schema_change(conn, &before, &tables) {
            Ok(c) => changed = c,
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK TO amqhorad_ddl; RELEASE amqhorad_ddl");
                return Err(e);
            }
        }
        conn.execute_batch("RELEASE amqhorad_ddl").map_err(|e| error(e.to_string(), "SQLITE_ERROR"))?;
    }
    let affected = if readonly { 0 } else { conn.changes() };
    let rowid = (affected > 0).then(|| conn.last_insert_rowid().to_string());
    let (made, gone) = changed;
    for t in &gone {
        g.made.remove(t);
    }
    g.gone.extend(gone);
    g.made.extend(made);
    Ok(json!({
        "cols": cols,
        "affected_row_count": affected,
        "last_insert_rowid": rowid,
        "rows_read": 0,
        "rows_written": affected,
    }))
}

/// Whether `sql` ends with a complete statement (`sqlite3_complete`).
fn complete(sql: &str) -> bool {
    let Ok(c) = std::ffi::CString::new(sql) else { return false };
    // SAFETY: `c` is a valid NUL-terminated string for the call.
    unsafe { rusqlite::ffi::sqlite3_complete(c.as_ptr()) != 0 }
}

/// Runs a sequence of statements, each as `run` does; stops at the first
/// error.
fn sequence(g: &mut Guarded, sql: &str) -> Result<(), Value> {
    let mut rest = sql.trim();
    while !rest.is_empty() {
        // split at the end of one complete statement
        let mut end = rest.len();
        for (i, c) in rest.char_indices() {
            if c == ';' && complete(&rest[..=i]) {
                end = i + 1;
                break;
            }
        }
        let one = rest[..end].trim().trim_end_matches(';').trim();
        if !one.is_empty() {
            run(g, one, &Value::Null, &Value::Null, false)?;
        }
        rest = rest[end..].trim();
    }
    Ok(())
}

/// Whether a batch condition holds.
fn holds(cond: &Value, results: &[Option<bool>], autocommit: bool) -> bool {
    let step = |c: &Value| c["step"].as_u64().and_then(|i| results.get(i as usize).copied().flatten());
    match cond["type"].as_str() {
        Some("ok") => step(cond) == Some(true),
        Some("error") => step(cond) == Some(false),
        Some("not") => !holds(&cond["cond"], results, autocommit),
        Some("and") => cond["conds"].as_array().into_iter().flatten().all(|c| holds(c, results, autocommit)),
        Some("or") => cond["conds"].as_array().into_iter().flatten().any(|c| holds(c, results, autocommit)),
        Some("is_autocommit") => autocommit,
        _ => false,
    }
}

/// A batch on its stream, run by [`Cursor::run`].
pub struct Cursor {
    bucket: Arc<Bucket>,
    stream: Stream,
    steps: Vec<Value>,
}

impl Cursor {
    /// Runs the batch and hands each line of the answer to `send`: the
    /// baton first, then for each step that runs its columns, its rows and
    /// its end or its error. `send` returns `false` when the client has gone;
    /// the cursor then stops, and its stream ends as an idle one does.
    pub fn run(self, sql: &SqlService, send: &mut dyn FnMut(Value) -> bool) {
        let Cursor { bucket, mut stream, steps } = self;
        let baton = uuid::Uuid::new_v4().simple().to_string();
        if send(json!({"baton": baton, "base_url": null})) {
            run_steps(&mut stream, &steps, send);
        }
        sql.keep(&bucket, stream, Some(baton));
    }
}

/// Runs the steps of a batch on `stream` and hands each entry of a cursor to
/// `send`: for each step that runs its columns, its rows and its end, or its
/// error; skipped steps send nothing. Stops when `send` returns `false`.
fn run_steps(stream: &mut Stream, steps: &[Value], send: &mut dyn FnMut(Value) -> bool) {
    let mut open = true;
    let mut done: Vec<Option<bool>> = Vec::new();
    for (i, step) in steps.iter().enumerate() {
        if !open {
            break;
        }
        let cond = &step["condition"];
        if !cond.is_null() && !holds(cond, &done, stream.conn.autocommit()) {
            done.push(None);
            continue;
        }
        let ran = statement_sql(&step["stmt"], &stream.sqls).and_then(|text| {
            let stmt = &step["stmt"];
            let want_rows = stmt["want_rows"].as_bool().unwrap_or(true);
            run_into(&mut stream.conn, &text, &stmt["args"], &stmt["named_args"], want_rows, &mut |e| {
                open = open
                    && match e {
                        Emit::Cols(cols) => send(json!({"type": "step_begin", "step": i, "cols": cols})),
                        Emit::Row(row) => send(json!({"type": "row", "row": row})),
                    };
                open
            })
        });
        match ran {
            Ok(r) => {
                done.push(Some(true));
                open = open
                    && send(json!({
                        "type": "step_end",
                        "affected_row_count": r["affected_row_count"],
                        "last_insert_rowid": r["last_insert_rowid"],
                    }));
            }
            Err(e) => {
                done.push(Some(false));
                open = open && send(json!({"type": "step_error", "step": i, "error": e}));
            }
        }
    }
}

/// One stream: a connection, its stored SQL, and when it was last used.
struct Stream {
    // before the bucket: the connection that closes last switches the file
    // back from WAL (R6)
    conn: Guarded,
    /// The access key of the account that began it; only it may go on.
    owner: Option<String>,
    bucket: Arc<Bucket>,
    sqls: HashMap<i64, String>,
    used: Instant,
}

/// The SQL endpoint.
pub struct SqlService {
    store: Arc<Store>,
    streams: Mutex<HashMap<String, Stream>>,
    timeout: Duration,
}

/// How a pipeline ended.
pub enum Outcome {
    /// The response body.
    Ok(Value),
    /// The HTTP status and message of a request that failed as a whole.
    Failed(u16, String),
}

impl SqlService {
    pub fn new(store: Arc<Store>, timeout: Duration) -> Arc<SqlService> {
        Arc::new(SqlService { store, streams: Mutex::new(HashMap::new()), timeout })
    }

    /// Ends the streams idle for longer than the timeout: their open
    /// transactions roll back when their connections close.
    pub fn sweep(&self) {
        let mut streams = self.streams.lock().unwrap_or_else(PoisonError::into_inner);
        streams.retain(|_, s| s.used.elapsed() < self.timeout);
    }

    /// How often to sweep.
    pub fn sweep_every(&self) -> Duration {
        (self.timeout / 3).max(Duration::from_millis(50))
    }

    /// The stream a request goes on: the one its baton names, or a new one
    /// on the bucket `name`. Fails with an HTTP status and a message.
    fn stream(&self, name: &str, baton: &Value, who: &Who) -> Result<(Arc<Bucket>, Stream), (u16, String)> {
        let owner = match who {
            Who::Anyone => None,
            Who::Account(a) => Some(a.access_key.clone()),
        };
        let bucket = match self.store.get(name) {
            Ok(b) => b,
            Err(StoreError::NoSuchBucket) => return Err((404, format!("no bucket {name}"))),
            Err(e) => return Err((500, format!("{e:?}"))),
        };
        let stream = match baton.as_str() {
            Some(baton) => {
                let found = self.streams.lock().unwrap_or_else(PoisonError::into_inner).remove(baton);
                match found {
                    Some(s)
                        if s.used.elapsed() < self.timeout && Arc::ptr_eq(&s.bucket, &bucket) && s.owner == owner =>
                    {
                        s
                    }
                    _ => return Err((400, "the stream has ended, or the baton is not one of this server".into())),
                }
            }
            None => {
                let pooled = bucket.sql_pool.lock().unwrap_or_else(PoisonError::into_inner).pop();
                let conn = match pooled {
                    Some(c) => c,
                    None => Guarded::open(&bucket).map_err(|e| (500, e))?,
                };
                Stream { bucket: bucket.clone(), conn, owner, sqls: HashMap::new(), used: Instant::now() }
            }
        };
        stream.conn.seen().read_only = who.read_only();
        Ok((bucket, stream))
    }

    /// Begins a cursor (Hrana 3) on the bucket `name` (blocking): the batch
    /// of `body` on its stream, to run with [`Cursor::run`].
    pub fn cursor(&self, name: &str, body: &[u8], who: &Who) -> Result<Cursor, (u16, String)> {
        let Ok(body) = serde_json::from_slice::<Value>(body) else {
            return Err((400, "the body is not a JSON cursor request".into()));
        };
        let steps = body["batch"]["steps"].as_array().cloned().unwrap_or_default();
        let (bucket, stream) = self.stream(name, &body["baton"], who)?;
        Ok(Cursor { bucket, stream, steps })
    }

    /// Runs a pipeline on the bucket `name` (blocking).
    pub fn pipeline(&self, name: &str, body: &[u8], who: &Who) -> Outcome {
        let Ok(body) = serde_json::from_slice::<Value>(body) else {
            return Outcome::Failed(400, "the body is not a JSON pipeline".into());
        };
        let (bucket, mut stream) = match self.stream(name, &body["baton"], who) {
            Ok(s) => s,
            Err((status, message)) => return Outcome::Failed(status, message),
        };
        let requests = body["requests"].as_array().map(Vec::as_slice).unwrap_or_default();
        if !who.read_only() && stream.conn.conn.is_autocommit() && groupable(requests, &stream.sqls) {
            let sqls = std::mem::take(&mut stream.sqls);
            let (results, sqls) = match self.grouped(&bucket, requests.to_vec(), sqls) {
                Ok(r) => r,
                Err(e) => return Outcome::Failed(500, e),
            };
            stream.sqls = sqls;
            let closed = requests.iter().any(|r| r["type"] == "close");
            return self.finish(&bucket, stream, results, closed);
        }
        let mut results = Vec::new();
        let mut closed = false;
        for req in requests {
            if closed {
                results.push(json!({"type": "error", "error": error("the stream is closed", "STREAM_CLOSED")}));
                continue;
            }
            let r = self.request(&mut stream, req, &mut closed);
            results.push(match r {
                Ok(response) => json!({"type": "ok", "response": response}),
                Err(e) => json!({"type": "error", "error": e}),
            });
        }
        self.finish(&bucket, stream, results, closed)
    }

    /// Ends a pipeline: registers the tables its stream made, lets the
    /// next writer go, and keeps the stream for its baton or ends it.
    fn finish(&self, bucket: &Arc<Bucket>, stream: Stream, results: Vec<Value>, closed: bool) -> Outcome {
        let baton = (!closed).then(|| uuid::Uuid::new_v4().simple().to_string());
        let baton = self.keep(bucket, stream, baton);
        Outcome::Ok(json!({"baton": baton, "base_url": null, "results": results}))
    }

    /// Registers the tables the stream made and lets the next writer go;
    /// then keeps the stream under `baton`, or with none ends it.
    fn keep(&self, bucket: &Arc<Bucket>, mut stream: Stream, baton: Option<String>) -> Value {
        self.register(&mut stream);
        stream.conn.leave();
        let Some(baton) = baton else {
            let Stream { conn, .. } = stream;
            if !conn.conn.is_autocommit() {
                let _ = conn.conn.execute_batch("ROLLBACK");
            }
            let mut pool = bucket.sql_pool.lock().unwrap_or_else(PoisonError::into_inner);
            if pool.len() < POOL && conn.conn.is_autocommit() {
                pool.push(conn);
            }
            return Value::Null;
        };
        stream.used = Instant::now();
        self.streams.lock().unwrap_or_else(PoisonError::into_inner).insert(baton.clone(), stream);
        Value::String(baton)
    }

    /// Runs a write pipeline in a group (see [`SqlGroup`]): its results,
    /// and the stream's stored SQL after it.
    fn grouped(
        &self,
        bucket: &Arc<Bucket>,
        requests: Vec<Value>,
        sqls: HashMap<i64, String>,
    ) -> Result<(Vec<Value>, HashMap<i64, String>), String> {
        let job = Arc::new(Job { requests, sqls: Mutex::new(sqls), done: Mutex::new(None) });
        let group = &bucket.sql_group;
        group.queue.lock().unwrap_or_else(PoisonError::into_inner).push(job.clone());
        loop {
            let take = || job.done.lock().unwrap_or_else(PoisonError::into_inner).take();
            if let Some(r) = take() {
                let sqls = std::mem::take(&mut *job.sqls.lock().unwrap_or_else(PoisonError::into_inner));
                return r.map(|results| (results, sqls));
            }
            // whoever runs a group takes every pipeline that waits then,
            // this one's too: those that come meanwhile form the next
            let _lead = group.lead.lock().unwrap_or_else(PoisonError::into_inner);
            if job.done.lock().unwrap_or_else(PoisonError::into_inner).is_some() {
                continue;
            }
            let jobs = std::mem::take(&mut *group.queue.lock().unwrap_or_else(PoisonError::into_inner));
            self.run_group(bucket, &jobs);
        }
    }

    /// Runs `jobs` in one transaction on one connection and sets their
    /// results.
    fn run_group(&self, bucket: &Arc<Bucket>, jobs: &[Arc<Job>]) {
        let fail_all = |jobs: &[Arc<Job>], why: &str| {
            for j in jobs {
                *j.done.lock().unwrap_or_else(PoisonError::into_inner) = Some(Err(why.to_string()));
            }
        };
        let pooled = bucket.sql_pool.lock().unwrap_or_else(PoisonError::into_inner).pop();
        let mut conn = match pooled.map_or_else(|| Guarded::open(bucket), Ok) {
            Ok(c) => c,
            Err(e) => return fail_all(jobs, &e),
        };
        conn.holding = conn.gate.enter();
        conn.seen().read_only = false;
        conn.in_group = true;
        let mut stream =
            Stream { conn, bucket: bucket.clone(), owner: None, sqls: HashMap::new(), used: Instant::now() };
        // the jobs since the transaction began, and their results
        let mut pending: Vec<(&Arc<Job>, Vec<Value>)> = Vec::new();
        let mut begun = false;
        for job in jobs {
            if !begun {
                if let Err(e) = stream.conn.conn.execute_batch("BEGIN IMMEDIATE") {
                    fail_all(std::slice::from_ref(job), &e.to_string());
                    continue;
                }
                begun = true;
            }
            stream.sqls = std::mem::take(&mut *job.sqls.lock().unwrap_or_else(PoisonError::into_inner));
            let mut results = Vec::new();
            let mut closed = false;
            for req in &job.requests {
                let r = if closed {
                    Err(error("the stream is closed", "STREAM_CLOSED"))
                } else {
                    self.request(&mut stream, req, &mut closed)
                };
                results.push(match r {
                    Ok(response) => json!({"type": "ok", "response": response}),
                    Err(e) => json!({"type": "error", "error": e}),
                });
            }
            *job.sqls.lock().unwrap_or_else(PoisonError::into_inner) = std::mem::take(&mut stream.sqls);
            if stream.conn.job_tx {
                // the shape groupable lets in always ends its transaction; a
                // savepoint left open would take the next job's writes
                let _ = stream.conn.conn.execute_batch("ROLLBACK TO amqhorad_job; RELEASE amqhorad_job");
                stream.conn.job_tx = false;
            }
            pending.push((job, results));
            if stream.conn.conn.is_autocommit() {
                // an error that rolls back the whole transaction (a full
                // disk, an I/O error) took the others' writes with it
                let gone: Vec<Arc<Job>> = pending.drain(..).map(|(j, _)| j.clone()).collect();
                fail_all(&gone, "the transaction of a group of writes was rolled back");
                begun = false;
            }
        }
        if begun {
            match stream.conn.conn.execute_batch("COMMIT") {
                Ok(()) => {
                    for (job, results) in pending {
                        *job.done.lock().unwrap_or_else(PoisonError::into_inner) = Some(Ok(results));
                    }
                }
                Err(e) => {
                    if !stream.conn.conn.is_autocommit() {
                        let _ = stream.conn.conn.execute_batch("ROLLBACK");
                    }
                    let gone: Vec<Arc<Job>> = pending.into_iter().map(|(j, _)| j.clone()).collect();
                    fail_all(&gone, &format!("committing a group of writes: {e}"));
                }
            }
        }
        stream.conn.leave();
        stream.conn.in_group = false;
        let mut pool = bucket.sql_pool.lock().unwrap_or_else(PoisonError::into_inner);
        if pool.len() < POOL && stream.conn.conn.is_autocommit() {
            pool.push(stream.conn);
        }
    }

    /// One request of a pipeline.
    fn request(&self, s: &mut Stream, req: &Value, closed: &mut bool) -> Result<Value, Value> {
        match req["type"].as_str() {
            Some("execute") => {
                let result = execute(&mut s.conn, &req["stmt"], &s.sqls)?;
                Ok(json!({"type": "execute", "result": result}))
            }
            Some("batch") => {
                let steps = req["batch"]["steps"].as_array().cloned().unwrap_or_default();
                let mut done: Vec<Option<bool>> = Vec::new();
                let mut step_results = Vec::new();
                let mut step_errors = Vec::new();
                for step in &steps {
                    let cond = &step["condition"];
                    if !cond.is_null() && !holds(cond, &done, s.conn.autocommit()) {
                        done.push(None);
                        step_results.push(Value::Null);
                        step_errors.push(Value::Null);
                        continue;
                    }
                    match execute(&mut s.conn, &step["stmt"], &s.sqls) {
                        Ok(r) => {
                            done.push(Some(true));
                            step_results.push(r);
                            step_errors.push(Value::Null);
                        }
                        Err(e) => {
                            done.push(Some(false));
                            step_results.push(Value::Null);
                            step_errors.push(e);
                        }
                    }
                }
                Ok(json!({"type": "batch", "result": {"step_results": step_results, "step_errors": step_errors}}))
            }
            Some("sequence") => {
                let sql = match (req["sql"].as_str(), req["sql_id"].as_i64()) {
                    (Some(sql), _) => sql.to_string(),
                    (None, Some(id)) => {
                        s.sqls.get(&id).cloned().ok_or_else(|| error("no stored SQL", "SQL_NO_STATEMENT"))?
                    }
                    _ => return Err(error("a sequence needs sql or sql_id", "SQL_NO_STATEMENT")),
                };
                sequence(&mut s.conn, &sql)?;
                Ok(json!({"type": "sequence"}))
            }
            Some("store_sql") => {
                let id = req["sql_id"].as_i64().ok_or_else(|| error("store_sql needs sql_id", "PROTO"))?;
                s.sqls.insert(id, req["sql"].as_str().unwrap_or("").to_string());
                Ok(json!({"type": "store_sql"}))
            }
            Some("close_sql") => {
                if let Some(id) = req["sql_id"].as_i64() {
                    s.sqls.remove(&id);
                }
                Ok(json!({"type": "close_sql"}))
            }
            Some("describe") => {
                let sql = statement_sql(req, &s.sqls)?;
                Ok(json!({"type": "describe", "result": describe(&mut s.conn, &sql)?}))
            }
            Some("get_autocommit") => Ok(json!({"type": "get_autocommit", "is_autocommit": s.conn.autocommit()})),
            Some("close") => {
                *closed = true;
                Ok(json!({"type": "close"}))
            }
            Some(other) => Err(error(format!("{other} is not supported"), "NOT_SUPPORTED")),
            None => Err(error("a request needs a type", "PROTO")),
        }
    }

    /// Registers the tables the stream made, and unregisters those it
    /// dropped or renamed, once it is out of its transaction; shadow tables
    /// of virtual tables are not registered.
    fn register(&self, s: &mut Stream) {
        if !s.conn.conn.is_autocommit() || (s.conn.made.is_empty() && s.conn.gone.is_empty()) {
            return;
        }
        let ext = s.bucket.container.extensions();
        let gone: Vec<String> = s.conn.gone.drain().collect();
        let exists = |name: &str| {
            s.conn
                .conn
                .query_row("SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = ?", [name], |r| {
                    r.get::<_, i64>(0)
                })
                .is_ok_and(|n| n > 0)
        };
        for name in gone {
            if !exists(&name) && ext.get(&name).ok().flatten().is_some() {
                let _ = ext.remove(&name);
            }
        }
        let made: Vec<String> = s.conn.made.drain().collect();
        for name in made {
            let exists: bool = s
                .conn
                .conn
                .query_row("SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = ?", [&name], |r| {
                    r.get::<_, i64>(0)
                })
                .map(|n| n > 0)
                .unwrap_or(false);
            let shadow = ["_data", "_idx", "_content", "_docsize", "_config"].iter().any(|suffix| {
                name.strip_suffix(suffix).is_some_and(|base| {
                    s.conn
                        .conn
                        .query_row("SELECT count(*) FROM sqlite_schema WHERE name = ? AND rootpage = 0", [base], |r| {
                            r.get::<_, i64>(0)
                        })
                        .is_ok_and(|n| n > 0)
                })
            });
            if !exists || shadow {
                continue;
            }
            if ext.get(&name).ok().flatten().is_none() {
                let _ = ext.register(&name, "Made over SQL (Hrana) by a client of amqhorad", &crate::store::creator());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transactions_begin() {
        for sql in ["BEGIN", " begin immediate", "SAVEPOINT a", "\nBegin;"] {
            assert!(begins(sql), "{sql}");
        }
        for sql in ["SELECT 1", "COMMIT", "beginning", "RELEASE a", ""] {
            assert!(!begins(sql), "{sql}");
        }
    }

    /// A batch as libSQL clients send for a write transaction: BEGIN, the
    /// statements each on the one before, COMMIT, and ROLLBACK unless the
    /// transaction has ended.
    fn txn_batch(begin: &str, stmts: &[&str]) -> Value {
        let mut steps = vec![json!({"stmt": {"sql": begin}})];
        for (i, s) in stmts.iter().enumerate() {
            steps.push(json!({"stmt": {"sql": s}, "condition": {"type": "ok", "step": i}}));
        }
        steps.push(json!({"stmt": {"sql": "COMMIT"}, "condition": {"type": "ok", "step": stmts.len()}}));
        steps.push(
            json!({"stmt": {"sql": "ROLLBACK"}, "condition": {"type": "not", "cond": {"type": "is_autocommit"}}}),
        );
        json!({"type": "batch", "batch": {"steps": steps}})
    }

    // Write transactions in one batch that is sure to end them join a group;
    // a transaction left open, or one that reads, runs alone.
    #[test]
    fn transactions_that_end_in_their_batch_are_groupable() {
        let none = HashMap::new();
        for begin in ["BEGIN", "BEGIN IMMEDIATE", "begin deferred", "BEGIN TRANSACTION"] {
            let b = txn_batch(begin, &["INSERT INTO x_t VALUES (1)", "UPDATE x_t SET v = 2"]);
            assert!(groupable(&[b], &none), "{begin}");
        }
        // no ROLLBACK at the end: the transaction may stay open
        let mut open = txn_batch("BEGIN", &["INSERT INTO x_t VALUES (1)"]);
        open["batch"]["steps"].as_array_mut().unwrap().pop();
        assert!(!groupable(&[open], &none));
        // BEGIN alone, as an execute
        assert!(!groupable(&[json!({"type": "execute", "stmt": {"sql": "BEGIN"}})], &none));
        // a read inside
        assert!(!groupable(&[txn_batch("BEGIN", &["SELECT * FROM x_t"])], &none));
        // a savepoint of the client's own
        assert!(!groupable(&[txn_batch("SAVEPOINT a", &["INSERT INTO x_t VALUES (1)"])], &none));
        // BEGIN not first
        let mut late = txn_batch("BEGIN", &["INSERT INTO x_t VALUES (1)"]);
        late["batch"]["steps"]
            .as_array_mut()
            .unwrap()
            .insert(0, json!({"stmt": {"sql": "INSERT INTO x_t VALUES (0)"}}));
        assert!(!groupable(&[late], &none));
    }

    // One turn at a time; the next waits until it is freed, and gives up
    // after 5 s.
    #[test]
    fn one_writer_at_a_time() {
        let gate = Arc::new(Gate::default());
        assert!(gate.enter());
        let other = gate.clone();
        let waiter = std::thread::spawn(move || {
            let started = Instant::now();
            assert!(other.enter());
            other.leave();
            started.elapsed()
        });
        std::thread::sleep(Duration::from_millis(50));
        gate.leave();
        assert!(waiter.join().unwrap() >= Duration::from_millis(40));
        assert!(gate.enter());
        let started = Instant::now();
        let other = gate.clone();
        assert!(!std::thread::spawn(move || other.enter()).join().unwrap());
        assert!(started.elapsed() >= Duration::from_secs(5));
    }
}
