//! Secrets the command line asks for, such as a key's passphrase or the
//! container's password: from a file, else from a prompt on the terminal
//! without echo, never from an argument value. The bytes are wiped when
//! dropped.

use std::io::IsTerminal;
use std::path::Path;

use zeroize::Zeroizing;

use crate::output::{ErrorCode, Failure};

/// A secret from `file` (its first line, without the line break), else
/// typed at a prompt on the terminal if stdin is one; otherwise a usage
/// error with `missing` as its message.
pub fn read(file: Option<&Path>, prompt_text: &str, missing: &str) -> Result<Zeroizing<Vec<u8>>, Failure> {
    if let Some(path) = file {
        return first_line(path);
    }
    prompt(prompt_text)?.ok_or_else(|| Failure::usage(missing))
}

/// The first line of the file `path`, without its line break (`\n` or
/// `\r\n`).
pub fn first_line(path: &Path) -> Result<Zeroizing<Vec<u8>>, Failure> {
    let bytes = crate::keys::read_small(path)?;
    let line = bytes.split(|&b| b == b'\n').next().unwrap_or_default();
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    Ok(Zeroizing::new(line.to_vec()))
}

/// A secret typed at a prompt on the terminal, without echo; `None` if
/// stdin is not a terminal.
pub fn prompt(text: &str) -> Result<Option<Zeroizing<Vec<u8>>>, Failure> {
    if !std::io::stdin().is_terminal() {
        return Ok(None);
    }
    // rpassword reads from the terminal itself (/dev/tty, CONIN$) without echo
    let typed = Zeroizing::new(rpassword::prompt_password(text).map_err(Failure::from)?);
    Ok(Some(Zeroizing::new(typed.as_bytes().to_vec())))
}

/// A new password: the first line of `file`, else typed twice at a prompt
/// on the terminal (both must be the same); otherwise a usage error.
pub fn new_password(file: Option<&Path>) -> Result<Zeroizing<Vec<u8>>, Failure> {
    if let Some(path) = file {
        return first_line(path);
    }
    let missing = || Failure::usage("no terminal to ask for the new password on: give --new-password-file FILE");
    let first = prompt("New password: ")?.ok_or_else(missing)?;
    let again = prompt("Repeat the new password: ")?.ok_or_else(missing)?;
    if first != again {
        return Err(Failure::usage("the two passwords differ; nothing changed"));
    }
    Ok(first)
}

/// A password as text: the library takes UTF-8 (`INVALID_KEY` otherwise).
pub fn utf8(password: &[u8]) -> Result<&str, Failure> {
    std::str::from_utf8(password).map_err(|_| Failure::new(ErrorCode::InvalidKey, "the password is not UTF-8"))
}

/// Asks on the terminal whether to go on; `None` if stdin is not a
/// terminal. Only `y` and `yes` (any case) agree.
pub fn confirm(question: &str) -> Result<Option<bool>, Failure> {
    use std::io::Write;
    if !std::io::stdin().is_terminal() {
        return Ok(None);
    }
    let mut err = std::io::stderr().lock();
    write!(err, "{question} [y/N] ").and_then(|_| err.flush()).map_err(Failure::from)?;
    let mut answer = String::new();
    std::io::stdin().read_line(&mut answer).map_err(Failure::from)?;
    Ok(Some(matches!(answer.trim().to_ascii_lowercase().as_str(), "y" | "yes")))
}
