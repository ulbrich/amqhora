//! Bridges between the library's blocking reads and writes and the
//! server's async bodies.

use std::io::{self, Read};
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

use bytes::Bytes;
use futures::{Stream, TryStreamExt};
use tokio::sync::mpsc;

use crate::objects::read_options;
use crate::store::Bucket;

/// How much one message of a download carries.
const PIECE: usize = 256 << 10;

/// A download: the content a blocking task reads, piece by piece.
pub struct Download(mpsc::Receiver<io::Result<Bytes>>);

impl Stream for Download {
    type Item = io::Result<Bytes>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.0.poll_recv(cx)
    }
}

/// Streams the content of `file` (one `version` of it, or the current one;
/// the byte range `start..end` or all of it) from a blocking task. The
/// library takes its lock per chunk, so a slow client holds nothing.
pub fn download(
    bucket: Arc<Bucket>,
    file: amqhora::Id,
    version: Option<amqhora::Id>,
    range: Option<(u64, u64)>,
) -> Download {
    let (tx, rx) = mpsc::channel(4);
    tokio::task::spawn_blocking(move || {
        let view = bucket.reader();
        let mut reader = match view.container.open_reader(file, read_options(version, range)) {
            Ok(r) => r,
            Err(e) => {
                let _ = tx.blocking_send(Err(io::Error::other(e)));
                return;
            }
        };
        let mut buf = vec![0; PIECE];
        loop {
            match reader.read(&mut buf) {
                Ok(0) => return,
                Ok(n) => {
                    if tx.blocking_send(Ok(Bytes::copy_from_slice(&buf[..n]))).is_err() {
                        return; // the client went away
                    }
                }
                Err(e) => {
                    let _ = tx.blocking_send(Err(e));
                    return;
                }
            }
        }
    });
    Download(rx)
}

/// An upload body as a blocking reader, for a blocking task: made in the
/// async context, read in the blocking one.
pub fn upload<S, E>(body: S) -> impl Read + Send + 'static
where
    S: Stream<Item = Result<Bytes, E>> + Send + Unpin + 'static,
    E: std::fmt::Display,
{
    let stream = body.map_err(|e| io::Error::other(e.to_string()));
    tokio_util::io::SyncIoBridge::new(tokio_util::io::StreamReader::new(stream))
}
