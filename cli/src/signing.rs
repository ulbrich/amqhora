//! The commands on signatures (SPECIFICATION 2.10): sign and verify.

use std::collections::{BTreeSet, HashSet};

use amqhora::{Code, Container, Id, Scheme, Signature, SignatureStatus, SigningKey};
use serde::Serialize;

use crate::args::{SignArgs, VerifyArgs};
use crate::keys;
use crate::output::{ErrorCode, Failure, Report, iso};
use crate::paths;

/// What a signature covers and who made it, as `sign` and `verify` report it.
#[derive(Serialize)]
struct SignatureReport {
    id: String,
    /// `version` or `container`.
    scope: &'static str,
    /// The signed version's file; `None` for the container.
    path: Option<String>,
    version_id: Option<String>,
    /// The version's label.
    version: Option<String>,
    /// Whether the signed version is its file's current version.
    current: Option<bool>,
    scheme: &'static str,
    signer: Option<String>,
    /// Hex, as the container stores it.
    public_key: Option<String>,
    /// `ssh-ed25519 AAAA…`, to compare with `authorized_keys`.
    ssh_public_key: Option<String>,
    created_at: String,
}

impl SignatureReport {
    fn of(c: &Container, s: &Signature) -> Result<SignatureReport, Failure> {
        let (path, version, current) = match s.version {
            None => (None, None, None),
            Some(vid) => {
                let v = c.version(vid)?;
                let head = c.node(v.file)?.head;
                (Some(paths::path_of(c, v.file)?), Some(v.label), Some(head == Some(vid)))
            }
        };
        Ok(SignatureReport {
            id: s.id.to_string(),
            scope: if s.version.is_some() { "version" } else { "container" },
            path,
            version_id: s.version.map(|v| v.to_string()),
            version,
            current,
            scheme: s.scheme.as_str(),
            signer: s.signer.clone(),
            public_key: s.public_key.as_deref().map(keys::hex),
            ssh_public_key: s
                .public_key
                .as_deref()
                .filter(|_| s.scheme == Scheme::Ed25519)
                .and_then(keys::ssh_public_key),
            created_at: iso(s.created_at),
        })
    }

    /// What the signature covers, for people: `/a, version 2 (current)` or
    /// `container`.
    fn subject(&self) -> String {
        match (&self.path, &self.version) {
            (Some(path), Some(label)) => {
                let current = if self.current == Some(true) { " (current)" } else { "" };
                format!("{path}, version {label}{current}")
            }
            _ => "container".into(),
        }
    }

    /// The lines below the first, indented.
    fn details(&self) -> String {
        let mut text = String::new();
        let mut line = |k: &str, v: &str| text.push_str(&format!("  {k:<12}{v}\n"));
        line("id", &self.id);
        line("signer", self.signer.as_deref().unwrap_or("-"));
        if self.scheme != "ed25519" {
            line("scheme", self.scheme);
        }
        line("public key", self.public_key.as_deref().unwrap_or("-"));
        if let Some(ssh) = &self.ssh_public_key {
            line("ssh key", ssh);
        }
        line("signed at", &self.created_at);
        text
    }
}

/// What `sign` reports.
#[derive(Serialize)]
struct SignReport {
    signatures: Vec<SignatureReport>,
}

/// The signer's name: `--signer`, else `AMQHORA_AUTHOR`, else the OpenSSH
/// key's comment; an empty name means none.
fn signer_name(given: Option<String>, comment: Option<String>) -> Result<String, Failure> {
    let author = std::env::var("AMQHORA_AUTHOR").ok().filter(|a| !a.is_empty());
    given.or(author).or(comment).ok_or_else(|| {
        Failure::usage(
            "no signer's name: give --signer NAME (--signer '' for none) or set AMQHORA_AUTHOR; \
             this key has no comment to use",
        )
    })
}

pub fn sign(c: &Container, a: SignArgs) -> Result<Report, Failure> {
    let key = keys::private_key(&a.key, a.passphrase_file.as_deref())?;
    let signer = signer_name(a.signer, key.comment)?;
    let key = SigningKey::from_bytes(&key.seed); // the seed is wiped as `key` is dropped; this one wipes itself
    let mut ids = Vec::new();
    let mut text = String::new();
    if a.container {
        let reason = "the container has sealed versions with a comment or author, whose MACs the signature \
                      covers; signing it needs the key";
        ids.push(crate::unlock::retry(c, reason, || c.signatures().sign_container(&key, &signer))?);
        text.push_str("signed the container\n");
    }
    for path in &a.paths {
        let n = paths::lookup(c, path)?;
        if !n.is_file() {
            return Err(Failure::new(Code::NotAFile, "is a folder; only files are signed").at(path));
        }
        let Some(head) = n.head else {
            return Err(Failure::new(Code::NotFound, "has no version to sign").at(path));
        };
        let reason = "the version is sealed and has a comment or author, whose MACs the signature covers; \
                      signing it needs the key";
        let id = crate::unlock::retry(c, reason, || c.signatures().sign_version(n.id, head, &key, &signer))
            .map_err(|f| f.at(path))?;
        let label = c.version(head)?.label;
        text.push_str(&format!("signed {}, version {label}\n", paths::path_of(c, n.id)?));
        ids.push(id);
    }
    let all = c.signatures().all()?;
    let signatures = ids
        .iter()
        .map(|id| match all.iter().find(|s| s.id == *id) {
            Some(s) => SignatureReport::of(c, s),
            None => Err(Failure::new(ErrorCode::Internal, format!("signature {id} is missing after signing"))),
        })
        .collect::<Result<_, _>>()?;
    Report::new(text, &SignReport { signatures })
}

