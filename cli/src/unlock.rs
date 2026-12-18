//! Unlocking the container (SPECIFICATION 2.11) when a command needs its
//! data key: with the password of `--password-file`, the unlock key of
//! `--unlock-key-file`, or a password typed at a prompt.
//!
//! Unlocking is lazy. Opening the container leaves it locked, and nothing
//! is read, derived or asked until a command meets something sealed:
//!
//! - [`need`]: the command cannot go on without the key (a sealed name on a
//!   path, sealed content, sealing). It unlocks with the secret given, else
//!   asks on the terminal (never in the MCP server), else fails with
//!   `LOCKED`.
//! - [`at_hand`]: the key would seal a new version of sealed content. It
//!   unlocks as `need` does, but without a way to unlock the version is
//!   written plain (the caller warns).
//! - [`want`]: the key would show more (sealed names, comments and authors
//!   in `ls`, `tree`, `stat`; sealed versions in `verify`). It unlocks only
//!   with a secret given by option or environment and never asks.
//!
//! The secrets are set once in `main` and kept here, so that the lookups of
//! every command can unlock without passing them around. A secret is tried
//! at most once per process; without one nothing is tried, so every
//! `LOCKED` says the same. The MCP server ([`never_ask`]) runs many calls in
//! one process and never asks: stdin is its protocol.

use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};

use amqhora::{Code, Container};

use crate::output::{ErrorCode, Failure};
use crate::{keys, secret};

/// Where the secret that unlocks the container comes from.
struct Secrets {
    password_file: Option<PathBuf>,
    unlock_key_file: Option<PathBuf>,
    /// The container as given, for the prompt.
    container: String,
}

static SECRETS: OnceLock<Secrets> = OnceLock::new();

/// Whether a secret was tried; a failed try is not repeated.
static TRIED: AtomicBool = AtomicBool::new(false);

/// Whether this process never asks on the terminal: the MCP server.
static NEVER_ASK: AtomicBool = AtomicBool::new(false);

/// What a `LOCKED` failure says about where the secret comes from.
const HOW: &str = "give --password-file FILE or --unlock-key-file FILE (or set AMQHORA_PASSWORD_FILE or \
                   AMQHORA_UNLOCK_KEY_FILE), or run amqhora on a terminal to be asked for the password";

/// What it says in the MCP server, which never asks.
const HOW_SERVER: &str = "the server holds no key; start it with --password-file FILE or --unlock-key-file FILE \
                          (or AMQHORA_PASSWORD_FILE or AMQHORA_UNLOCK_KEY_FILE)";

/// From now on, never ask on the terminal; a `LOCKED` names the server's
/// options. For `mcp`, whose stdin is the protocol.
pub fn never_ask() {
    NEVER_ASK.store(true, Ordering::SeqCst);
}

/// Sets the secrets of the global options; at most one of them.
pub fn init(password_file: Option<PathBuf>, unlock_key_file: Option<PathBuf>, container: &Path) -> Result<(), Failure> {
    if password_file.is_some() && unlock_key_file.is_some() {
        return Err(Failure::usage(
            "give only one of --password-file and --unlock-key-file (or of AMQHORA_PASSWORD_FILE and \
             AMQHORA_UNLOCK_KEY_FILE)",
        ));
    }
    let secrets = Secrets { password_file, unlock_key_file, container: container.display().to_string() };
    let _ = SECRETS.set(secrets);
    Ok(())
}

fn secrets() -> Option<&'static Secrets> {
    SECRETS.get()
}

/// Whether the container has a password or key and this connection does
/// not hold the data key.
fn locked(c: &Container) -> Result<bool, Failure> {
    Ok(!c.encryption().is_unlocked() && !c.encryption().keys()?.is_empty())
}

/// Unlocks the container if it is locked: with the secret given, else with
/// a password typed at a prompt if stdin is a terminal and this is not the
/// MCP server ([`never_ask`]), else `LOCKED`, its
/// message `reason` and how to give a secret. A container without any key
/// is left as it is: the operation reports `NOT_ENCRYPTED` itself. A wrong
/// password or key is the library's `WRONG_KEY`.
pub fn need(c: &Container, reason: &str) -> Result<(), Failure> {
    if !locked(c)? {
        return Ok(());
    }
    unlock(c, reason).map_err(|f| if f.code == ErrorCode::Format(Code::Locked) { f } else { f.located() })
}

