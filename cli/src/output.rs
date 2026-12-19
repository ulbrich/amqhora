//! What a command reports: text or one JSON document on stdout, and errors
//! on stderr with a code.

use std::io::{self, Write};

use serde::Serialize;
use serde_json::Value;

/// The result of a command that succeeded.
pub enum Report {
    /// Text for people and the same as one JSON document.
    Done { text: String, json: Value },
    /// The command wrote content to stdout itself (`cat`, `cp` to `host:-`).
    Streamed,
    /// A report that ends in a failure (`verify`): the report is printed
    /// on stdout as for [`Report::Done`], then the failure on stderr.
    Failed { text: String, json: Value, failure: Failure },
}

impl Report {
    /// The text and the JSON document of `report`, a typed report of the
    /// command (its fields in the order of their names).
    pub fn new(text: impl Into<String>, report: &impl Serialize) -> Result<Report, Failure> {
        let json = serde_json::to_value(report)
            .map_err(|e| Failure::new(ErrorCode::Internal, format!("the report cannot be written as JSON: {e}")))?;
        Ok(Report::Done { text: text.into(), json })
    }

    /// The report of [`Report::new`], ending in `failure` if there is one.
    pub fn ending(
        text: impl Into<String>,
        report: &impl Serialize,
        failure: Option<Failure>,
    ) -> Result<Report, Failure> {
        match (Report::new(text, report)?, failure) {
            (Report::Done { text, json }, Some(failure)) => Ok(Report::Failed { text, json, failure }),
            (report, _) => Ok(report),
        }
    }
}

/// An error as `--json` writes it to stderr.
#[derive(Serialize)]
struct ErrorDocument<'a> {
    error: ErrorBody<'a>,
}

#[derive(Serialize)]
struct ErrorBody<'a> {
    code: &'static str,
    message: &'a str,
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

/// Why a command failed: a code of the format, the library's, or one the
/// command line adds for what the format does not cover (see
/// `cli/README.md`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ErrorCode {
    /// A code of the format: `NOT_FOUND`, `NAME_TAKEN`, `LOCKED`, …
    Format(amqhora::Code),
    /// Wrong usage, as clap reports it: exit code 2.
    Usage,
    /// A local file, or the container for `init`, exists.
    Exists,
    /// A folder or local directory without `-r`.
    IsAFolder,
    /// `rmdir` of a folder that is not empty.
    NotEmpty,
    /// `cp` within the container onto the source itself.
    SameFile,
    /// A local file or the container file cannot be read or written.
    Io,
    /// An option the library refuses.
    InvalidArgument,
    /// An archive to import is damaged or not supported.
    DamagedArchive,
    /// A name cannot be exported to a folder of the file system.
    UnportableName,
    /// An export would need ZIP64.
    TooLargeForZip,
    /// A signature was discarded: the container changed while signing.
    Signing,
    /// The signer failed.
    Signer,
    /// A key file is not a key the command line can use.
    InvalidKey,
    /// The passphrase of a key is wrong.
    WrongPassphrase,
    /// `verify` found a signature that is not valid.
    InvalidSignature,
    /// `verify --public-key` found no valid signature by a trusted key.
    NoTrustedSignature,
    /// `check` or `repair` found problems.
    ProblemsFound,
    /// `diff` of a version that is not text.
    NotText,
    /// A path names several nodes in the trash.
    Ambiguous,
    /// `mcp --read-only` was asked to write.
    ReadOnly,
    /// The library's errors outside the format.
    Sqlite,
    ContentChanged,
    Internal,
}

impl ErrorCode {
    /// The code as the command line prints it.
    pub fn as_str(self) -> &'static str {
        match self {
            ErrorCode::Format(code) => code.as_str(),
            ErrorCode::Usage => "USAGE",
            ErrorCode::Exists => "EXISTS",
            ErrorCode::IsAFolder => "IS_A_FOLDER",
            ErrorCode::NotEmpty => "NOT_EMPTY",
            ErrorCode::SameFile => "SAME_FILE",
            ErrorCode::Io => "IO",
            ErrorCode::InvalidArgument => "INVALID_ARGUMENT",
            ErrorCode::DamagedArchive => "DAMAGED_ARCHIVE",
            ErrorCode::UnportableName => "UNPORTABLE_NAME",
            ErrorCode::TooLargeForZip => "TOO_LARGE_FOR_ZIP",
            ErrorCode::Signing => "SIGNING",
            ErrorCode::Signer => "SIGNER",
            ErrorCode::InvalidKey => "INVALID_KEY",
            ErrorCode::WrongPassphrase => "WRONG_PASSPHRASE",
            ErrorCode::InvalidSignature => "INVALID_SIGNATURE",
            ErrorCode::NoTrustedSignature => "NO_TRUSTED_SIGNATURE",
            ErrorCode::ProblemsFound => "PROBLEMS_FOUND",
            ErrorCode::NotText => "NOT_TEXT",
            ErrorCode::Ambiguous => "AMBIGUOUS",
            ErrorCode::ReadOnly => "READ_ONLY",
            ErrorCode::Sqlite => "SQLITE",
            ErrorCode::ContentChanged => "CONTENT_CHANGED",
            ErrorCode::Internal => "INTERNAL",
        }
    }

    /// The exit code of a command that fails with it.
    pub fn exit_code(self) -> u8 {
        if self == ErrorCode::Usage { 2 } else { 1 }
    }
}

