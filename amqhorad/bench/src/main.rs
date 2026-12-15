//! Load generator: SQL over Hrana (sqld or amqhorad) and S3 (MinIO or
//! amqhorad). Each run prints one JSON line: operations per second and
//! latency percentiles in milliseconds.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use aws_sdk_s3::primitives::ByteStream;
use clap::{Parser, Subcommand};
use rand::Rng;
use serde_json::{Value, json};

#[derive(Parser)]
struct Args {
    #[command(subcommand)]
    what: What,
    /// Concurrent workers.
    #[arg(long, default_value_t = 1, global = true)]
    conc: usize,
    /// Seconds to measure.
    #[arg(long, default_value_t = 10, global = true)]
    secs: u64,
    /// A label copied into the output.
    #[arg(long, default_value = "", global = true)]
    label: String,
    /// Stop S3 PUTs once this many bytes are written (the disk is finite,
    /// and amqhorad keeps every version).
    #[arg(long, default_value_t = 1_500_000_000, global = true)]
    max_bytes: u64,
    /// SQL: each worker keeps one Hrana stream open (baton) instead of
    /// opening and closing a stream for every request.
    #[arg(long, global = true)]
    reuse: bool,
}

#[derive(Subcommand, Clone)]
enum What {
    /// SQL over Hrana: insert (one row per request), select (by primary
    /// key), txn (BEGIN, 10 inserts, COMMIT in one batch), setup.
    Sql {
        #[arg(long)]
        url: String,
        #[arg(long)]
        token: Option<String>,
        #[arg(long)]
        mode: String,
    },
    /// S3: put, get, list, setup.
    S3 {
        #[arg(long)]
        endpoint: String,
        #[arg(long)]
        key: String,
        #[arg(long)]
        secret: String,
        #[arg(long)]
        bucket: String,
        #[arg(long, default_value_t = 4096)]
        size: usize,
        /// Objects `setup` writes and `get` reads.
        #[arg(long, default_value_t = 100)]
        objects: usize,
        #[arg(long)]
        mode: String,
    },
    /// Time of one 4 KiB write plus fdatasync in --dir: what one commit
    /// costs on that disk at least.
    Fsync {
        #[arg(long, default_value = ".")]
        dir: String,
        #[arg(long, default_value_t = 2000)]
        count: usize,
    },
    /// SQL inserts while S3 PUTs of --size run, each on --conc workers;
    /// reports both.
    Mixed {
        #[arg(long)]
        url: String,
        #[arg(long)]
        token: Option<String>,
        #[arg(long)]
        endpoint: String,
        #[arg(long)]
        key: String,
        #[arg(long)]
        secret: String,
        #[arg(long)]
        bucket: String,
        #[arg(long, default_value_t = 1 << 20)]
        size: usize,
    },
}

/// Rows `select` picks from.
const ROWS: i64 = 10_000;

struct Hrana {
    http: reqwest::Client,
    url: String,
    token: Option<String>,
}

impl Hrana {
    fn new(url: &str, token: Option<String>, conc: usize) -> Hrana {
        let http = reqwest::Client::builder().pool_max_idle_per_host(conc.max(1) * 2).build().unwrap();
        Hrana { http, url: format!("{}/v3/pipeline", url.trim_end_matches('/')), token }
    }

    /// One pipeline in a closed stream; fails if any request failed.
    async fn run(&self, requests: Vec<Value>) -> Result<(), String> {
        self.pipeline(None, requests, true).await.map(|_| ())
    }

    /// One pipeline in the stream of `baton` (a new one if `None`), closed
    /// afterwards if `close`; the stream's next baton.
    async fn pipeline(
        &self,
        baton: Option<String>,
        requests: Vec<Value>,
        close: bool,
    ) -> Result<Option<String>, String> {
        let mut requests = requests;
        if close {
            requests.push(json!({"type": "close"}));
        }
        let mut r = self.http.post(&self.url).json(&json!({"baton": baton, "requests": requests}));
        if let Some(t) = &self.token {
            r = r.bearer_auth(t);
        }
        let r = r.send().await.map_err(|e| e.to_string())?;
        let status = r.status();
        let body: Value = r.json().await.map_err(|e| e.to_string())?;
        if !status.is_success() {
            return Err(format!("HTTP {status}: {body}"));
        }
        for res in body["results"].as_array().into_iter().flatten() {
            if res["type"] != "ok" {
                return Err(res.to_string());
            }
            let errs = &res["response"]["result"]["step_errors"];
            if let Some(e) = errs.as_array().and_then(|a| a.iter().find(|e| !e.is_null())) {
                return Err(e.to_string());
            }
        }
        Ok(body["baton"].as_str().map(str::to_owned))
    }