/// Whether the data key is at hand: the container is unlocked, or [`need`]
/// unlocks it (with the secret given, else a prompt on the terminal).
/// Where `need` fails with `LOCKED`, this is `false`; a wrong secret is
/// still an error. For "seal if unlocked, else plain" (`cp`, MCP `write`).
pub fn at_hand(c: &Container, reason: &str) -> Result<bool, Failure> {
    match need(c, reason) {
        Ok(()) => Ok(c.encryption().is_unlocked()),
        Err(f) if f.code == ErrorCode::Format(Code::Locked) => Ok(false),
        Err(f) => Err(f),
    }
}

/// [`need`] once the container is known to be locked.
fn unlock(c: &Container, reason: &str) -> Result<(), Failure> {
    let refused = |what: &str| {
        let reason = if reason.is_empty() { "the container is locked" } else { reason };
        Failure::new(Code::Locked, format!("{reason}; {what}"))
    };
    let s = secrets();
    let given = s.is_some_and(|s| s.password_file.is_some() || s.unlock_key_file.is_some());
    let never_ask = NEVER_ASK.load(Ordering::SeqCst);
    if !given && (never_ask || !std::io::stdin().is_terminal()) {
        // nothing to try: the same answer every time
        return Err(refused(if never_ask { HOW_SERVER } else { HOW }));
    }
    if TRIED.swap(true, Ordering::SeqCst) {
        return Err(refused("unlocking failed before"));
    }
    if let Some(path) = s.and_then(|s| s.unlock_key_file.as_deref()) {
        let key = keys::unlock_key(path)?;
        return c.encryption().unlock_with_key(&key[..]).map_err(|e| wrong(e, "the unlock key").local(path));
    }
    if let Some(path) = s.and_then(|s| s.password_file.as_deref()) {
        let password = secret::first_line(path)?;
        let text = secret::utf8(&password).map_err(|f| f.local(path))?;
        return c.encryption().unlock(text).map_err(|e| wrong(e, "the password").local(path));
    }
    let container = s.map_or("the container", |s| s.container.as_str());
    let Some(password) = secret::prompt(&format!("Password for {container}: "))? else {
        return Err(refused(HOW));
    };
    let text = secret::utf8(&password)?;
    c.encryption().unlock(text).map_err(|e| wrong(e, "the password"))
}

/// `WRONG_KEY` names what unlocked nothing; other errors stay.
fn wrong(e: amqhora::Error, what: &str) -> Failure {
    let mut f = Failure::from(e);
    if f.code == ErrorCode::Format(Code::WrongKey) {
        f.message = format!("{what} unlocks nothing in this container");
    }
    f
}

/// Unlocks the container if a secret is given by option or environment and
/// it is locked, as [`need`] does, but never asks. Returns whether the
/// container is unlocked now.
pub fn want(c: &Container) -> Result<bool, Failure> {
    let given = secrets().is_some_and(|s| s.password_file.is_some() || s.unlock_key_file.is_some());
    if !given || TRIED.load(Ordering::SeqCst) {
        return Ok(c.encryption().is_unlocked());
    }
    need(c, "")?;
    Ok(c.encryption().is_unlocked())
}

/// Runs the library call `f`; if it fails with `LOCKED` while the container
/// is locked, unlocks it as [`need`] does (with `reason`) and runs `f` once
/// more. A failed call of the library changes nothing, so running it again
/// is safe.
pub fn retry<T>(c: &Container, reason: &str, f: impl Fn() -> amqhora::Result<T>) -> Result<T, Failure> {
    match f() {
        Err(e) if e.is(Code::Locked) && locked(c)? => {
            need(c, reason)?;
            f().map_err(Failure::from)
        }
        result => result.map_err(Failure::from),
    }
}

/// [`retry`] that unlocks only as [`want`] does: without a secret given,
/// the call's `LOCKED` stays, as the inner result. The outer error is a
/// failure to unlock, such as a wrong password.
pub fn retry_if_given<T>(c: &Container, f: impl Fn() -> amqhora::Result<T>) -> Result<amqhora::Result<T>, Failure> {
    match f() {
        Err(e) if e.is(Code::Locked) && locked(c)? && want(c)? => Ok(f()),
        result => Ok(result),
    }
}
