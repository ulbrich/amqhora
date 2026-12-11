//! Where a container gets the time, new IDs and random bytes from
//! (requirement I3, SPECIFICATION 8.3): replaceable, so tests can expect exact results.

use std::sync::{Arc, Mutex, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::id::Id;

/// Where a container gets the current time from, in Unix milliseconds (UTC).
///
/// A container calls it while it holds its lock, inside a transaction: it
/// must not call that container (or one that waits for it), which would
/// deadlock.
pub trait Clock: Send + Sync {
    /// The current time in Unix milliseconds.
    fn now_millis(&self) -> i64;
}

/// The system clock.
#[derive(Clone, Copy, Debug, Default)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now_millis(&self) -> i64 {
        match SystemTime::now().duration_since(UNIX_EPOCH) {
            Ok(d) => i64::try_from(d.as_millis()).unwrap_or(i64::MAX),
            Err(e) => -i64::try_from(e.duration().as_millis()).unwrap_or(i64::MAX),
        }
    }
}

/// Where a container gets new IDs from.
///
/// A container calls it while it holds its lock, inside a transaction: it
/// must not call that container (or one that waits for it), which would
/// deadlock.
pub trait IdSource: Send + Sync {
    /// The next new ID.
    fn next_id(&self) -> Id;
}

/// Where a container gets random bytes from: data keys, salts and nonces.
///
/// A container calls it while it holds its lock, mostly inside a
/// transaction (a new password's data key, salt and nonce come before it,
/// so that Argon2id runs outside): it must not call that container (or one
/// that waits for it), which would deadlock.
pub trait RandomSource: Send + Sync {
    /// Fills `buf` with random bytes.
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()>;
}

/// The operating system's random numbers.
#[derive(Clone, Copy, Debug, Default)]
pub struct OsRandom;

impl RandomSource for OsRandom {
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()> {
        getrandom::fill(buf).map_err(std::io::Error::other)
    }
}

/// Makes UUIDv7 IDs (RFC 9562): 48 bits of Unix milliseconds, then random
/// bits. Its IDs only grow: within one millisecond, or if the clock goes
/// back, the next ID is the last one plus one (RFC 9562, section 6.2), so IDs
/// sort in the order they were made.
pub struct UuidV7Source {
    clock: Arc<dyn Clock>,
    last: Mutex<Id>,
}

impl UuidV7Source {
    /// A source that reads the time from `clock`.
    pub fn new(clock: Arc<dyn Clock>) -> Self {
        UuidV7Source { clock, last: Mutex::new(Id::ROOT) }
    }
}

impl std::fmt::Debug for UuidV7Source {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("UuidV7Source").finish_non_exhaustive()
    }
}

impl Default for UuidV7Source {
    fn default() -> Self {
        UuidV7Source::new(Arc::new(SystemClock))
    }
}

impl IdSource for UuidV7Source {
    fn next_id(&self) -> Id {
        let ms = self.clock.now_millis() as u64;
        let mut id = [0u8; 16];
        id[..6].copy_from_slice(&ms.to_be_bytes()[2..]);
        // Without random bytes the IDs still grow by one each: unique, not unguessable.
        let _ = getrandom::fill(&mut id[6..]);
        id[6] = 0x70 | (id[6] & 0x0f); // version 7
        id[8] = 0x80 | (id[8] & 0x3f); // variant 10
        let mut id = Id(id);
        let mut last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        if id <= *last {
            id = last.next_v7();
        }
        *last = id;
        id
    }
}
