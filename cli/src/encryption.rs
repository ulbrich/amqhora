//! The commands on field encryption (SPECIFICATION 2.11): keys (list, add,
//! remove, generate), rekey and seal.

use amqhora::{Code, Container, Id, KeyInfo};
use serde::Serialize;
use zeroize::Zeroizing;

use crate::args::*;
use crate::output::{ErrorCode, Failure, Report, iso};
use crate::{keys, paths, secret, unlock};

/// One password or unlock key, without any secret.
#[derive(Serialize)]
struct KeyReport {
    id: String,
    /// The data key it unlocks.
    key_id: String,
    /// `argon2id` (a password) or `raw` (an unlock key).
    kdf: &'static str,
    label: Option<String>,
    created_at: String,
}

impl KeyReport {
    fn of(k: &KeyInfo) -> KeyReport {
        KeyReport {
            id: k.id.to_string(),
            key_id: k.key_id.to_string(),
            kdf: k.kdf.as_str(),
            label: k.label.clone(),
            created_at: iso(k.created_at),
        }
    }

    /// One line: ID, kind, time, label.
    fn line(&self) -> String {
        format!("{}  {:<8}  {}  {}\n", self.id, self.kdf, self.created_at, self.label.as_deref().unwrap_or("-"))
    }
}

/// What `keys` and `keys list` report.
#[derive(Serialize)]
struct KeysReport {
    keys: Vec<KeyReport>,
}

pub fn keys(c: &Container, a: KeysArgs) -> Result<Report, Failure> {
    match a.command {
        None | Some(KeysCmd::List) => list(c),
        Some(KeysCmd::Add(a)) => add(c, a),
        Some(KeysCmd::Remove(a)) => remove(c, a),
        Some(KeysCmd::Generate(_)) => unreachable!("handled before opening"),
    }
}

fn list(c: &Container) -> Result<Report, Failure> {
    let keys: Vec<KeyReport> = c.encryption().keys()?.iter().map(KeyReport::of).collect();
    let text = if keys.is_empty() {
        "no passwords or keys: nothing can be sealed\n".to_string()
    } else {
        keys.iter().map(KeyReport::line).collect()
    };
    Report::new(text, &KeysReport { keys })
}

/// A new secret from the options of `keys add` and `rekey`.
enum New {
    Password(Zeroizing<Vec<u8>>),
    Key(Zeroizing<[u8; 32]>),
}

impl New {
    fn read(s: &NewSecret) -> Result<New, Failure> {
        if let Some(path) = &s.new_unlock_key_file {
            return Ok(New::Key(keys::unlock_key(path)?));
        }
        let password = secret::new_password(s.new_password_file.as_deref())?;
        secret::utf8(&password)?;
        Ok(New::Password(password))
    }

    /// The password as text; checked in [`New::read`].
    fn text(password: &[u8]) -> &str {
        std::str::from_utf8(password).unwrap_or_default()
    }
}

/// The report of the key `id`, just made.
fn report_of(c: &Container, id: Id) -> Result<KeyReport, Failure> {
    c.encryption()
        .keys()?
        .iter()
        .find(|k| k.id == id)
        .map(KeyReport::of)
        .ok_or_else(|| Failure::new(crate::output::ErrorCode::Internal, format!("key {id} is missing after adding it")))
}

fn add(c: &Container, a: KeyAddArgs) -> Result<Report, Failure> {
    // a later key needs the container unlocked: ask for the current secret
    // before the new one
    if !c.encryption().keys()?.is_empty() {
        unlock::need(c, "adding a password or key needs the container unlocked")?;
    }
    let new = New::read(&a.secret)?;
    let id = match &new {
        New::Password(p) => c.encryption().add_password(New::text(p), &a.label)?,
        New::Key(k) => c.encryption().add_key(&k[..], &a.label)?,
    };
    let report = report_of(c, id)?;
    let what = if report.kdf == "raw" { "unlock key" } else { "password" };
    Report::new(format!("added {what} {}\n", report.id), &report)
}

/// What `keys remove` reports.
#[derive(Serialize)]
struct RemovedReport {
    removed: String,
}

fn remove(c: &Container, a: KeyRemoveArgs) -> Result<Report, Failure> {
    let id = Id::parse(a.id.trim()).map_err(|_| Failure::usage(format!("'{}' is not a key ID (a UUID)", a.id)))?;
    let reason = "removing a password or key needs the container unlocked";
    unlock::retry(c, reason, || c.encryption().remove_key(id))?;
    Report::new("", &RemovedReport { removed: id.to_string() })
}

