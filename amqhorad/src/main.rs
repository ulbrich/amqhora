//! `amqhorad`: serves the Amqhora containers of a folder over S3 and
//! WebDAV.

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
}

#[tokio::main]
async fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .init();
    let args = Args::parse();
    let credentials = match (args.access_key, args.secret_key, args.anonymous) {
        (Some(a), Some(s), false) => Some((a, s)),
        (None, None, true) => None,
        (None, None, false) => {
            eprintln!("amqhorad: give an access key and a secret key, or --anonymous to serve without them");
            return ExitCode::from(2);
        }
        _ => {
            eprintln!("amqhorad: an access key needs its secret key, and the other way round");
            return ExitCode::from(2);
        }
    };
    let mut config = amqhorad::Config::new(&args.data);
    config.credentials = credentials;
    config.sql = args.sql;
    config.wal = !args.no_wal;
    config.readers = args.readers;
    let app = match amqhorad::app(config) {
        Ok(app) => app,
        Err(e) => {
            eprintln!("amqhorad: the data folder {} cannot be used: {e}", args.data.display());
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
