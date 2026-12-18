//! `amqhorad`: serves the Amqhora containers of a folder over S3, WebDAV
//! and SQL.

use clap::Parser;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

/// The variables that hold the one account the command line gives: never
/// options, so that the secret does not show in the list of processes.
const ACCESS_KEY: &str = "AMQHORAD_ACCESS_KEY";
const SECRET_KEY: &str = "AMQHORAD_SECRET_KEY";

/// Serves the Amqhora containers of a folder over S3 and WebDAV (and, with
/// --sql, SQL), one bucket per container file (`<bucket>.amqhora`).
#[derive(Parser, Debug)]
#[command(
    name = "amqhorad",
    version,
    about,
    after_help = "Keys: AMQHORAD_ACCESS_KEY and AMQHORAD_SECRET_KEY in the environment give the account that may do \
                  everything. Without them, the configuration file gives accounts, or anonymous = true to serve \
                  without keys."
)]
struct Args {
    /// The folder of the containers; made if missing.
    #[arg(long, value_name = "FOLDER", env = "AMQHORAD_DATA")]
    data: PathBuf,

    /// The address to listen on; port 0 picks a free one.
    #[arg(long, value_name = "ADDRESS", default_value = "127.0.0.1:9000", env = "AMQHORAD_LISTEN")]
    listen: SocketAddr,

    /// Serve SQL over Hrana (the libSQL HTTP protocol) at /sql/BUCKET, for
    /// the app's own tables in each container.
    #[arg(long, env = "AMQHORAD_SQL")]
    sql: bool,

    /// The configuration file (TOML): accounts, the passwords of encrypted
    /// buckets, serving without keys, the containers' journal and reads,
    /// the limits of SQL. Without it, the defaults; see
    /// amqhorad.example.toml.
    #[arg(long, value_name = "FILE", env = "AMQHORAD_CONFIG")]
    config: Option<PathBuf>,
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
    let key = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty());
    let (access_key, secret_key) = (key(ACCESS_KEY), key(SECRET_KEY));
    let keys = access_key.is_some() || secret_key.is_some();
    if settings.anonymous && (keys || !settings.accounts.is_empty()) {
        eprintln!("amqhorad: anonymous = true excludes keys in the environment and accounts in the configuration file");
        return ExitCode::from(2);
    }
    let credentials = match (access_key, secret_key) {
        (Some(a), Some(s)) => Some((a, s)),
        (None, None) if settings.anonymous || !settings.accounts.is_empty() => None,
        (None, None) => {
            eprintln!(
                "amqhorad: give {ACCESS_KEY} and {SECRET_KEY} in the environment, accounts in the configuration \
                 file (--config), or anonymous = true in it to serve without keys"
            );
            return ExitCode::from(2);
        }
        _ => {
            eprintln!("amqhorad: {ACCESS_KEY} needs {SECRET_KEY}, and the other way round");
            return ExitCode::from(2);
        }
    };
    let mut config = amqhorad::Config::new(&args.data);
    config.credentials = credentials;
    config.sql = args.sql;
    settings.apply(&mut config);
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
