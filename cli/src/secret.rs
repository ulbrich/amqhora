//! Secrets the command line asks for, such as a key's passphrase: from a
//! file, else from a prompt on the terminal without echo, never from an
//! argument value. The bytes are wiped when dropped.

use std::io::IsTerminal;
use std::path::Path;

use zeroize::Zeroizing;

use crate::output::Failure;

/// A secret from `file` (its first line, without the line break), else
/// typed at a prompt on the terminal if stdin is one; otherwise a usage
/// error with `missing` as its message.
pub fn read(file: Option<&Path>, prompt: &str, missing: &str) -> Result<Zeroizing<Vec<u8>>, Failure> {
    if let Some(path) = file {
        let bytes = crate::keys::read_small(path)?;
        let line = bytes.split(|&b| b == b'\n').next().unwrap_or_default();
        let line = line.strip_suffix(b"\r").unwrap_or(line);
        return Ok(Zeroizing::new(line.to_vec()));
    }
    if !std::io::stdin().is_terminal() {
        return Err(Failure::usage(missing));
    }
    // rpassword reads from the terminal itself (/dev/tty, CONIN$) without echo
    let typed = Zeroizing::new(rpassword::prompt_password(prompt).map_err(Failure::from)?);
    Ok(Zeroizing::new(typed.as_bytes().to_vec()))
}
