//! The configuration file (`--config`), in TOML: whether to serve without
//! keys, accounts, the passwords of encrypted buckets, how containers are
//! kept open, the limits of SQL and sync, WebDAV's handling of macOS's files, and
//! the buckets served as artefacts. `amqhorad.example.toml` lists every
//! key with its default.
//!
//! ```toml
//! anonymous = false                # default
//!
//! [[accounts]]
//! access_key = "app"
//! secret_key_file = "app.secret"   # or secret_key = "…"
//! buckets = ["docs", "team-*"]     # default: every bucket ("*")
//! read_only = false                # default
//!
//! [buckets.docs]
//! password_file = "docs.password"  # or password = "…"
//!
//! [containers]
//! wal = true
//! allow_plain = false
//!
//! [sql]
//! idle_seconds = 10
//!
//! [dav]
//! macos_metadata = "discard"
//! placeholder_seconds = 60
//!
//! [sync]
//! wait_seconds = 50
//!
//! [artefacts]
//! buckets = ["site", "ci-*"]       # default: none
//! ```
//!
//! Every key is optional; one left out keeps its default. An unknown key
//! or a value of the wrong type is an error that names it. Files named in
//! it are read relative to its folder; a trailing line break is not part of
//! a secret.

use std::collections::HashMap;
use std::num::NonZeroU64;
use std::path::Path;
use std::time::Duration;

use serde::Deserialize;

use crate::{Account, Config, MacosMetadata, SqlLimits, SyncLimits};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct File {
    #[serde(default)]
    anonymous: bool,
    #[serde(default)]
    accounts: Vec<AccountEntry>,
    #[serde(default)]
    buckets: HashMap<String, BucketEntry>,
    #[serde(default)]
    containers: ContainersEntry,
    #[serde(default)]
    sql: SqlEntry,
    #[serde(default)]
    sync: SyncEntry,
    #[serde(default)]
    dav: DavEntry,
    #[serde(default)]
    artefacts: ArtefactsEntry,
}

/// `[artefacts]`: the buckets served as static pages without keys.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct ArtefactsEntry {
    buckets: Option<Vec<String>>,
}

/// `[dav]`: what WebDAV does with macOS's housekeeping files and with the
/// empty files clients make before their content.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct DavEntry {
    macos_metadata: Option<MacosMode>,
    macos_metadata_seconds: Option<NonZeroU64>,
    placeholder_seconds: Option<u64>,
}

#[derive(Deserialize, Clone, Copy)]
#[serde(rename_all = "lowercase")]
enum MacosMode {
    Discard,
    Keep,
}

/// `[containers]`: how the server keeps the containers open.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct ContainersEntry {
    wal: Option<bool>,
    full_sync: Option<bool>,
    readers: Option<usize>,
    allow_plain: Option<bool>,
}

/// `[sql]`: the limits of SQL; each at least 1.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct SqlEntry {
    idle_seconds: Option<NonZeroU64>,
    transaction_seconds: Option<NonZeroU64>,
    tasks_per_bucket: Option<NonZeroU64>,
    cursors_per_account: Option<NonZeroU64>,
    sockets_per_account: Option<NonZeroU64>,
    socket_idle_seconds: Option<NonZeroU64>,
    streams_per_socket: Option<NonZeroU64>,
    cursors_per_socket: Option<NonZeroU64>,
}

