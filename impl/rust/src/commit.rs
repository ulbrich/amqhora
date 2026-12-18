//! Group commit: the writes of several threads on one container share one
//! commit, and so one sync of the disk.
//!
//! A commit costs a sync: microseconds where the drive's cache absorbs it,
//! milliseconds where it does not (`OpenOptions::full_sync`, or a disk
//! without a cache). Writes on one container run one at a time behind its
//! lock, so without grouping, threads that write at the same time wait for
//! one sync each.
//!
//! A write that finishes while other writes are coming (waiting for the
//! lock, or still reading their content) leaves its transaction open for
//! them. Each write runs in a savepoint of it, so a write that fails rolls
//! back only itself. The last write of a group commits, or any other call
//! that takes the lock, or a write of the group that has waited as long as
//! a commit takes; the writes of the group return only then: a write that
//! returns is committed, as before. If the commit fails, every write of the
//! group fails. A read through the library's own connection sees only
//! committed state, since it commits an open group first.
//!
//! A write that fails while others are in its group commits them first: its
//! checks saw their changes, so its error holds only if they commit, and it
//! returns the commit's error if they do not. If SQLite rolls back the whole
//! transaction after a failed statement (it may on `SQLITE_FULL`, `IOERR`,
//! `BUSY`, `NOMEM` or `INTERRUPT`), the group fails at once.

use std::collections::VecDeque;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use crate::container::{Container, Inner};
use crate::error::{Db, Error, Result};

/// Numbers the threads that take a container's lock, from 1.
static THREADS: AtomicU64 = AtomicU64::new(0);

thread_local! {
    static THREAD: u64 = THREADS.fetch_add(1, Ordering::Relaxed) + 1;
}

/// The number of the calling thread.
pub(crate) fn thread_number() -> u64 {
    THREAD.with(|t| *t)
}

/// The most writes one commit takes.
const MAX_GROUP: usize = 64;

/// How many failed commits are remembered for the writes waiting on them.
const FAILURES_KEPT: usize = 64;

/// The longest a write waits for others to join its group before it
/// commits the group itself, whatever commits cost.
const MAX_WAIT: Duration = Duration::from_millis(10);

/// The group commit state of a container, outside its lock.
#[derive(Default)]
pub(crate) struct Groups {
    /// Threads about to take the lock to write.
    waiting: AtomicUsize,
    /// Writes reading their content, which take the lock to write next.
    coming: AtomicUsize,
    /// How long a commit takes, in nanoseconds: a moving average.
    commit_ns: AtomicU64,
    /// The number of the last group begun.
    begun: AtomicU64,
    /// The thread (`thread_number`) that runs the callback of a
    /// `write_from_with` or `create_file_from_with`, 0 if none does.
    pub(crate) then_thread: AtomicU64,
    /// Whether that callback called the container.
    pub(crate) then_called: AtomicBool,
    /// Writes and commits so far, for the tests.
    writes: AtomicU64,
    commits: AtomicU64,
    settled: Mutex<Settled>,
    done: Condvar,
}

/// Which groups are committed or failed.
#[derive(Default)]
struct Settled {
    /// Every group up to this one is settled.
    through: u64,
    /// The recent groups whose commit failed, with the error.
    failed: VecDeque<(u64, Error)>,
}

/// The open group of a container, inside its lock.
pub(crate) struct OpenGroup {
    number: u64,
    /// The writes in it that succeeded.
    members: usize,
}

/// A write that reads its content before it writes: other writes leave
/// their group open for it. Dropping it, or [`Container::grouped_after`],
/// ends that.
pub(crate) struct Coming<'a>(&'a Groups);

impl Drop for Coming<'_> {
    fn drop(&mut self) {
        self.0.coming.fetch_sub(1, Ordering::SeqCst);
    }
}