    async fn exec(&self, sql: &str, args: Vec<Value>) -> Result<(), String> {
        self.run(vec![json!({"type": "execute", "stmt": {"sql": sql, "args": args}})]).await
    }
}

fn int(n: i64) -> Value {
    json!({"type": "integer", "value": n.to_string()})
}

fn text(s: &str) -> Value {
    json!({"type": "text", "value": s})
}

/// A payload of about 100 bytes, as a row of an app might have.
fn payload() -> String {
    "x".repeat(100)
}

fn s3(endpoint: &str, key: &str, secret: &str) -> aws_sdk_s3::Client {
    let creds = aws_sdk_s3::config::Credentials::new(key, secret, None, None, "bench");
    let config = aws_sdk_s3::Config::builder()
        .endpoint_url(endpoint)
        .region(aws_sdk_s3::config::Region::new("us-east-1"))
        .credentials_provider(creds)
        .force_path_style(true)
        .build();
    aws_sdk_s3::Client::from_conf(config)
}

/// The measured latencies and errors of one kind of operation.
#[derive(Default)]
struct Tally {
    micros: std::sync::Mutex<Vec<u64>>,
    errors: AtomicU64,
    first_error: std::sync::Mutex<Option<String>>,
}

impl Tally {
    fn record(&self, started: Instant, r: Result<(), String>) {
        match r {
            Ok(()) => self.micros.lock().unwrap().push(started.elapsed().as_micros() as u64),
            Err(e) => {
                self.errors.fetch_add(1, Ordering::Relaxed);
                self.first_error.lock().unwrap().get_or_insert(e);
            }
        }
    }

    fn report(&self, secs: f64) -> Value {
        let mut m = self.micros.lock().unwrap().clone();
        m.sort_unstable();
        let pct = |p: f64| -> f64 {
            if m.is_empty() {
                return 0.0;
            }
            let i = ((m.len() as f64 * p).ceil() as usize).clamp(1, m.len()) - 1;
            (m[i] as f64 / 1000.0 * 100.0).round() / 100.0
        };
        json!({
            "ops": m.len(),
            "ops_per_s": (m.len() as f64 / secs * 10.0).round() / 10.0,
            "p50_ms": pct(0.50),
            "p95_ms": pct(0.95),
            "p99_ms": pct(0.99),
            "max_ms": pct(1.0),
            "errors": self.errors.load(Ordering::Relaxed),
            "first_error": *self.first_error.lock().unwrap(),
        })
    }
}

/// Runs `op` on `conc` workers for `secs`, or until `max_ops` operations
/// started; the tally and the seconds it took.
async fn drive<F, Fut>(conc: usize, secs: u64, max_ops: u64, op: F) -> (Arc<Tally>, f64)
where
    F: Fn(usize, u64) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = Result<(), String>> + Send,
{
    let tally = Arc::new(Tally::default());
    let stop = Arc::new(AtomicBool::new(false));
    let op = Arc::new(op);
    let begun = Arc::new(AtomicU64::new(0));
    let started = Instant::now();
    let mut workers = Vec::new();
    for w in 0..conc {
        let (tally, stop, op, begun) = (tally.clone(), stop.clone(), op.clone(), begun.clone());
        workers.push(tokio::spawn(async move {
            let mut i = 0u64;
            while !stop.load(Ordering::Relaxed) && begun.fetch_add(1, Ordering::Relaxed) < max_ops {
                let t = Instant::now();
                let r = op(w, i).await;
                tally.record(t, r);
                i += 1;
            }
        }));
    }
    let deadline = tokio::time::sleep(Duration::from_secs(secs));
    tokio::pin!(deadline);
    let all = futures_all(workers);
    tokio::pin!(all);
    tokio::select! {
        _ = &mut deadline => {
            stop.store(true, Ordering::Relaxed);
            all.await;
        }
        _ = &mut all => {}
    }
    (tally, started.elapsed().as_secs_f64())
}

/// Waits for every worker.
async fn futures_all(workers: Vec<tokio::task::JoinHandle<()>>) {
    for w in workers {
        let _ = w.await;
    }
}

async fn sql_setup(h: &Hrana) {
    h.exec("DROP TABLE IF EXISTS x_bench", vec![]).await.unwrap();
    h.exec("CREATE TABLE x_bench (id INTEGER PRIMARY KEY, n INTEGER NOT NULL, payload TEXT NOT NULL)", vec![])
        .await
        .unwrap();
    let p = payload();
    for chunk in 0..(ROWS / 500) {
        let mut steps = vec![json!({"stmt": {"sql": "BEGIN"}})];
        for i in 0..500 {
            let id = chunk * 500 + i + 1;
            steps.push(json!({"stmt": {"sql": "INSERT INTO x_bench (id, n, payload) VALUES (?, ?, ?)", "args": [int(id), int(id), text(&p)]}}));
        }
        steps.push(json!({"stmt": {"sql": "COMMIT"}}));
        h.run(vec![json!({"type": "batch", "batch": {"steps": steps}})]).await.unwrap();
    }
}