impl From<amqhora::Code> for ErrorCode {
    fn from(code: amqhora::Code) -> ErrorCode {
        ErrorCode::Format(code)
    }
}

/// A failed command: a code, a message, and the node it is about if the
/// library named one.
#[derive(Debug)]
pub struct Failure {
    pub code: ErrorCode,
    pub message: String,
    subject: Option<amqhora::Id>,
    /// The message says where already: [`Failure::at`] adds no path.
    located: bool,
}

impl Failure {
    pub fn new(code: impl Into<ErrorCode>, message: impl Into<String>) -> Failure {
        Failure { code: code.into(), message: message.into(), subject: None, located: false }
    }

    /// A usage error: exit code 2, reported as clap reports its own.
    pub fn usage(message: impl Into<String>) -> Failure {
        Failure::new(ErrorCode::Usage, message)
    }

    /// The same failure, with the path it is about in front of the message.
    pub fn at(mut self, path: &str) -> Failure {
        if !self.located {
            self.message = format!("{}: {}", shown(path), self.message);
        }
        self
    }

    /// The same failure, whose message needs no container path in front:
    /// one about a secret, such as a wrong password, which no path caused.
    pub fn located(mut self) -> Failure {
        self.located = true;
        self
    }

    /// The same failure, with a local path in front of the message.
    pub fn local(mut self, path: &std::path::Path) -> Failure {
        self.message = format!("{}: {}", path.display(), self.message);
        self
    }

    /// The same failure, with a path on the host in front of the message,
    /// written as the command line takes it (`host:PATH`).
    pub fn host(mut self, path: &std::path::Path) -> Failure {
        self.message = format!("host:{}: {}", path.display(), self.message);
        self
    }

    /// The same failure with every node ID in its message replaced by the
    /// node's path (`/` for the root), which says more to a person: the
    /// subject the library named, and any other ID of a node the message
    /// holds (`no node of that name in <ID>` names the folder looked in).
    /// An ID that names no node (a version's, a key's) stays as it is, and
    /// so does the ID of a sealed name shown as `?<ID>`.
    pub fn with_paths(mut self, c: &amqhora::Container) -> Failure {
        let mut ids: Vec<amqhora::Id> = self.subject.into_iter().collect();
        ids.extend(ids_in(&self.message));
        ids.dedup();
        for id in ids {
            let Ok(path) = crate::paths::path_of(c, id) else { continue };
            let id = id.to_string();
            let mut out = String::with_capacity(self.message.len());
            let mut rest = self.message.as_str();
            while let Some(at) = rest.find(&id) {
                out.push_str(&rest[..at]);
                // `?<ID>` is how a sealed name shows while locked
                out.push_str(if rest[..at].ends_with('?') { &id } else { &path });
                rest = &rest[at + id.len()..];
            }
            out.push_str(rest);
            self.message = out;
        }
        self
    }

    /// Writes the failure to stderr.
    pub fn print(&self, as_json: bool) {
        if self.code == ErrorCode::Usage && !as_json {
            use clap::CommandFactory;
            let _ = crate::args::Cli::command().error(clap::error::ErrorKind::InvalidValue, &self.message).print();
            return;
        }
        let mut err = io::stderr().lock();
        let _ = if as_json {
            let doc = ErrorDocument { error: ErrorBody { code: self.code.as_str(), message: &self.message } };
            match serde_json::to_string(&doc) {
                Ok(line) => writeln!(err, "{line}"),
                Err(e) => writeln!(err, "amqhora: INTERNAL: {e}"),
            }
        } else {
            writeln!(err, "amqhora: {}: {}", self.code.as_str(), self.message)
        };
    }
}

impl From<amqhora::Error> for Failure {
    fn from(e: amqhora::Error) -> Failure {
        use amqhora::Error as E;
        let code = match &e {
            E::Format { code, .. } => ErrorCode::Format(*code),
            E::Io(io) => return Failure::io(io),
            E::Sqlite(_) => ErrorCode::Sqlite,
            E::InvalidArgument(_) => ErrorCode::InvalidArgument,
            E::ContentChanged => ErrorCode::ContentChanged,
            E::DamagedArchive(_) => ErrorCode::DamagedArchive,
            E::UnportableName(_) => ErrorCode::UnportableName,
            E::TooLargeForZip(_) => ErrorCode::TooLargeForZip,
            E::Signing(_) => ErrorCode::Signing,
            E::Signer(_) => ErrorCode::Signer,
            _ => ErrorCode::Internal,
        };
        let message = match &e {
            E::Format { message, .. } => message.clone(),
            _ => e.to_string(),
        };
        Failure { code, message, subject: e.subject(), located: false }
    }
}

