//! `amqhorad`: serves the Amqhora containers of a folder over S3, WebDAV
//! and SQL.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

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

    /// Serve HTTPS with this certificate chain (PEM), and its key from
    /// --tls-key. Read once at start: restart to take a renewed one.
    #[arg(long, value_name = "FILE", env = "AMQHORAD_TLS_CERT", requires = "tls_key")]
    tls_cert: Option<PathBuf>,

    /// The private key (PEM) of the certificate of --tls-cert.
    #[arg(long, value_name = "FILE", env = "AMQHORAD_TLS_KEY", requires = "tls_cert")]
    tls_key: Option<PathBuf>,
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
    let tls = match (&args.tls_cert, &args.tls_key) {
        (Some(cert), Some(key)) => match amqhorad::tls_config(cert, key) {
            Ok(t) => Some(t),
            Err(e) => {
                eprintln!("amqhorad: {e}");
                return ExitCode::from(2);
            }
        },
        _ => None,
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
    let scheme = if tls.is_some() { "https" } else { "http" };
    println!("amqhorad listening on {scheme}://{addr}");
    let shutdown = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    let served = match tls {
        Some(tls) => amqhorad::serve_tls(listener, app, tls, shutdown).await,
        None => amqhorad::serve(listener, app, shutdown).await,
    };
    match served {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("amqhorad: {e}");
            ExitCode::FAILURE
        }
    }
}