/// One request on worker `w`'s stream when `batons` is given, else in a
/// stream of its own. A failed request drops the worker's stream.
async fn send(
    h: &Hrana,
    batons: Option<&[tokio::sync::Mutex<Option<String>>]>,
    w: usize,
    req: Value,
) -> Result<(), String> {
    let Some(batons) = batons else {
        return h.run(vec![req]).await;
    };
    let mut baton = batons[w].lock().await;
    match h.pipeline(baton.take(), vec![req], false).await {
        Ok(next) => {
            *baton = next;
            Ok(())
        }
        Err(e) => Err(e),
    }
}

fn sql_op(
    h: Arc<Hrana>,
    mode: String,
    conc: usize,
    reuse: bool,
) -> impl Fn(usize, u64) -> std::pin::Pin<Box<dyn Future<Output = Result<(), String>> + Send>> + Send + Sync {
    let p = Arc::new(payload());
    let batons: Option<Arc<Vec<tokio::sync::Mutex<Option<String>>>>> =
        reuse.then(|| Arc::new((0..conc).map(|_| tokio::sync::Mutex::new(None)).collect()));
    move |w, _i| {
        let (h, mode, p, batons) = (h.clone(), mode.clone(), p.clone(), batons.clone());
        Box::pin(async move {
            let batons = batons.as_deref().map(Vec::as_slice);
            let exec = |sql: &str, args: Vec<Value>| json!({"type": "execute", "stmt": {"sql": sql, "args": args}});
            match mode.as_str() {
                "insert" => {
                    let n = rand::rng().random_range(0..1_000_000);
                    send(&h, batons, w, exec("INSERT INTO x_bench (n, payload) VALUES (?, ?)", vec![int(n), text(&p)]))
                        .await
                }
                "select" => {
                    let id = rand::rng().random_range(1..=ROWS);
                    send(&h, batons, w, exec("SELECT id, n, payload FROM x_bench WHERE id = ?", vec![int(id)])).await
                }
                "txn" => {
                    let mut steps = vec![json!({"stmt": {"sql": "BEGIN IMMEDIATE"}})];
                    for _ in 0..10 {
                        let n = rand::rng().random_range(0..1_000_000);
                        steps.push(json!({"stmt": {"sql": "INSERT INTO x_bench (n, payload) VALUES (?, ?)", "args": [int(n), text(&p)]}, "condition": {"type": "ok", "step": 0}}));
                    }
                    steps.push(json!({"stmt": {"sql": "COMMIT"}, "condition": {"type": "ok", "step": 10}}));
                    steps.push(json!({"stmt": {"sql": "ROLLBACK"}, "condition": {"type": "not", "cond": {"type": "is_autocommit"}}}));
                    send(&h, batons, w, json!({"type": "batch", "batch": {"steps": steps}})).await
                }
                other => Err(format!("unknown mode {other}")),
            }
        })
    }
}

fn s3_op(
    c: aws_sdk_s3::Client,
    bucket: String,
    mode: String,
    body: bytes::Bytes,
    objects: usize,
) -> impl Fn(usize, u64) -> std::pin::Pin<Box<dyn Future<Output = Result<(), String>> + Send>> + Send + Sync {
    move |w, i| {
        let (c, bucket, mode, body) = (c.clone(), bucket.clone(), mode.clone(), body.clone());
        Box::pin(async move {
            match mode.as_str() {
                "put" => c
                    .put_object()
                    .bucket(&bucket)
                    .key(format!("put/w{w}/o{}", i % 4))
                    .body(ByteStream::from(body))
                    .send()
                    .await
                    .map(|_| ())
                    .map_err(|e| format!("{e:?}")),
                "get" => {
                    let k = rand::rng().random_range(0..objects);
                    let o = c
                        .get_object()
                        .bucket(&bucket)
                        .key(format!("get/o{k}"))
                        .send()
                        .await
                        .map_err(|e| format!("{e:?}"))?;
                    let b = o.body.collect().await.map_err(|e| e.to_string())?;
                    if b.into_bytes().len() != body.len() {
                        return Err("short read".into());
                    }
                    Ok(())
                }
                "list" => c
                    .list_objects_v2()
                    .bucket(&bucket)
                    .prefix("get/")
                    .send()
                    .await
                    .map(|_| ())
                    .map_err(|e| format!("{e:?}")),
                other => Err(format!("unknown mode {other}")),
            }
        })
    }
}

