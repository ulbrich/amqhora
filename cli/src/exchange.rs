//! Exchange with the rest of the world: `export` and `import` as a folder,
//! a ZIP file or an SQLite Archive, and `merge` of another copy.
//!
//! Archives live on the host, so their paths are `host:` paths. The format
//! comes from `--format`, else for an export from the extension (`.zip`,
//! `.sqlar`, anything else a folder) and for an import from what is there:
//! a directory, or the first bytes of the file, so that a ZIP file named
//! `.bin` still imports.

use std::io::Read;
use std::path::{Path, PathBuf};

use amqhora::{Archive, Container, ImportOptions, OpenOptions};
use serde::Serialize;

use crate::args::{ArchiveFormat, ExportArgs, ImportArgs, MergeArgs};
use crate::output::{Failure, Report};
use crate::paths::{self, Location};
use crate::{content, unlock};

/// The host path of `arg`, which must be a `host:` path.
pub fn host_path(command: &str, arg: &str) -> Result<PathBuf, Failure> {
    match paths::locate(arg)? {
        Location::Host(p) if p != "-" => Ok(PathBuf::from(p)),
        _ => Err(Failure::usage(format!("{command} needs a host: path for the archive, such as host:{arg}"))),
    }
}

/// A host path as messages show it.
fn shown(p: &Path) -> String {
    format!("host:{}", p.display())
}

fn chosen(f: ArchiveFormat) -> Archive {
    match f {
        ArchiveFormat::Folder => Archive::Folder,
        ArchiveFormat::Zip => Archive::Zip,
        ArchiveFormat::Sqlar => Archive::Sqlar,
    }
}

/// The format of an export to `path`, from its extension.
fn by_extension(path: &Path) -> Archive {
    match path.extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).as_deref() {
        Some("zip") => Archive::Zip,
        Some("sqlar") => Archive::Sqlar,
        _ => Archive::Folder,
    }
}

/// The format of what is at `path`: a directory, an SQLite database, a ZIP
/// file, else by the extension.
fn by_content(path: &Path) -> Result<Archive, Failure> {
    if path.is_dir() {
        return Ok(Archive::Folder);
    }
    let mut head = [0u8; 16];
    let n =
        std::fs::File::open(path).and_then(|mut f| f.read(&mut head)).map_err(|e| Failure::from(e).at(&shown(path)))?;
    Ok(match &head[..n] {
        h if h.starts_with(b"SQLite format 3\0") => Archive::Sqlar,
        h if h.starts_with(b"PK") => Archive::Zip,
        _ => by_extension(path),
    })
}

#[derive(Serialize)]
struct ExportReport {
    from: String,
    to: String,
    format: &'static str,
    files: u64,
}

pub fn export(c: &Container, a: ExportArgs) -> Result<Report, Failure> {
    let (from, dest) = match &a.args[..] {
        [dest] => ("/", dest),
        [from, dest] => (from.as_str(), dest),
        _ => return Err(Failure::usage("export takes [FOLDER] DEST")),
    };
    let to = host_path("export", dest)?;
    let format = a.format.map(chosen).unwrap_or_else(|| by_extension(&to));
    unlock::want(c)?;
    let folder = paths::folder(c, from)?;
    let files = c.export(&to, format, folder.id).map_err(|e| Failure::from(e).at(&shown(&to)))?;
    let report = ExportReport {
        from: paths::path_of(c, folder.id)?,
        to: to.display().to_string(),
        format: format.as_str(),
        files,
    };
    let text = format!("{}: {files} files to {} ({})\n", report.from, report.to, report.format);
    Report::new(text, &report)
}

#[derive(Serialize)]
struct ImportReport {
    from: String,
    into: String,
    format: &'static str,
    files: u64,
}

pub fn import(c: &Container, a: ImportArgs) -> Result<Report, Failure> {
    let from = host_path("import", &a.src)?;
    let format = match a.format {
        Some(f) => chosen(f),
        None => by_content(&from)?,
    };
    unlock::want(c)?;
    if a.seal {
        unlock::need(c, "sealing needs the key")?;
    }
    // INTO is created as with mkdir -p, and taken away again if the import fails
    let (into, created) = paths::ensure_folder(c, &a.into, a.seal)?;
    let options = ImportOptions::new().sealed(a.seal).media_type_of(|p| content::guess_media_type(p).to_string());
    match c.import(&from, format, into.id, options) {
        Ok(files) => {
            let report = ImportReport {
                from: from.display().to_string(),
                into: paths::path_of(c, into.id)?,
                format: format.as_str(),
                files,
            };
            let text = format!("{}: {files} files from {} ({})\n", report.into, report.from, report.format);
            Report::new(text, &report)
        }
        Err(e) => {
            if let Some((_, top)) = created.first() {
                // best effort: the import's own error is the one to report
                let _ = c.trash().delete(*top).and_then(|_| c.trash().purge(*top));
            }
            Err(Failure::from(e).at(&shown(&from)))
        }
    }
}

#[derive(Serialize)]
struct Conflict {
    kind: &'static str,
    id: String,
    path: Option<String>,
}

#[derive(Serialize)]
struct MergeReport {
    from: String,
    conflicts: Vec<Conflict>,
}

pub fn merge(c: &Container, a: MergeArgs) -> Result<Report, Failure> {
    let from = host_path("merge", &a.other)?;
    let other = Container::open(&from, OpenOptions::new()).map_err(|e| Failure::from(e).at(&shown(&from)))?;
    unlock::want(c)?;
    let conflicts: Vec<Conflict> = c
        .merge(&other)
        .map_err(|e| Failure::from(e).at(&shown(&from)))?
        .into_iter()
        .map(|k| Conflict {
            kind: k.kind.as_str(),
            id: k.id.to_string(),
            // a version or signature has no path; a node may have none either (in the trash)
            path: c.node(k.id).ok().and_then(|_| paths::path_of(c, k.id).ok()),
        })
        .collect();
    let text = if conflicts.is_empty() {
        "merged; no conflicts\n".to_string()
    } else {
        conflicts.iter().map(|k| format!("{} {}\n", k.kind, k.path.as_deref().unwrap_or(&k.id))).collect()
    };
    Report::new(text, &MergeReport { from: from.display().to_string(), conflicts })
}
