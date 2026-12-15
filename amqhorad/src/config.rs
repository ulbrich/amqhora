//! The configuration file (`--config`): accounts and the passwords of
//! encrypted buckets, in TOML.
//!
//! ```toml
//! [[accounts]]
//! access_key = "app"
//! secret_key_file = "app.secret"   # or secret_key = "…"
//! buckets = ["docs", "team-*"]     # default: every bucket ("*")
//! read_only = false                # default
//!
//! [buckets.docs]
//! password_file = "docs.password"  # or password = "…"
//! ```
//!
//! Files named in it are read relative to its folder; a trailing line break
//! is not part of a secret.

use std::collections::HashMap;
use std::path::Path;

use serde::Deserialize;

use crate::Account;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct File {
    #[serde(default)]
    accounts: Vec<AccountEntry>,
    #[serde(default)]
    buckets: HashMap<String, BucketEntry>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AccountEntry {
    access_key: String,
    secret_key: Option<String>,
    secret_key_file: Option<String>,
    buckets: Option<Vec<String>>,
    #[serde(default)]
    read_only: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BucketEntry {
    password: Option<String>,
    password_file: Option<String>,
}

/// What a configuration file gives.
#[derive(Debug, Default)]
pub struct Settings {
    pub accounts: Vec<Account>,
    pub passwords: HashMap<String, String>,
}

/// Reads the configuration file at `path`.
pub fn read(path: &Path) -> Result<Settings, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let dir = path.parent().unwrap_or(Path::new("."));
    parse(&text, dir).map_err(|e| format!("{}: {e}", path.display()))
}

/// Parses a configuration; files are relative to `dir`.
pub fn parse(text: &str, dir: &Path) -> Result<Settings, String> {
    let file: File = toml::from_str(text).map_err(|e| e.to_string())?;
    let secret = |value: Option<String>, file: Option<String>, what: &str| -> Result<String, String> {
        let s = match (value, file) {
            (Some(v), None) => v,
            (None, Some(f)) => {
                let p = dir.join(f);
                let text = std::fs::read_to_string(&p).map_err(|e| format!("{}: {e}", p.display()))?;
                text.strip_suffix('\n').map(|t| t.strip_suffix('\r').unwrap_or(t)).unwrap_or(&text).to_string()
            }
            _ => return Err(format!("{what}: give the secret or a file with it, not both or neither")),
        };
        if s.is_empty() {
            return Err(format!("{what}: the secret is empty"));
        }
        Ok(s)
    };
    let mut settings = Settings::default();
    for a in file.accounts {
        let what = format!("account {}", a.access_key);
        if a.access_key.is_empty() {
            return Err("an account has an empty access key".into());
        }
        let buckets = a.buckets.unwrap_or_else(|| vec!["*".into()]);
        if buckets.is_empty() {
            return Err(format!("{what}: no buckets"));
        }
        settings.accounts.push(Account {
            secret_key: secret(a.secret_key, a.secret_key_file, &what)?,
            access_key: a.access_key,
            buckets,
            read_only: a.read_only,
        });
    }
    for (name, b) in file.buckets {
        if !crate::valid_bucket_name(&name) {
            return Err(format!("{name} is not a bucket name"));
        }
        let password = secret(b.password, b.password_file, &format!("bucket {name}"))?;
        settings.passwords.insert(name, password);
    }
    Ok(settings)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("docs.password"), "pw for docs\n").unwrap();
        let s = parse(
            r#"
            [[accounts]]
            access_key = "app"
            secret_key = "s1"

            [[accounts]]
            access_key = "viewer"
            secret_key = "s2"
            buckets = ["docs"]
            read_only = true

            [buckets.docs]
            password_file = "docs.password"
            "#,
            dir.path(),
        )
        .unwrap();
        assert_eq!(s.accounts[0], Account::full("app", "s1"));
        assert!(s.accounts[1].read_only && s.accounts[1].buckets == ["docs"]);
        assert_eq!(s.passwords["docs"], "pw for docs");
        for bad in [
            "[[accounts]]\naccess_key = \"a\"",
            "[[accounts]]\naccess_key = \"a\"\nsecret_key = \"s\"\nsecret_key_file = \"f\"",
            "[[accounts]]\naccess_key = \"a\"\nsecret_key = \"s\"\nbuckets = []",
            "[buckets.Bad]\npassword = \"p\"",
            "[buckets.docs]\npassword = \"\"",
            "[buckets.docs]\npasword = \"p\"",
            "[buckets.docs]\npassword_file = \"missing\"",
        ] {
            assert!(parse(bad, dir.path()).is_err(), "{bad}");
        }
    }
}