/// Microseconds per 4 KiB write plus fdatasync, as SQLite does per commit.
fn fsync(dir: &str, count: usize) -> Value {
    use std::os::unix::fs::FileExt;
    let path = std::path::Path::new(dir).join(format!("bench-fsync-{}", std::process::id()));
    let f = std::fs::File::create(&path).unwrap();
    let block = vec![0x5a; 4096];
    let mut us: Vec<f64> = (0..count)
        .map(|i| {
            let t = Instant::now();
            f.write_all_at(&block, (i % 16) as u64 * 4096).unwrap();
            f.sync_data().unwrap();
            t.elapsed().as_secs_f64() * 1e6
        })
        .collect();
    drop(f);
    let _ = std::fs::remove_file(&path);
    us.sort_by(f64::total_cmp);
    let at = |q: f64| (us[((us.len() - 1) as f64 * q) as usize] * 10.0).round() / 10.0;
    let mean = us.iter().sum::<f64>() / us.len() as f64;
    json!({"count": count, "mean_us": (mean * 10.0).round() / 10.0, "p50_us": at(0.5), "p99_us": at(0.99)})
}

#[tokio::main]
async fn main() {
    let a = Args::parse();
    let mut out = json!({"label": a.label, "conc": a.conc, "secs": a.secs});
    if a.reuse {
        out["client"] = json!("reuse");
    }
    match a.what.clone() {
        What::Sql { url, token, mode } => {
            let h = Arc::new(Hrana::new(&url, token, a.conc));
            out["test"] = json!(format!("sql-{mode}"));
            if mode == "setup" {
                sql_setup(&h).await;
                println!("{}", json!({"setup": "sql", "rows": ROWS}));
                return;
            }
            let (t, secs) = drive(a.conc, a.secs, u64::MAX, sql_op(h, mode, a.conc, a.reuse)).await;
            out["result"] = t.report(secs);
        }
        What::S3 { endpoint, key, secret, bucket, size, objects, mode } => {
            let c = s3(&endpoint, &key, &secret);
            let body = bytes::Bytes::from(vec![0x5a; size]);
            out["test"] = json!(format!("s3-{mode}"));
            out["size"] = json!(size);
            if mode == "setup" {
                // a server can answer its health check before it takes buckets
                for attempt in 0.. {
                    match c.create_bucket().bucket(&bucket).send().await {
                        Ok(_) => break,
                        Err(e) => {
                            let code = e.as_service_error().and_then(|e| e.meta().code()).unwrap_or("");
                            if code == "BucketAlreadyOwnedByYou" || code == "BucketAlreadyExists" {
                                break;
                            }
                            assert!(attempt < 50, "cannot create the bucket {bucket}: {e:?}");
                            tokio::time::sleep(Duration::from_millis(200)).await;
                        }
                    }
                }
                for k in 0..objects {
                    c.put_object()
                        .bucket(&bucket)
                        .key(format!("get/o{k}"))
                        .body(ByteStream::from(body.clone()))
                        .send()
                        .await
                        .unwrap();
                }
                println!("{}", json!({"setup": "s3", "objects": objects, "size": size}));
                return;
            }
            let max_ops = if mode == "put" { (a.max_bytes / size as u64).max(1) } else { u64::MAX };
            let (t, secs) = drive(a.conc, a.secs, max_ops, s3_op(c, bucket, mode, body, objects)).await;
            out["result"] = t.report(secs);
        }
        What::Fsync { dir, count } => {
            out = json!({"test": "fsync", "label": a.label, "result": fsync(&dir, count)});
        }
        What::Mixed { url, token, endpoint, key, secret, bucket, size } => {
            let h = Arc::new(Hrana::new(&url, token, a.conc));
            let c = s3(&endpoint, &key, &secret);
            let body = bytes::Bytes::from(vec![0x5a; size]);
            out["test"] = json!("mixed");
            out["size"] = json!(size);
            let sql = tokio::spawn(drive(a.conc, a.secs, u64::MAX, sql_op(h, "insert".into(), a.conc, a.reuse)));
            let put = tokio::spawn(drive(a.conc, a.secs, u64::MAX, s3_op(c, bucket, "put".into(), body, 1)));
            let (st, ss) = sql.await.unwrap();
            let (pt, ps) = put.await.unwrap();
            out["sql_insert"] = st.report(ss);
            out["s3_put"] = pt.report(ps);
        }
    }
    println!("{out}");
}