/// `[sync]`: the limits of sync.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
struct SyncEntry {
    wait_seconds: Option<u64>,
    max_pack_mb: Option<NonZeroU64>,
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
    author: Option<String>,
    #[serde(default)]
    may_purge: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BucketEntry {
    password: Option<String>,
    password_file: Option<String>,
}

/// What a configuration file gives; the defaults without one.
#[derive(Debug)]
pub struct Settings {
    /// Whether to serve without keys (`anonymous = true`), which must be
    /// asked for so that it is never an accident.
    pub anonymous: bool,
    pub accounts: Vec<Account>,
    pub passwords: HashMap<String, String>,
    /// `[containers]`: as [`Config::wal`], [`Config::full_sync`],
    /// [`Config::readers`], [`Config::allow_plain`].
    pub wal: bool,
    pub full_sync: bool,
    pub readers: usize,
    pub allow_plain: bool,
    /// `[sql]`.
    pub sql_limits: SqlLimits,
    /// `[sync]`.
    pub sync_limits: SyncLimits,
    /// `[dav]`: as [`Config::macos_metadata`] and
    /// [`Config::placeholder_window`].
    pub macos_metadata: MacosMetadata,
    pub placeholder_window: Duration,
    /// `[artefacts]`: as [`Config::artefacts`].
    pub artefacts: Vec<String>,
}

impl Default for Settings {
    /// The defaults of [`Config::new`].
    fn default() -> Settings {
        let c = Config::new("");
        Settings {
            anonymous: false,
            accounts: Vec::new(),
            passwords: HashMap::new(),
            wal: c.wal,
            full_sync: c.full_sync,
            readers: c.readers,
            allow_plain: c.allow_plain,
            sql_limits: c.sql_limits,
            sync_limits: c.sync_limits,
            macos_metadata: c.macos_metadata,
            placeholder_window: c.placeholder_window,
            artefacts: c.artefacts,
        }
    }
}

impl Settings {
    /// Puts the settings into `config`; `anonymous` stays with the caller,
    /// which weighs it against the keys it has.
    pub fn apply(self, config: &mut Config) {
        config.accounts = self.accounts;
        config.passwords = self.passwords;
        config.wal = self.wal;
        config.full_sync = self.full_sync;
        config.readers = self.readers;
        config.allow_plain = self.allow_plain;
        config.sql_limits = self.sql_limits;
        config.sync_limits = self.sync_limits;
        config.macos_metadata = self.macos_metadata;
        config.placeholder_window = self.placeholder_window;
        config.artefacts = self.artefacts;
    }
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
    let mut settings = Settings { anonymous: file.anonymous, ..Settings::default() };
    let c = file.containers;
    settings.wal = c.wal.unwrap_or(settings.wal);
    settings.full_sync = c.full_sync.unwrap_or(settings.full_sync);
    settings.readers = c.readers.unwrap_or(settings.readers);
    settings.allow_plain = c.allow_plain.unwrap_or(settings.allow_plain);
    let (q, l) = (file.sql, &mut settings.sql_limits);
    let secs = |v: Option<NonZeroU64>, d: Duration| v.map_or(d, |v| Duration::from_secs(v.get()));
    let n = |v: Option<NonZeroU64>, d: usize| v.map_or(d, |v| usize::try_from(v.get()).unwrap_or(usize::MAX));
    l.idle = secs(q.idle_seconds, l.idle);
    l.tx_max = secs(q.transaction_seconds, l.tx_max);
    l.bucket_tasks = n(q.tasks_per_bucket, l.bucket_tasks);
    l.account_cursors = n(q.cursors_per_account, l.account_cursors);
    l.account_sockets = n(q.sockets_per_account, l.account_sockets);
    l.socket_idle = secs(q.socket_idle_seconds, l.socket_idle);
    l.socket_streams = n(q.streams_per_socket, l.socket_streams);
    l.socket_cursors = n(q.cursors_per_socket, l.socket_cursors);
    let l = &mut settings.sync_limits;
    l.wait = file.sync.wait_seconds.map_or(l.wait, Duration::from_secs);
    l.max_pack = file.sync.max_pack_mb.map_or(l.max_pack, |mb| mb.get().saturating_mul(1 << 20));
    let (d, m) = (file.dav, &mut settings.macos_metadata);
    if let Some(mode) = d.macos_metadata {
        m.keep = matches!(mode, MacosMode::Keep);
    }
    m.window = secs(d.macos_metadata_seconds, m.window);
    settings.placeholder_window = d.placeholder_seconds.map_or(settings.placeholder_window, Duration::from_secs);
    // a name that is no bucket's, or a `*` other than at the end, would
    // never match: a typo, not a choice
    for p in file.artefacts.buckets.iter().flatten() {
        let fine = match p.strip_suffix('*') {
            Some(prefix) => !prefix.contains('*'),
            None => crate::valid_bucket_name(p),
        };
        if !fine {
            return Err(format!("artefacts.buckets: {p:?} is neither a bucket name nor a pattern ending in *"));
        }
    }
    settings.artefacts = file.artefacts.buckets.unwrap_or_default();
    for a in file.accounts {
        let what = format!("account {}", a.access_key);
        if a.access_key.is_empty() {
            return Err("an account has an empty access key".into());
        }
        let buckets = a.buckets.unwrap_or_else(|| vec!["*".into()]);
        if buckets.is_empty() {
            return Err(format!("{what}: no buckets"));
        }
        // the format keeps an author of at most 1 KiB
        if a.author.as_ref().is_some_and(|name| name.is_empty() || name.len() > 1024) {
            return Err(format!("{what}: author has 1 to 1,024 bytes"));
        }
        settings.accounts.push(Account {
            secret_key: secret(a.secret_key, a.secret_key_file, &what)?,
            access_key: a.access_key,
            buckets,
            read_only: a.read_only,
            author: a.author,
            may_purge: a.may_purge,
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

    fn parsed(text: &str) -> Settings {
        parse(text, Path::new(".")).unwrap()
    }

    fn error(text: &str) -> String {
        match parse(text, Path::new(".")) {
            Ok(_) => panic!("{text} parsed"),
            Err(e) => e,
        }
    }

    #[test]
    fn defaults() {
        let s = parsed("");
        assert!(!s.anonymous && s.accounts.is_empty() && s.passwords.is_empty());
        assert!(s.wal);
        assert_eq!(s.full_sync, cfg!(target_vendor = "apple"));
        assert_eq!(s.readers, 4);
        assert_eq!(format!("{:?}", s.sql_limits), format!("{:?}", SqlLimits::default()));
        let mut c = Config::new("d");
        parsed("").apply(&mut c);
        assert!(c.wal && c.readers == 4 && c.accounts.is_empty());
    }

    #[test]
    fn the_example_file_holds_the_defaults() {
        let s = parsed(include_str!("../amqhorad.example.toml"));
        let d = Settings::default();
        assert_eq!((s.anonymous, s.wal, s.readers, s.allow_plain), (d.anonymous, d.wal, d.readers, d.allow_plain));
        assert!(s.accounts.is_empty() && s.passwords.is_empty());
        assert_eq!(format!("{:?}", s.sql_limits), format!("{:?}", d.sql_limits));
        assert_eq!(s.sync_limits, d.sync_limits);
        assert_eq!(s.macos_metadata, d.macos_metadata);
        assert_eq!(s.placeholder_window, d.placeholder_window);
        assert_eq!(s.artefacts, d.artefacts);
    }

    #[test]
    fn anonymous() {
        assert!(parsed("anonymous = true").anonymous);
        assert!(!parsed("anonymous = false").anonymous);
    }

    #[test]
    fn containers() {
        let s = parsed("[containers]\nwal = false\nfull_sync = true\nreaders = 0");
        assert!(!s.wal && s.full_sync && s.readers == 0);
        let s = parsed("[containers]\nreaders = 9");
        assert!(s.wal && s.readers == 9 && !s.allow_plain, "the others keep their defaults");
        let s = parsed("[containers]\nallow_plain = true");
        assert!(s.allow_plain);
        let mut c = Config::new("d");
        parsed("[containers]\nwal = false\nreaders = 2\nallow_plain = true").apply(&mut c);
        assert!(!c.wal && c.readers == 2 && c.allow_plain);
    }

    #[test]
    fn sql() {
        let s = parsed(
            "[sql]\nidle_seconds = 1\ntransaction_seconds = 2\ntasks_per_bucket = 3\ncursors_per_account = 4\n\
             sockets_per_account = 5\nsocket_idle_seconds = 6\nstreams_per_socket = 7\ncursors_per_socket = 8",
        );
        let l = &s.sql_limits;
        assert_eq!(
            (l.idle, l.tx_max, l.socket_idle),
            (Duration::from_secs(1), Duration::from_secs(2), Duration::from_secs(6))
        );
        assert_eq!(
            (l.bucket_tasks, l.account_cursors, l.account_sockets, l.socket_streams, l.socket_cursors),
            (3, 4, 5, 7, 8)
        );
        assert_eq!(l.cursor_wait, SqlLimits::default().cursor_wait);
        let s = parsed("[sql]\nstreams_per_socket = 2");
        assert_eq!(s.sql_limits.idle, SqlLimits::default().idle, "the others keep their defaults");
        let mut c = Config::new("d");
        parsed("[sql]\nidle_seconds = 3").apply(&mut c);
        assert_eq!(c.sql_limits.idle, Duration::from_secs(3));
    }

    #[test]
    fn sync() {
        let s = parsed("[sync]\nwait_seconds = 0\nmax_pack_mb = 3");
        assert_eq!(s.sync_limits, SyncLimits { wait: Duration::ZERO, max_pack: 3 << 20 });
        assert_eq!(parsed("[sync]\nwait_seconds = 9").sync_limits.max_pack, SyncLimits::default().max_pack);
        assert!(error("[sync]\nmax_pack_mb = 0").contains("max_pack_mb"));
        let account = |more: &str| format!("[[accounts]]\naccess_key = \"a\"\nsecret_key = \"s\"\n{more}");
        let s = parsed(&account("author = \"Jane\"\nmay_purge = true"));
        assert_eq!((s.accounts[0].author.as_deref(), s.accounts[0].may_purge), (Some("Jane"), true));
        assert!(error(&account("author = \"\"")).contains("author"));
        let mut c = Config::new("d");
        parsed("[sync]\nwait_seconds = 7").apply(&mut c);
        assert_eq!(c.sync_limits.wait, Duration::from_secs(7));
    }

    #[test]
    fn dav() {
        let s = parsed("");
        assert!(!s.macos_metadata.keep, "discarded by default");
        assert_eq!(s.macos_metadata.window, Duration::from_secs(300));
        let s = parsed("[dav]\nmacos_metadata = \"keep\"");
        assert!(s.macos_metadata.keep);
        let s = parsed("[dav]\nmacos_metadata = \"discard\"\nmacos_metadata_seconds = 30");
        assert!(!s.macos_metadata.keep && s.macos_metadata.window == Duration::from_secs(30));
        assert_eq!(s.macos_metadata.max_bytes, MacosMetadata::default().max_bytes);
        assert_eq!(s.placeholder_window, Duration::from_secs(60));
        assert_eq!(parsed("[dav]\nplaceholder_seconds = 0").placeholder_window, Duration::ZERO, "0 turns it off");
        let mut c = Config::new("d");
        parsed("[dav]\nmacos_metadata = \"keep\"\nplaceholder_seconds = 5").apply(&mut c);
        assert!(c.macos_metadata.keep);
        assert_eq!(c.placeholder_window, Duration::from_secs(5));
        assert!(error("[dav]\nplaceholder_seconds = -1").contains("placeholder_seconds"));
        for bad in
            ["[dav]\nmacos_metadata = \"drop\"", "[dav]\nmacos_metadata = true", "[dav]\nmacos_metadata_seconds = 0"]
        {
            assert!(error(bad).contains("macos_metadata"), "{bad}");
        }
    }

    #[test]
    fn artefacts() {
        assert!(parsed("").artefacts.is_empty(), "off by default");
        assert!(parsed("[artefacts]").artefacts.is_empty());
        let s = parsed("[artefacts]\nbuckets = [\"site\", \"ci-*\", \"*\"]");
        assert_eq!(s.artefacts, ["site", "ci-*", "*"]);
        let mut c = Config::new("d");
        parsed("[artefacts]\nbuckets = [\"docs\"]").apply(&mut c);
        assert_eq!(c.artefacts, ["docs"]);
        for bad in ["Site", "artefacts", "dav", "a*b*", "*x", "ab"] {
            let e = error(&format!("[artefacts]\nbuckets = [\"{bad}\"]"));
            assert!(e.contains("artefacts.buckets") && e.contains(bad), "{bad}: {e}");
        }
        assert!(error("[artefacts]\nbucket = [\"site\"]").contains("unknown field `bucket`"));
        assert!(error("[artefacts]\nbuckets = \"site\"").contains("buckets"));
        assert!(error("[artefacts]\nbuckets = [1]").contains("buckets"));
        assert!(error("artefacts = true").contains("artefacts"));
    }

    #[test]
    fn unknown_keys_are_named() {
        for (text, key) in [
            ("readers = 4", "readers"),
            ("[containers]\nwall = true", "wall"),
            ("[sql]\nidle = 10", "idle"),
            ("[s3]\nx = 1", "s3"),
            ("[[accounts]]\naccess_key = \"a\"\nsecret_key = \"s\"\nreadonly = true", "readonly"),
        ] {
            let e = error(text);
            assert!(e.contains(&format!("unknown field `{key}`")), "{text}: {e}");
        }
    }

    #[test]
    fn wrong_types_are_named() {
        for (text, key) in [
            ("anonymous = \"yes\"", "anonymous"),
            ("[containers]\nwal = 1", "wal"),
            ("[containers]\nreaders = -1", "readers"),
            ("[sql]\nidle_seconds = \"10 s\"", "idle_seconds"),
            ("[sql]\ntasks_per_bucket = 0", "tasks_per_bucket"),
            ("[sql]\ncursors_per_socket = 1.5", "cursors_per_socket"),
            ("sql = 1", "sql"),
        ] {
            let e = error(text);
            assert!(e.contains(key), "{text}: {e}");
        }
    }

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
        assert_eq!(s.accounts[0], Account { may_purge: false, ..Account::full("app", "s1") });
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