impl Groups {
    /// A write that is coming.
    pub(crate) fn coming(&self) -> Coming<'_> {
        self.coming.fetch_add(1, Ordering::SeqCst);
        Coming(self)
    }

    fn publish(&self, number: u64, failure: Option<Error>) {
        let mut s = self.settled.lock().unwrap_or_else(PoisonError::into_inner);
        s.through = s.through.max(number);
        if let Some(e) = failure {
            s.failed.push_back((number, e));
            if s.failed.len() > FAILURES_KEPT {
                s.failed.pop_front();
            }
        }
        self.done.notify_all();
    }

    /// How long a write waits for its group's commit before it commits
    /// the group itself: as long as a commit takes, so that waiting costs
    /// at most what one more commit would.
    fn patience(&self) -> Duration {
        Duration::from_nanos(self.commit_ns.load(Ordering::Relaxed)).clamp(Duration::from_micros(50), MAX_WAIT)
    }

    /// Waits up to `limit` for group `number` to be settled: `None` if it
    /// is not yet, else its commit's error, if any.
    fn wait(&self, number: u64, limit: Duration) -> Option<Result<()>> {
        let deadline = Instant::now() + limit;
        let mut s = self.settled.lock().unwrap_or_else(PoisonError::into_inner);
        while s.through < number {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return None;
            }
            s = self.done.wait_timeout(s, left).unwrap_or_else(PoisonError::into_inner).0;
        }
        Some(match s.failed.iter().find(|(n, _)| *n == number) {
            Some((_, e)) => Err(e.duplicate()),
            None => Ok(()),
        })
    }
}

