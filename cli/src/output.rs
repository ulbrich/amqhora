//! What a command reports: text or one JSON document on stdout, and errors
//! on stderr with a code.

use std::io::{self, Write};

use serde_json::{Value, json};

/// The result of a command that succeeded.
pub enum Report {
    /// Text for people and the same as one JSON document.
    Done { text: String, json: Value },
    /// The command wrote content to stdout itself (`cat`, `cp` to `host:-`).
    Streamed,
}

impl Report {
    pub fn new(text: impl Into<String>, json: Value) -> Report {
        Report::Done { text: text.into(), json }
    }
}

/// Prints a report: the text, or the JSON document on one line.
pub fn print(as_json: bool, text: &str, value: &Value) {
    let mut out = io::stdout().lock();
    let written = if as_json {
        writeln!(out, "{value}")
    } else if text.is_empty() || text.ends_with('\n') {
        write!(out, "{text}")
    } else {
        writeln!(out, "{text}")
    };
    // a closed pipe (`| head`) is not an error of the command
    let _ = written.and_then(|_| out.flush());
}

/// A failed command: a code and a message. The codes of the format are the
/// library's (`NOT_FOUND`, `NAME_TAKEN`, `LOCKED`, …); the command line adds
/// its own for what the format does not cover (see `cli/README.md`).
#[derive(Debug)]
pub struct Failure {
    pub code: String,
    pub message: String,
}

impl Failure {
    pub fn new(code: &str, message: impl Into<String>) -> Failure {
        Failure { code: code.to_string(), message: message.into() }
    }

    /// The same failure, with the path it is about in front of the message.
    pub fn at(mut self, path: &str) -> Failure {
        self.message = format!("{}: {}", shown(path), self.message);
        self
    }

    /// The same failure with every node ID in its message replaced by the
    /// node's path (`/` for the root), which says more to a person. An ID
    /// whose node cannot be found stays as it is.
    pub fn with_paths(mut self, c: &amqhora::Container) -> Failure {
        let mut out = String::with_capacity(self.message.len());
        let mut rest = self.message.as_str();
        while let Some(i) = uuid_at(rest) {
            out.push_str(&rest[..i]);
            let text = &rest[i..i + 36];
            match amqhora::Id::parse(text).and_then(|id| c.path_of(id)) {
                Ok(path) => out.push_str(&shown(&path)),
                Err(_) => out.push_str(text),
            }
            rest = &rest[i + 36..];
        }
        out.push_str(rest);
        self.message = out;
        self
    }

    /// Writes the failure to stderr.
    pub fn print(&self, as_json: bool) {
        let mut err = io::stderr().lock();
        let _ = if as_json {
            writeln!(err, "{}", json!({"error": {"code": self.code, "message": self.message}}))
        } else {
            writeln!(err, "amqhora: {}: {}", self.code, self.message)
        };
    }
}

impl From<amqhora::Error> for Failure {
    fn from(e: amqhora::Error) -> Failure {
        use amqhora::Error as E;
        let code = match &e {
            E::Format { code, message } => return Failure::new(code.as_str(), message.clone()),
            E::Io(io) => return Failure::from(io),
            E::Sqlite(_) => "SQLITE",
            E::InvalidArgument(_) => "INVALID_ARGUMENT",
            E::ContentChanged => "CONTENT_CHANGED",
            _ => "INTERNAL",
        };
        let text = e.to_string();
        Failure::new(code, text.strip_prefix("amqhora: ").unwrap_or(&text))
    }
}

impl From<&io::Error> for Failure {
    fn from(e: &io::Error) -> Failure {
        if let Some(inner) = amqhora::Error::from_io(e) {
            // an error of a content reader: the library's, inside an io::Error
            return match inner {
                amqhora::Error::Format { code, message } => Failure::new(code.as_str(), message.clone()),
                other => Failure::new("CONTENT_CHANGED", other.to_string()),
            };
        }
        let code = match e.kind() {
            io::ErrorKind::AlreadyExists => "EXISTS",
            _ => "IO",
        };
        Failure::new(code, e.to_string())
    }
}

impl From<io::Error> for Failure {
    fn from(e: io::Error) -> Failure {
        Failure::from(&e)
    }
}

/// A container path as messages show it: with a leading `/`.
pub fn shown(path: &str) -> String {
    if path.starts_with('/') { path.to_string() } else { format!("/{path}") }
}

/// Unix milliseconds as ISO 8601 in UTC, e.g. `2026-12-11T09:30:00.000Z`.
pub fn iso(ms: i64) -> String {
    let secs = ms.div_euclid(1000);
    let millis = ms.rem_euclid(1000);
    let days = secs.div_euclid(86_400);
    let rest = secs.rem_euclid(86_400);
    // days since 1970-01-01 to a date of the proleptic Gregorian calendar
    // (Howard Hinnant's civil_from_days)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{millis:03}Z", rest / 3600, rest % 3600 / 60, rest % 60)
}

/// Exits with a usage error (exit code 2), as clap does.
pub fn usage(message: &str) -> ! {
    use clap::CommandFactory;
    crate::args::Cli::command().error(clap::error::ErrorKind::InvalidValue, message).exit()
}

impl Failure {
    /// The same failure, with a local path in front of the message.
    pub fn local(mut self, path: &std::path::Path) -> Failure {
        self.message = format!("{}: {}", path.display(), self.message);
        self
    }
}

/// Where the first UUID-shaped text (8-4-4-4-12 hex digits) starts in `s`.
fn uuid_at(s: &str) -> Option<usize> {
    let b = s.as_bytes();
    (0..b.len().saturating_sub(35)).find(|&i| {
        b[i..i + 36]
            .iter()
            .enumerate()
            .all(|(j, c)| if [8, 13, 18, 23].contains(&j) { *c == b'-' } else { c.is_ascii_hexdigit() })
    })
}

#[cfg(test)]
mod tests {
    use super::iso;

    #[test]
    fn iso_dates() {
        assert_eq!(iso(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(iso(951_782_400_123), "2000-02-29T00:00:00.123Z");
        assert_eq!(iso(1_796_985_000_000), "2026-12-11T10:30:00.000Z");
        assert_eq!(iso(-1), "1969-12-31T23:59:59.999Z");
    }
}
