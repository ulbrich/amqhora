//! Hooks for tests and benchmarks, with the `testing` feature; not part of
//! the stable API. Apps need none of them.
//!
//! [`OpenOptionsExt`] fixes the clock, the ID source, the random source and
//! the Argon2id cost of a container, so that the same steps give the same
//! bytes in every implementation (the conformance tests compare them).
//! [`Maintenance::dump`](crate::Maintenance::dump) gives the canonical state
//! the conformance tests compare, as a [`Dump`].

use std::sync::Arc;

use crate::options::{CreateOptions, OpenOptions};
use crate::sources::{Clock, IdSource, RandomSource};

pub use crate::dump::{
    Dump, DumpBlob, DumpExtension, DumpKey, DumpNode, DumpNodeProperty, DumpPreview, DumpProperty, DumpSignature,
    DumpTombstone, DumpVersion,
};

/// Fixes what a container takes its times, IDs and random bytes from, and
/// what new passwords cost. Implemented for [`OpenOptions`] and
/// [`CreateOptions`].
pub trait OpenOptionsExt: Sized {
    /// Sets the clock (default: [`SystemClock`](crate::SystemClock)).
    fn clock(self, clock: Arc<dyn Clock>) -> Self;

    /// Sets the source of new IDs (default:
    /// [`UuidV7Source`](crate::UuidV7Source) with the container's clock).
    /// Creating a container takes its first ID for the container's.
    fn id_source(self, ids: Arc<dyn IdSource>) -> Self;

    /// Sets the source of random bytes: data keys, salts and nonces (default:
    /// [`OsRandom`](crate::OsRandom)).
    fn random(self, random: Arc<dyn RandomSource>) -> Self;

    /// Sets the cost of new passwords: memory in KiB (8 to 1,048,576) and
    /// passes (1 to 16), the range every reader accepts (rule R10). The cost
    /// is stored with each password, so any reader can unlock; tests lower it
    /// to save time. A value out of range makes creating or opening fail
    /// with [`Error::InvalidArgument`](crate::Error::InvalidArgument).
    fn argon2(self, memory_kib: u32, passes: u32) -> Self;
}

impl OpenOptionsExt for OpenOptions {
    fn clock(mut self, clock: Arc<dyn Clock>) -> Self {
        self.clock = Some(clock);
        self
    }

    fn id_source(mut self, ids: Arc<dyn IdSource>) -> Self {
        self.ids = Some(ids);
        self
    }

    fn random(mut self, random: Arc<dyn RandomSource>) -> Self {
        self.random = Some(random);
        self
    }

    fn argon2(mut self, memory_kib: u32, passes: u32) -> Self {
        self.argon2 = Some((memory_kib, passes));
        self
    }
}

impl OpenOptionsExt for CreateOptions {
    fn clock(mut self, clock: Arc<dyn Clock>) -> Self {
        self.open = self.open.clock(clock);
        self
    }

    fn id_source(mut self, ids: Arc<dyn IdSource>) -> Self {
        self.open = self.open.id_source(ids);
        self
    }

    fn random(mut self, random: Arc<dyn RandomSource>) -> Self {
        self.open = self.open.random(random);
        self
    }

    fn argon2(mut self, memory_kib: u32, passes: u32) -> Self {
        self.open = self.open.argon2(memory_kib, passes);
        self
    }
}