/// What `keys generate` reports.
#[derive(Serialize)]
struct GeneratedReport {
    file: String,
}

/// `keys generate FILE`: needs no container.
pub fn generate(a: &KeyGenerateArgs) -> Result<Report, Failure> {
    keys::generate_unlock_key(&a.file)?;
    let file = a.file.display().to_string();
    Report::new(format!("wrote a new unlock key to {file}\n"), &GeneratedReport { file })
}

/// What `rekey` reports.
#[derive(Serialize)]
struct RekeyReport {
    key: KeyReport,
    /// The IDs of the passwords and keys removed.
    removed: Vec<String>,
}

pub fn rekey(c: &Container, a: RekeyArgs) -> Result<Report, Failure> {
    if !a.yes {
        let question = "rekey makes a new data key and removes every other password and unlock key; \
                        they will not open this container again. Go on?";
        match secret::confirm(question)? {
            Some(true) => {}
            Some(false) => return Err(Failure::usage("rekey not confirmed; nothing changed")),
            None => return Err(Failure::usage("rekey removes every other password and key: give --yes to confirm")),
        }
    }
    unlock::need(c, "rekey needs the container unlocked")?;
    let new = New::read(&a.secret)?;
    let before: Vec<Id> = c.encryption().keys()?.iter().map(|k| k.id).collect();
    let id = match &new {
        New::Password(p) => c.encryption().rekey_with_password(New::text(p), &a.label)?,
        New::Key(k) => c.encryption().rekey_with_key(&k[..], &a.label)?,
    };
    let key = report_of(c, id)?;
    let removed: Vec<String> = before.iter().filter(|k| **k != id).map(Id::to_string).collect();
    let text = format!(
        "new data key, unlocked only by {} {}; removed {} other password(s) and key(s)\n",
        if key.kdf == "raw" { "unlock key" } else { "password" },
        key.id,
        removed.len()
    );
    Report::new(text, &RekeyReport { key, removed })
}

/// A node `seal` sealed.
#[derive(Serialize)]
struct SealedNode {
    path: String,
    id: String,
}

/// What `seal` reports.
#[derive(Serialize)]
struct SealReport {
    sealed: Vec<SealedNode>,
}

pub fn seal(c: &Container, a: SealArgs) -> Result<Report, Failure> {
    let mut sealed = Vec::new();
    for path in &a.paths {
        let n = paths::lookup(c, path)?;
        unlock::retry(c, "sealing needs the container unlocked", || c.encryption().seal(n.id))
            .map_err(|f| signed_failure(c, f, n.id).at(path))?;
        sealed.push(SealedNode { path: paths::path_of(c, n.id)?, id: n.id.to_string() });
    }
    let text: String = sealed.iter().map(|s| format!("sealed {}\n", s.path)).collect();
    Report::new(text, &SealReport { sealed })
}

/// A `seal` refused with `SIGNED`: names the plain versions with a
/// signature under `top` and says what to do instead.
fn signed_failure(c: &Container, mut f: Failure, top: Id) -> Failure {
    if f.code != ErrorCode::Format(Code::Signed) {
        return f;
    }
    let Ok(top_path) = paths::path_of(c, top) else { return f };
    let under = |p: &str| top_path == "/" || p == top_path || p.starts_with(&format!("{top_path}/"));
    let mut signed: Vec<String> = Vec::new();
    for sig in c.signatures().all().unwrap_or_default() {
        let Some(v) = sig.version.and_then(|v| c.version(v).ok()) else { continue };
        let Ok(p) = paths::path_of(c, v.file) else { continue };
        let shown = format!("{p} (version {})", v.label);
        if !v.sealed && under(&p) && !signed.contains(&shown) {
            signed.push(shown);
        }
    }
    if signed.is_empty() {
        return f;
    }
    f.message = format!(
        "nothing sealed: {} signed while plain, and sealing would change what the signature covers. \
         Signed versions stay plain. To seal a file's content from now on, write a new version with \
         `amqhora cp --seal-content host:FILE PATH`",
        if signed.len() == 1 { format!("{} is", signed[0]) } else { format!("{} are", signed.join(", ")) },
    );
    f
}