impl Container {
    /// Takes the container's lock, after committing a group that is open:
    /// whoever takes the lock then sees only committed state and may begin
    /// a transaction. A panic inside an operation rolled its transaction
    /// back, so a poisoned lock is safe to take.
    pub(crate) fn guard(&self) -> Result<MutexGuard<'_, Inner>> {
        let mut inner = self.guard_joining()?;
        // a failed commit fails the writes of the group, which learn it
        let _ = self.settle(&mut inner);
        Ok(inner)
    }

    /// Takes the container's lock without committing an open group, for
    /// work that may run inside it: the checks a write makes before it
    /// reads its content, and the temporary tables it stages content in.
    ///
    /// Fails with [`Error::InvalidArgument`] on the thread that runs the
    /// callback of a `write_from_with`: the callback runs under the lock,
    /// so it would wait for itself. A group whose transaction SQLite rolled
    /// back (on `SQLITE_FULL`, `IOERR`, `BUSY`, `NOMEM` or `INTERRUPT` it may)
    /// fails at once: the next write would otherwise run outside a
    /// transaction and commit on its own.
    pub(crate) fn guard_joining(&self) -> Result<MutexGuard<'_, Inner>> {
        let then = self.groups.then_thread.load(Ordering::SeqCst);
        if then != 0 && then == thread_number() {
            self.groups.then_called.store(true, Ordering::SeqCst);
            return Err(Error::InvalidArgument(
                "the function of write_from_with or create_file_from_with called its container, whose lock it runs \
                 under"
                    .into(),
            ));
        }
        let mut inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        if inner.group.is_some() && inner.conn.is_autocommit() {
            let _ = self.settle(&mut inner);
        }
        Ok(inner)
    }

    /// Runs `body` as one write: in a savepoint of the open group, or of a
    /// new one. Returns once the write is committed, with what `body`
    /// returned, or with the commit's error.
    pub(crate) fn grouped<T>(&self, body: impl FnOnce(&Inner) -> Result<T>) -> Result<T> {
        self.grouped_after(None, body)
    }

    /// [`Container::grouped`] for a write that was `coming` until now.
    pub(crate) fn grouped_after<T>(
        &self,
        coming: Option<Coming<'_>>,
        body: impl FnOnce(&Inner) -> Result<T>,
    ) -> Result<T> {
        self.groups.waiting.fetch_add(1, Ordering::SeqCst);
        drop(coming);
        let inner = self.guard_joining();
        self.groups.waiting.fetch_sub(1, Ordering::SeqCst);
        let mut inner = inner?;
        let number = match &inner.group {
            Some(g) => g.number,
            None => {
                inner.conn.execute_batch("BEGIN IMMEDIATE").db()?;
                if let Err(e) = inner.forget_stale_key() {
                    let _ = inner.conn.execute_batch("ROLLBACK");
                    return Err(e);
                }
                let number = self.groups.begun.fetch_add(1, Ordering::SeqCst) + 1;
                inner.group = Some(OpenGroup { number, members: 0 });
                number
            }
        };
        let outcome = match inner.conn.execute_batch("SAVEPOINT amqhora_write").db() {
            Ok(()) => {
                let outcome = catch_unwind(AssertUnwindSafe(|| body(&inner)));
                let kept =
                    matches!(outcome, Ok(Ok(_))) && inner.conn.execute_batch("RELEASE amqhora_write").db().is_ok();
                if !kept {
                    let _ = inner.conn.execute_batch("ROLLBACK TO amqhora_write; RELEASE amqhora_write");
                }
                match outcome {
                    Ok(Ok(v)) if kept => Ok(v),
                    Ok(Ok(_)) => Err(Error::Internal("a savepoint did not release".into())),
                    Ok(Err(e)) => Err(e),
                    Err(panic) => {
                        // the others in the group must not wait for a write that is gone
                        let _ = self.settle(&mut inner);
                        drop(inner);
                        resume_unwind(panic);
                    }
                }
            }
            Err(e) => Err(e),
        };
        // SQLite rolled back the whole transaction, the others' writes with
        // it: the group fails at once
        let broken = inner.group.is_some() && inner.conn.is_autocommit();
        let members = match &mut inner.group {
            Some(g) => {
                g.members += usize::from(outcome.is_ok());
                g.members
            }
            None => 0,
        };
        if outcome.is_err() && !broken && members > 0 {
            // its checks saw the writes of the others, not yet committed:
            // its error holds only if they commit; if not, it fails with them
            let committed = self.settle(&mut inner);
            drop(inner);
            committed?;
            return outcome;
        }
        let others = self.groups.waiting.load(Ordering::SeqCst) + self.groups.coming.load(Ordering::SeqCst);
        // a group without a write in it has nobody to commit it later
        if !broken && members > 0 && members < MAX_GROUP && others > 0 {
            // a write that comes commits, or whoever takes the lock after it,
            // or a write of the group that waited long enough
            drop(inner);
            let value = outcome?;
            self.wait_for(number)?;
            return Ok(value);
        }
        let committed = self.settle(&mut inner);
        drop(inner);
        let value = outcome?;
        committed.map(|()| value)
    }

    /// Waits for the commit of group `number`; if it takes longer than a
    /// commit, commits it.
    fn wait_for(&self, number: u64) -> Result<()> {
        loop {
            if let Some(r) = self.groups.wait(number, self.groups.patience()) {
                return r;
            }
            let mut inner = self.guard_joining()?;
            if inner.group.as_ref().is_some_and(|g| g.number == number) {
                let _ = self.settle(&mut inner);
            }
        }
    }

    /// Commits the open group, if there is one, and lets its writes return.
    fn settle(&self, inner: &mut Inner) -> Result<()> {
        let Some(group) = inner.group.take() else { return Ok(()) };
        let started = Instant::now();
        let committed = inner.conn.execute_batch("COMMIT").db();
        let took = u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX);
        let average = self.groups.commit_ns.load(Ordering::Relaxed);
        let average = if average == 0 { took } else { average - average / 8 + took / 8 };
        self.groups.commit_ns.store(average, Ordering::Relaxed);
        if committed.is_err() && !inner.conn.is_autocommit() {
            let _ = inner.conn.execute_batch("ROLLBACK");
        }
        self.groups.commits.fetch_add(1, Ordering::Relaxed);
        self.groups.writes.fetch_add(group.members as u64, Ordering::Relaxed);
        self.groups.publish(group.number, committed.as_ref().err().map(Error::duplicate));
        committed
    }

    /// Makes writes wait `d` for their group's commit before they commit it
    /// themselves (at most `MAX_WAIT`), as if commits took that long.
    #[cfg(test)]
    pub(crate) fn assume_commits_take(&self, d: Duration) {
        self.groups.commit_ns.store(u64::try_from(d.as_nanos()).unwrap_or(u64::MAX), Ordering::Relaxed);
    }

    /// How many writes succeeded through [`Container::grouped`] so far, and in
    /// how many commits.
    #[cfg(any(test, feature = "testing"))]
    #[doc(hidden)]
    pub fn group_commits(&self) -> (u64, u64) {
        (self.groups.writes.load(Ordering::Relaxed), self.groups.commits.load(Ordering::Relaxed))
    }

    /// Runs `body` in a read transaction, or inside the open group: for the
    /// checks a write makes before it reads its content, which it makes
    /// again when it commits. If `body` fails inside the group, the group is
    /// committed first, so that the error holds against committed state: if
    /// the commit fails, `body` runs again, in a read transaction.
    pub(crate) fn view_joining<T>(&self, body: impl Fn(&Inner) -> Result<T>) -> Result<T> {
        let mut inner = self.guard_joining()?;
        if inner.group.is_none() {
            return inner.transaction(false, body);
        }
        match body(&inner) {
            Err(e) if self.settle(&mut inner).is_ok() => Err(e),
            // the checks saw writes of the group that are gone: check again
            Err(_) => inner.transaction(false, body),
            ok => ok,
        }
    }
}
