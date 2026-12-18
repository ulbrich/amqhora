//! The commands on the container's file: check, repair, compact,
//! clean-copy and backup.

use std::fs;
use std::path::{Path, PathBuf};

use amqhora::{CheckOptions, CleanCopyOptions, Container, OpenOptions, Problem};
use serde::Serialize;

use crate::args::{BackupArgs, CheckArgs, CleanCopyArgs};
use crate::content::{same_file, side_file, sync_folder_of, temporary_next_to};
use crate::output::{ErrorCode, Failure, Report};
use crate::unlock;

/// What `check` and `repair` report.
#[derive(Serialize)]
struct ProblemsReport {
    problems: Vec<ProblemReport>,
    ok: bool,
}

/// One problem of [`ProblemsReport`].
#[derive(Serialize)]
struct ProblemReport {
    kind: &'static str,
    detail: String,
}

/// The report of `check` or `repair`, ending in `PROBLEMS_FOUND` if there
/// is a problem.
fn problems(found: Vec<Problem>) -> Result<Report, Failure> {
    let text =
        if found.is_empty() { "no problems\n".to_string() } else { found.iter().map(|p| format!("{p}\n")).collect() };
    let failure = (!found.is_empty()).then(|| {
        let n = found.len();
        Failure::new(ErrorCode::ProblemsFound, format!("{n} problem{} found", if n == 1 { "" } else { "s" }))
    });
    let report = ProblemsReport {
        ok: found.is_empty(),
        problems: found.into_iter().map(|p| ProblemReport { kind: p.kind.as_str(), detail: p.detail }).collect(),
    };
    Report::ending(text, &report, failure)
}

/// The options of `check` and `repair`. Sealed content is checked only
/// while the container is unlocked, so a secret given unlocks it first.
fn options(c: &Container, a: &CheckArgs) -> Result<CheckOptions, Failure> {
    if a.content {
        unlock::want(c)?;
    }
    Ok(CheckOptions::new().content(a.content))
}

pub fn check(c: &Container, a: CheckArgs) -> Result<Report, Failure> {
    let options = options(c, &a)?;
    problems(c.maintenance().check(options)?)
}

pub fn repair(c: &Container, a: CheckArgs) -> Result<Report, Failure> {
    let options = options(c, &a)?;
    problems(c.maintenance().repair(options)?)
}

/// What `compact` reports.
#[derive(Serialize)]
struct CompactReport {
    freed: u64,
}

pub fn compact(c: &Container) -> Result<Report, Failure> {
    let freed = c.maintenance().compact()?;
    Report::new(format!("freed {freed} bytes"), &CompactReport { freed })
}

/// What `clean-copy` and `backup` report.
#[derive(Serialize)]
struct CopyReport {
    file: String,
    size: u64,
}

impl CopyReport {
    fn of(target: &Path) -> Result<Report, Failure> {
        let size = fs::metadata(target).map_err(|e| Failure::from(e).local(target))?.len();
        let report = CopyReport { file: target.display().to_string(), size };
        Report::new(format!("wrote {} ({size} bytes)", target.display()), &report)
    }
}

/// The checks of a new copy at `target`, before anything is written: not
/// the container `file` or one of its side files (`SAME_FILE`; SQLite
/// would read a stray journal as one to roll back), and nothing there yet
/// (`EXISTS`).
fn new_file(target: &Path, file: &Path) -> Result<(), Failure> {
    if same_file(target, file) {
        return Err(Failure::new(ErrorCode::SameFile, "is the container itself; nothing written").local(target));
    }
    if side_file(target, file) {
        return Err(
            Failure::new(ErrorCode::SameFile, "is a file of the container's own; nothing written").local(target)
        );
    }
    if fs::symlink_metadata(target).is_ok() {
        return Err(Failure::new(ErrorCode::Exists, "exists").local(target));
    }
    Ok(())
}

pub fn clean_copy(c: &Container, file: &Path, a: CleanCopyArgs) -> Result<Report, Failure> {
    new_file(&a.file, file)?;
    let options = CleanCopyOptions::new().history(a.history);
    // sealed values are copied as they are: no key is needed
    c.maintenance().clean_copy(&a.file, options).map_err(|e| Failure::from(e).local(&a.file))?;
    CopyReport::of(&a.file)
}

/// Writes a snapshot of the container with `VACUUM INTO` through a
/// connection of its own (`open_app_connection`), so that other processes
/// may go on using the container. The copy is made under a temporary name
/// next to the target, which holds an empty file meanwhile; it is switched
/// to journal mode `DELETE` (R6), opened as a container (rules R8 to R10)
/// and only then renamed into place. On failure nothing is left behind.
pub fn backup(c: &Container, file: &Path, a: BackupArgs) -> Result<Report, Failure> {
    let target = &a.file;
    new_file(target, file)?;
    // the name is ours from now on
    fs::OpenOptions::new().write(true).create_new(true).open(target).map_err(|e| Failure::from(e).local(target))?;
    let mut left = Leftovers { placeholder: Some(target.clone()), temporary: None };
    // VACUUM INTO writes into an empty file
    let temporary = temporary_next_to(target, |p| fs::OpenOptions::new().write(true).create_new(true).open(p))?;
    left.temporary = Some(temporary.clone());
    let absolute = std::path::absolute(&temporary).map_err(|e| Failure::from(e).local(target))?;
    let Some(name) = absolute.to_str() else {
        return Err(Failure::new(ErrorCode::Io, "the path is not UTF-8, which SQLite needs").local(target));
    };
    let db = c.open_app_connection()?;
    db.execute("VACUUM INTO ?", [name]).map_err(sqlite)?;
    db.close().map_err(|(_, e)| sqlite(e))?;
    let copy = amqhora::rusqlite::Connection::open(&absolute).map_err(sqlite)?;
    let mode: String = copy.query_row("PRAGMA journal_mode = DELETE", [], |r| r.get(0)).map_err(sqlite)?;
    copy.close().map_err(|(_, e)| sqlite(e))?;
    if !mode.eq_ignore_ascii_case("delete") {
        return Err(Failure::new(ErrorCode::Sqlite, format!("the copy stays in journal mode {mode}")).local(target));
    }
    Container::open(&absolute, OpenOptions::new())
        .and_then(Container::close)
        .map_err(|e| Failure::from(e).local(target))?;
    fs::rename(&temporary, target).map_err(|e| Failure::from(e).local(target))?;
    left.placeholder = None;
    left.temporary = None;
    sync_folder_of(target).map_err(|e| Failure::from(e).local(target))?;
    CopyReport::of(target)
}

/// An error of the connection `backup` opens itself.
fn sqlite(e: amqhora::rusqlite::Error) -> Failure {
    Failure::new(ErrorCode::Sqlite, e.to_string())
}

/// What a backup that fails leaves behind: removed when dropped.
struct Leftovers {
    placeholder: Option<PathBuf>,
    temporary: Option<PathBuf>,
}

impl Drop for Leftovers {
    fn drop(&mut self) {
        if let Some(t) = &self.temporary {
            for suffix in ["", "-journal", "-wal", "-shm"] {
                let mut p = t.as_os_str().to_owned();
                p.push(suffix);
                let _ = fs::remove_file(p);
            }
        }
        if let Some(p) = &self.placeholder {
            let _ = fs::remove_file(p);
        }
    }
}
