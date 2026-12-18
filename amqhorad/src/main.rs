//! `amqhorad`: serves the Amqhora containers of a folder over S3, WebDAV
//! and SQL.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use clap::Parser;

/// Serves the Amqhora containers of a folder over S3 and WebDAV (and, with
/// --sql, SQL), one bucket per container file (`<bucket>.amqhora`).
#[derive(Parser, Debug)]
#[command(name = "amqhorad", version, about)]
struct Args {
    /// The folder of the containers; made if missing.
    #[arg(long, value_name = "FOLDER", env = "AMQHORAD_DATA")]
    data: PathBuf,

    /// The address to listen on; port 0 picks a free one.
    #[arg(long, value_name = "ADDRESS", default_value = "127.0.0.1:9000", env = "AMQHORAD_LISTEN")]
    listen: SocketAddr,

    /// The access key every request must be signed with.
    #[arg(long, value_name = "KEY", env = "AMQHORAD_ACCESS_KEY", hide_env_values = true)]
    access_key: Option<String>,

    /// The secret key that goes with the access key.
    #[arg(long, value_name = "SECRET", env = "AMQHORAD_SECRET_KEY", hide_env_values = true)]
    secret_key: Option<String>,

    /// A TOML file with more accounts (key pairs, each limited to some
    /// buckets or to reading) and the passwords of encrypted buckets; see
    /// the README.
    #[arg(long, value_name = "FILE", env = "AMQHORAD_CONFIG")]
    config: Option<PathBuf>,

    /// Serve without keys: anyone who reaches the address may read and
    /// write every bucket.
    #[arg(long, conflicts_with_all = ["access_key", "secret_key"])]
    anonymous: bool,

    /// Serve SQL over Hrana (the libSQL HTTP protocol) at /sql/BUCKET, for
    /// the app's own tables in each container.
    #[arg(long, env = "AMQHORAD_SQL")]
    sql: bool,

    /// Keep the containers in the rollback journal (DELETE) while the
    /// server runs. By default they are in WAL mode, so that readers and the
    /// one writer do not wait for each other, and switched back on exit (R6).
    #[arg(long, env = "AMQHORAD_NO_WAL")]
    no_wal: bool,

    /// How many more connections each bucket opens for reads.
    #[arg(long, value_name = "N", default_value_t = 4, env = "AMQHORAD_READERS")]
    readers: usize,

    /// Whether each commit waits until it is on the disk itself, not only
    /// in the drive's cache (macOS only: a plain fsync there stops at the
    /// cache, so a power failure can lose commits). On by default on macOS;
    /// a commit then takes milliseconds. Other systems ignore it.
    #[arg(long, value_name = "BOOL", default_value_t = cfg!(target_vendor = "apple"), action = clap::ArgAction::Set,
          env = "AMQHORAD_FULL_SYNC")]
    full_sync: bool,

    /// SQL: seconds a stream's transaction may wait for the next request
    /// before it is rolled back (an HTTP stream ends then). A container may
    /// lower it with the property amqhorad.sql_idle_seconds.
    #[arg(long, value_name = "SECONDS", default_value_t = 10, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_SQL_IDLE")]
    sql_idle: u64,

    /// SQL: seconds a transaction may hold the bucket's writer before it is
    /// rolled back.
    #[arg(long, value_name = "SECONDS", default_value_t = 60, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_SQL_TX_MAX")]
    sql_tx_max: u64,

    /// SQL: blocking tasks per bucket at once, so that S3 and WebDAV keep
    /// threads of their own.
    #[arg(long, value_name = "N", default_value_t = 8, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_SQL_TASKS")]
    sql_tasks: u64,

    /// SQL: open cursors per account, over WebSocket and HTTP together.
    #[arg(long, value_name = "N", default_value_t = 64, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_SQL_CURSORS")]
    sql_cursors: u64,

    /// SQL: WebSockets per account.
    #[arg(long, value_name = "N", default_value_t = 64, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_WS_SOCKETS")]
    ws_sockets: u64,

    /// SQL: seconds a WebSocket may send nothing before it is closed.
    #[arg(long, value_name = "SECONDS", default_value_t = 300, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_WS_IDLE")]
    ws_idle: u64,

    /// SQL: streams per WebSocket.
    #[arg(long, value_name = "N", default_value_t = 16, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_WS_STREAMS")]
    ws_streams: u64,

    /// SQL: open cursors per WebSocket.
    #[arg(long, value_name = "N", default_value_t = 4, value_parser = clap::value_parser!(u64).range(1..),
          env = "AMQHORAD_WS_CURSORS")]
    ws_cursors: u64,
}

#[tokio::main]
async fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .init();
    let args = Args::parse();
    let settings = match &args.config {
        Some(path) => match amqhorad::config::read(path) {
            Ok(s) => s,
            Err(e) => {
                eprintln!("amqhorad: {e}");
                return ExitCode::from(2);
            }
        },
        None => amqhorad::config::Settings::default(),
    };
    if args.anonymous && !settings.accounts.is_empty() {
        eprintln!("amqhorad: --anonymous and accounts in the configuration file exclude each other");
        return ExitCode::from(2);
    }
    let credentials = match (args.access_key, args.secret_key, args.anonymous) {
        (Some(a), Some(s), false) => Some((a, s)),
        (None, None, true) => None,
        (None, None, false) if !settings.accounts.is_empty() => None,
        (None, None, false) => {
            eprintln!(
                "amqhorad: give an access key and a secret key, accounts in --config, or --anonymous to serve \
                 without them"
            );
            return ExitCode::from(2);
        }
        _ => {
            eprintln!("amqhorad: an access key needs its secret key, and the other way round");
            return ExitCode::from(2);
        }
    };
    let mut config = amqhorad::Config::new(&args.data);
    config.credentials = credentials;
    config.accounts = settings.accounts;
    config.passwords = settings.passwords;
    config.sql = args.sql;
    config.wal = !args.no_wal;
    config.readers = args.readers;
    config.full_sync = args.full_sync;
    let n = |v: u64| usize::try_from(v).unwrap_or(usize::MAX);
    config.sql_limits = amqhorad::SqlLimits {
        idle: Duration::from_secs(args.sql_idle),
        tx_max: Duration::from_secs(args.sql_tx_max),
        bucket_tasks: n(args.sql_tasks),
        account_cursors: n(args.sql_cursors),
        account_sockets: n(args.ws_sockets),
        socket_idle: Duration::from_secs(args.ws_idle),
        socket_streams: n(args.ws_streams),
        socket_cursors: n(args.ws_cursors),
        ..amqhorad::SqlLimits::default()
    };
    let app = match amqhorad::app(config) {
        Ok(app) => app,
        Err(e) => {
            eprintln!("amqhorad: cannot serve the data folder {}: {e}", args.data.display());
            return ExitCode::FAILURE;
        }
    };
    let listener = match tokio::net::TcpListener::bind(args.listen).await {
        Ok(l) => l,
        Err(e) => {
            eprintln!("amqhorad: cannot listen on {}: {e}", args.listen);
            return ExitCode::FAILURE;
        }
    };
    let addr = listener.local_addr().map(|a| a.to_string()).unwrap_or_default();
    println!("amqhorad listening on http://{addr}");
    let shutdown = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    match amqhorad::serve(listener, app, shutdown).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("amqhorad: {e}");
            ExitCode::FAILURE
        }
    }
}