impl From<io::Error> for Failure {
    /// An I/O error, or the library's error inside one (a content reader's).
    fn from(e: io::Error) -> Failure {
        match amqhora::Error::from(e) {
            amqhora::Error::Io(e) => Failure::io(&e),
            other => Failure::from(other),
        }
    }
}

impl Failure {
    /// An error of the file system.
    fn io(e: &io::Error) -> Failure {
        let code = match e.kind() {
            io::ErrorKind::AlreadyExists => ErrorCode::Exists,
            _ => ErrorCode::Io,
        };
        Failure::new(code, e.to_string())
    }
}

/// The IDs in `text`: words of 36 characters in the form of a UUID
/// (`8-4-4-4-12` hex digits), in the order they appear.
fn ids_in(text: &str) -> Vec<amqhora::Id> {
    let b = text.as_bytes();
    let mut ids = Vec::new();
    let mut i = 0;
    while i + 36 <= b.len() {
        let word = &b[i..i + 36];
        let shaped = word.iter().enumerate().all(|(k, c)| match k {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => c.is_ascii_hexdigit(),
        });
        let alone = |j: Option<&u8>| !j.is_some_and(|c| c.is_ascii_alphanumeric() || *c == b'-');
        if shaped
            && alone(i.checked_sub(1).and_then(|j| b.get(j)))
            && alone(b.get(i + 36))
            && let Ok(id) = std::str::from_utf8(word).unwrap_or_default().parse()
        {
            ids.push(id);
            i += 36;
        } else {
            i += 1;
        }
    }
    ids
}

/// A path argument as messages show it: a container path with a leading
/// `/`; a `host:` or `ssh:` location as given, since it is no container
/// path.
pub fn shown(path: &str) -> String {
    use crate::paths::Location;
    // an ID stays one: [`Failure::with_paths`] puts the node's path for it
    if path.starts_with('/')
        || path.parse::<amqhora::Id>().is_ok()
        || matches!(crate::paths::locate(path), Ok(Location::Host(_) | Location::Ssh(_)))
    {
        path.to_string()
    } else {
        format!("/{path}")
    }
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

#[cfg(test)]
mod tests {
    use super::{ErrorCode, Failure, iso};

    // The library's errors inside a reader's io::Error keep their kind:
    // only a broken rule of the format has its code, and only
    // ContentChanged is CONTENT_CHANGED.
    #[test]
    fn errors_inside_io_errors() {
        let inside = |e: amqhora::Error| Failure::from(std::io::Error::other(e)).code;
        assert_eq!(inside(amqhora::Error::InvalidArgument("x".into())), ErrorCode::InvalidArgument);
        assert_eq!(inside(amqhora::Error::Internal("x".into())), ErrorCode::Internal);
        assert_eq!(inside(amqhora::Error::ContentChanged), ErrorCode::ContentChanged);
        let io = std::io::Error::new(std::io::ErrorKind::AlreadyExists, "there");
        assert_eq!(inside(amqhora::Error::Io(io)), ErrorCode::Exists);
        assert_eq!(Failure::from(std::io::Error::other("plain")).code, ErrorCode::Io);
    }

    // The library's errors of archives and signing have codes of their own.
    #[test]
    fn library_errors_outside_the_format() {
        use amqhora::Error as E;
        let code = |e: E| Failure::from(e).code.as_str();
        assert_eq!(code(E::DamagedArchive("x".into())), "DAMAGED_ARCHIVE");
        assert_eq!(code(E::UnportableName("x".into())), "UNPORTABLE_NAME");
        assert_eq!(code(E::TooLargeForZip("x".into())), "TOO_LARGE_FOR_ZIP");
        assert_eq!(code(E::Signing("x".into())), "SIGNING");
        assert_eq!(code(E::Signer("x".into())), "SIGNER");
        assert_eq!(code(E::Internal("x".into())), "INTERNAL");
    }

    // Words shaped like UUIDs, alone: not inside a longer word.
    #[test]
    fn ids_in_messages() {
        let id = "01a2866c-9d09-7ab6-b790-736fc330ca74";
        assert_eq!(super::ids_in(&format!("in {id}, and ?{id}")).len(), 2);
        assert!(super::ids_in(&format!("x{id}")).is_empty());
        assert!(super::ids_in(&format!("{id}-1")).is_empty());
        assert!(super::ids_in("no node of that name in /Docs").is_empty());
    }

    #[test]
    fn iso_dates() {
        assert_eq!(iso(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(iso(951_782_400_123), "2000-02-29T00:00:00.123Z");
        assert_eq!(iso(1_796_985_000_000), "2026-12-11T10:30:00.000Z");
        assert_eq!(iso(-1), "1969-12-31T23:59:59.999Z");
    }
}
