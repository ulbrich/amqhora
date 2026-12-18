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

/// A download: the content a blocking task reads, chunk by chunk.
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
///
/// A whole read checks the content against its hash on a second task while
/// the chunks go out, since hashing costs about as much as reading. The last
/// byte waits for the check: if the content does not match, the body ends
/// short of its length with an error, so the client sees a failed download
/// instead of damaged content.
pub fn download(
    bucket: Arc<Bucket>,
    file: amqhora::Id,
    version: Option<amqhora::Id>,
    range: Option<(u64, u64)>,
) -> Download {
    // one chunk (4 MiB by default) waits while the body sends the one
    // before: enough to keep both sides busy, and memory per download stays
    // at about two chunks
    let (tx, rx) = mpsc::channel(1);
    tokio::task::spawn_blocking(move || {
        let view = bucket.reader();
        let mut reader = match view.container.open_reader(file, read_options(version, range)) {
            Ok(r) => r,
            Err(e) => {
                let _ = tx.blocking_send(Err(io::Error::other(e)));
                return;
            }
        };
        let size = reader.content_size();
        let mut check = reader.take_check().map(|c| Check::start(c, size));
        let mut sent = 0u64;
        // each chunk goes to the body in the buffer it was read into
        loop {
            let mut piece = match reader.next_chunk() {
                Ok(Some(data)) => Bytes::from(data),
                Ok(None) => break,
                Err(e) => {
                    let _ = tx.blocking_send(Err(e));
                    return;
                }
            };
            sent += piece.len() as u64;
            let Some(c) = &mut check else {
                if tx.blocking_send(Ok(piece)).is_err() {
                    return; // the client went away
                }
                continue;
            };
            c.feed(piece.clone());
            if sent < size {
                if tx.blocking_send(Ok(piece)).is_err() {
                    return;
                }
                continue;
            }
            // the last chunk: all but its last byte, then the check
            let last = piece.split_off(piece.len() - 1);
            if tx.blocking_send(Ok(piece)).is_err() {
                return;
            }
            let verdict = check.take().map_or(Ok(()), Check::finish);
            let _ = tx.blocking_send(verdict.map(|()| last));
            return;
        }
        // content that ended early, or is empty: the check reports it
        if let Some(c) = check
            && let Err(e) = c.finish()
        {
            let _ = tx.blocking_send(Err(e));
        }
    });
    Download(rx)
}

/// Content up to this size is hashed where it is read: a second task costs
/// more than hashing it.
const HASH_INLINE: u64 = 256 << 10;

/// A hash check, on its own blocking task for large content.
enum Check {
    Inline(amqhora::ContentCheck),
    Task { feed: std::sync::mpsc::SyncSender<Bytes>, done: tokio::task::JoinHandle<amqhora::Result<()>> },
}

impl Check {
    fn start(mut c: amqhora::ContentCheck, size: u64) -> Check {
        if size <= HASH_INLINE {
            return Check::Inline(c);
        }
        // two chunks ahead at most: reading waits for hashing, not memory
        let (feed, chunks) = std::sync::mpsc::sync_channel::<Bytes>(2);
        let done = tokio::task::spawn_blocking(move || {
            for b in chunks {
                c.update(&b);
            }
            c.finish()
        });
        Check::Task { feed, done }
    }

    fn feed(&mut self, b: Bytes) {
        match self {
            Check::Inline(c) => c.update(&b),
            // if the task is gone, finish reports why
            Check::Task { feed, .. } => drop(feed.send(b)),
        }
    }

    /// Waits for the verdict, from a blocking task.
    fn finish(self) -> io::Result<()> {
        match self {
            Check::Inline(c) => c.finish().map_err(io::Error::other),
            Check::Task { feed, done } => {
                drop(feed);
                match tokio::runtime::Handle::current().block_on(done) {
                    Ok(r) => r.map_err(io::Error::other),
                    Err(e) => Err(io::Error::other(e)),
                }
            }
        }
    }
}

/// The error of a request body the client sent: it broke off, or was
/// shorter than it said. Told apart from the server's own I/O errors, which
/// are not the client's fault.
#[derive(Debug)]
pub struct BodyError(pub String);

impl std::fmt::Display for BodyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the request body broke off: {}", self.0)
    }
}

impl std::error::Error for BodyError {}

/// Whether `e` is the error of a request body ([`BodyError`]).
pub fn is_body_error(e: &io::Error) -> bool {
    e.get_ref().is_some_and(|inner| inner.is::<BodyError>())
}

/// An upload body as a blocking reader, for a blocking task: made in the
/// async context, read in the blocking one. Its errors are [`BodyError`]s.
pub fn upload<S, E>(body: S) -> impl Read + Send + 'static
where
    S: Stream<Item = Result<Bytes, E>> + Send + Unpin + 'static,
    E: std::fmt::Display,
{
    let stream = body.map_err(|e| io::Error::other(BodyError(e.to_string())));
    tokio_util::io::SyncIoBridge::new(tokio_util::io::StreamReader::new(stream))
}

#[cfg(test)]
mod tests {
    use futures::StreamExt;

    use super::*;
    use crate::conditions::Conditions;
    use crate::objects::{self, Headers};
    use crate::store::Store;

    // A download of something that is no file's content fails at once,
    // with an error instead of an empty body; one the client leaves before
    // the first chunk stops its reading task, which sends nothing more.
    #[tokio::test]
    async fn downloads_that_fail_or_are_left() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path(), true).unwrap();
        let b = store.create("box").unwrap();
        let info =
            objects::put(&b, "a.txt", &b"hello"[..], None, &Headers::default(), None, &Conditions::default()).unwrap();
        let mut folder = download(b.clone(), amqhora::Id::ROOT, None, None);
        assert!(folder.next().await.unwrap().is_err());
        assert!(folder.next().await.is_none());
        let mut range = download(b.clone(), info.node, info.version, Some((1, 3)));
        assert_eq!(range.next().await.unwrap().unwrap(), "el");
        assert!(range.next().await.is_none());
        // left at once: the reading task finds no one to send to and stops
        for range in [Some((1, 3)), None] {
            drop(download(b.clone(), info.node, info.version, range));
        }
    }
}