/// What `verify` reports.
#[derive(Serialize)]
struct VerifyReport {
    signatures: Vec<Verified>,
    /// The PATHs (or `container`) without a valid signature by a trusted
    /// key of their current version; `None` without `--public-key`.
    untrusted: Option<Vec<String>>,
    /// Whether `verify` succeeds.
    ok: bool,
}

/// One signature as `verify` found it.
#[derive(Serialize)]
struct Verified {
    #[serde(flatten)]
    signature: SignatureReport,
    /// `valid`, `changed`, `invalid`, or `unverified` if the library could
    /// not check it (`error` says why).
    status: &'static str,
    /// Whether the key is one of `--public-key`; `None` without it.
    trusted: Option<bool>,
    error: Option<VerifyError>,
}

#[derive(Serialize)]
struct VerifyError {
    code: &'static str,
    message: String,
}

pub fn verify(c: &Container, a: VerifyArgs) -> Result<Report, Failure> {
    let mut trusted_keys = HashSet::new();
    for path in &a.public_keys {
        trusted_keys.extend(keys::public_keys(path)?);
    }
    let trust = !a.public_keys.is_empty();
    // the signatures to check, and what each PATH's current version is
    let mut signatures: Vec<Signature> = Vec::new();
    let mut seen = HashSet::new();
    let mut targets: Vec<(String, Option<Id>)> = Vec::new();
    if a.paths.is_empty() {
        signatures = c.signatures().all()?;
        targets.push(("container".into(), None));
    }
    for path in &a.paths {
        let n = paths::lookup(c, path)?;
        if !n.is_file() {
            return Err(Failure::new(Code::NotAFile, "is a folder; only files have signed versions").at(path));
        }
        for v in c.versions(n.id)? {
            for s in c.signatures().of_version(v.id)? {
                if seen.insert(s.id) {
                    signatures.push(s);
                }
            }
        }
        targets.push((paths::path_of(c, n.id)?, n.head));
    }
    let mut checked = Vec::with_capacity(signatures.len());
    let mut first_error: Option<Failure> = None;
    let mut trusted_ok: BTreeSet<Option<Id>> = BTreeSet::new(); // versions (None: the container) with one
    for s in &signatures {
        let report = SignatureReport::of(c, s)?;
        let is_trusted = s
            .public_key
            .as_deref()
            .and_then(|k| <[u8; 32]>::try_from(k).ok())
            .is_some_and(|k| s.scheme == Scheme::Ed25519 && trusted_keys.contains(&k));
        // a sealed version's comment and author need the key, if one is given
        let (status, error) = match crate::unlock::retry_if_given(c, || c.signatures().verify(s.id))? {
            Ok(status) => (status.as_str(), None),
            Err(e) => {
                let f = Failure::from(e);
                let error = VerifyError { code: f.code.as_str(), message: f.message.clone() };
                if first_error.is_none() {
                    first_error = Some(f.at(&report.subject()));
                }
                ("unverified", Some(error))
            }
        };
        if status == SignatureStatus::Valid.as_str() && is_trusted {
            trusted_ok.insert(s.version);
        }
        checked.push(Verified { signature: report, status, trusted: trust.then_some(is_trusted), error });
    }
    let untrusted: Option<Vec<String>> = trust.then(|| {
        targets
            .iter()
            .filter(|(_, head)| match (a.paths.is_empty(), head) {
                (true, _) => !trusted_ok.contains(&None),
                (false, Some(h)) => !trusted_ok.contains(&Some(*h)),
                (false, None) => true,
            })
            .map(|(name, _)| name.clone())
            .collect()
    });
    let failure = verdict(&checked, first_error, untrusted.as_deref());
    let mut text = String::new();
    if checked.is_empty() {
        text.push_str("no signatures\n");
    }
    for v in &checked {
        let trust = match v.trusted {
            Some(true) => ", trusted key",
            Some(false) => ", untrusted key",
            None => "",
        };
        let error = v.error.as_ref().map(|e| format!(" ({}: {})", e.code, e.message)).unwrap_or_default();
        text.push_str(&format!("{}: {}{trust}{error}\n{}", v.signature.subject(), v.status, v.signature.details()));
    }
    if let Some(list) = untrusted.as_ref().filter(|l| !l.is_empty()) {
        text.push_str(&format!("no valid signature by a trusted key: {}\n", list.join(", ")));
    }
    let report = VerifyReport { signatures: checked, untrusted, ok: failure.is_none() };
    Report::ending(text, &report, failure)
}

/// Why `verify` fails, if it does: a signature that is not valid
/// (`INVALID_SIGNATURE`; a `changed` container signature too, since the
/// container is no longer what was signed), else one the library could not
/// check (its code), else a PATH or the container without a valid signature
/// by a trusted key (`NO_TRUSTED_SIGNATURE`).
fn verdict(checked: &[Verified], first_error: Option<Failure>, untrusted: Option<&[String]>) -> Option<Failure> {
    let count = |status: &str| checked.iter().filter(|v| v.status == status).count();
    let (invalid, changed) = (count("invalid"), count("changed"));
    if invalid + changed > 0 {
        let mut parts = Vec::new();
        if invalid > 0 {
            parts.push(format!("{invalid} invalid"));
        }
        if changed > 0 {
            parts.push(format!("{changed} changed"));
        }
        return Some(Failure::new(
            ErrorCode::InvalidSignature,
            format!("not every signature is valid: {} (of {})", parts.join(", "), checked.len()),
        ));
    }
    if first_error.is_some() {
        return first_error;
    }
    match untrusted {
        Some(list) if !list.is_empty() => Some(Failure::new(
            ErrorCode::NoTrustedSignature,
            format!("no valid signature by a trusted key: {}", list.join(", ")),
        )),
        _ => None,
    }
}
