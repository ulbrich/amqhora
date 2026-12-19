//! Starts an `amqhorad` server in the test's runtime, on a random port, with
//! a temporary data folder.

#![allow(dead_code)]

use std::net::SocketAddr;
use std::path::PathBuf;

use aws_sdk_s3::config::{Credentials, Region};

pub const ACCESS_KEY: &str = "AKIDTEST";
pub const SECRET_KEY: &str = "secret-for-tests";

pub struct Server {
    pub addr: SocketAddr,
    /// The data folder, removed with the server unless it is another
    /// server's.
    pub dir: Option<tempfile::TempDir>,
    path: PathBuf,
}

impl Server {
    /// A server with the test credentials.
    pub async fn start() -> Server {
        Server::start_in(tempfile::tempdir().unwrap()).await
    }

    /// A server on an existing data folder.
    pub async fn start_in(dir: tempfile::TempDir) -> Server {
        let path = dir.path().to_path_buf();
        Server { dir: Some(dir), ..Server::start_at(path).await }
    }

    /// Another server on this one's data folder, as after a restart.
    pub async fn another(&self) -> Server {
        Server::start_at(self.path.clone()).await
    }

    /// A server with the test credentials and a changed configuration.
    pub async fn start_with(change: impl FnOnce(&mut amqhorad::Config)) -> Server {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().to_path_buf();
        Server { dir: Some(dir), ..Server::start_config(path, change).await }
    }

    /// Another server on this one's data folder with a changed
    /// configuration, as after a restart.
    pub async fn another_with(&self, change: impl FnOnce(&mut amqhorad::Config)) -> Server {
        Server::start_config(self.path.clone(), change).await
    }

    async fn start_at(path: PathBuf) -> Server {
        Server::start_config(path, |_| {}).await
    }

    async fn start_config(path: PathBuf, change: impl FnOnce(&mut amqhorad::Config)) -> Server {
        let mut config = amqhorad::Config::new(&path);
        config.credentials = Some((ACCESS_KEY.into(), SECRET_KEY.into()));
        config.sql = true;
        change(&mut config);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let app = amqhorad::app(config).unwrap();
        tokio::spawn(async move { amqhorad::serve(listener, app, std::future::pending()).await.unwrap() });
        Server { addr, dir: None, path }
    }

    pub fn data(&self) -> PathBuf {
        self.path.clone()
    }

    pub fn url(&self) -> String {
        format!("http://{}", self.addr)
    }

    /// An S3 client with the test credentials, path-style.
    pub fn client(&self) -> aws_sdk_s3::Client {
        self.client_with(ACCESS_KEY, SECRET_KEY)
    }

    pub fn client_with(&self, access: &str, secret: &str) -> aws_sdk_s3::Client {
        let config = aws_sdk_s3::Config::builder()
            .credentials_provider(Credentials::new(access, secret, None, None, "test"))
            .region(Region::new("us-east-1"))
            .endpoint_url(self.url())
            .force_path_style(true)
            .build();
        aws_sdk_s3::Client::from_conf(config)
    }
}

/// The S3 error code of a failed SDK call, or its HTTP status if the
/// response has no code (as for HEAD).
pub fn code<T, E>(result: Result<T, aws_sdk_s3::error::SdkError<E>>) -> String
where
    E: aws_sdk_s3::error::ProvideErrorMetadata + std::fmt::Debug,
    T: std::fmt::Debug,
{
    match result {
        Ok(v) => panic!("expected an error, got {v:?}"),
        Err(e) => match (e.as_service_error().and_then(|s| s.code()), e.raw_response()) {
            (Some(code), _) if !code.is_empty() => code.to_string(),
            (_, Some(r)) => format!("HTTP {}", r.status().as_u16()),
            _ => format!("{e:?}"),
        },
    }
}

/// A server with the test credentials and a changed configuration, on an
/// existing data folder.
pub async fn start_in_with(dir: tempfile::TempDir, change: impl FnOnce(&mut amqhorad::Config)) -> Server {
    let path = dir.path().to_path_buf();
    Server { dir: Some(dir), ..Server::start_config(path, change).await }
}
