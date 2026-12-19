//! `amqhorad`: serves the Amqhora containers of a folder over S3, WebDAV,
//! SQL and as artefacts.

use clap::Parser;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

/// The variables that hold the one account the command line gives: never
/// options, so that the secret does not show in the list of processes.
const ACCESS_KEY: &str = "AMQHORAD_ACCESS_KEY";
const SECRET_KEY: &str = "AMQHORAD_SECRET_KEY";

/// Serves the Amqhora containers of a folder over S3 and WebDAV (and, with
/// --sql, SQL; with [artefacts] in the configuration file, as static pages),
/// one bucket per container file (`<bucket>.amqhora`).
#[derive(Parser, Debug)]
#[command(
    name = "amqhorad",
    version,
    about,
    after_help = "Keys: AMQHORAD_ACCESS_KEY and AMQHORAD_SECRET_KEY in the environment give the account that may do \
                  everything. Without them, the configuration file gives accounts, or anonymous = true to serve \
                  without keys. Serving only artefacts needs no keys. With nothing to serve, amqhorad does not start."
)]
struct Args {
    /// The folder of the containers; made if missing.
    #[arg(long, value_name = "FOLDER", env = "AMQHORAD_DATA")]
    data: PathBuf,

    /// The address to listen on; port 0 picks a free one.
    #[arg(long, value_name = "ADDRESS", default_value = "127.0.0.1:9000", env = "AMQHORAD_LISTEN")]
    listen: SocketAddr,

    /// Serve S3 at every path the other endpoints leave; `--s3 false` turns
    /// it off, and those paths get 404.
    #[arg(long, env = "AMQHORAD_S3", value_name = "BOOL", default_value_t = true, num_args = 0..=1,
          default_missing_value = "true", action = clap::ArgAction::Set)]
    s3: bool,

    /// Serve WebDAV at /dav; `--dav false` turns it off, and /dav gets 404.
    #[arg(long, env = "AMQHORAD_DAV", value_name = "BOOL", default_value_t = true, num_args = 0..=1,
          default_missing_value = "true", action = clap::ArgAction::Set)]
    dav: bool,

    /// Serve SQL over Hrana (the libSQL HTTP protocol) at /sql/BUCKET, for
    /// the app's own tables in each container; off unless `--sql` or
    /// `--sql true`.
    #[arg(long, env = "AMQHORAD_SQL", value_name = "BOOL", default_value_t = false, num_args = 0..=1,
          default_missing_value = "true", action = clap::ArgAction::Set)]
    sql: bool,

    /// The configuration file (TOML): accounts, the passwords of encrypted
    /// buckets, serving without keys, the containers' journal and reads,
    /// the limits of SQL, the buckets served as artefacts. Without it, the
    /// defaults; see amqhorad.example.toml.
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
    let (anonymous, accounts) = (settings.anonymous, !settings.accounts.is_empty());
    let mut config = amqhorad::Config::new(&args.data);
    config.s3 = args.s3;
    config.dav = args.dav;
    config.sql = args.sql;
    settings.apply(&mut config);
    if !config.serves_something() {
        eprintln!("amqhorad: {}", amqhorad::NOTHING_TO_SERVE);
        return ExitCode::from(2);
    }
    let key = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty());
    let (access_key, secret_key) = (key(ACCESS_KEY), key(SECRET_KEY));
    let keys = access_key.is_some() || secret_key.is_some();
    if anonymous && (keys || accounts) {
        eprintln!("amqhorad: anonymous = true excludes keys in the environment and accounts in the configuration file");
        return ExitCode::from(2);
    }
    let credentials = match (access_key, secret_key) {
        (Some(a), Some(s)) => Some((a, s)),
        (None, None) if anonymous || accounts || !config.needs_keys() => None,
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
    config.credentials = credentials;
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
