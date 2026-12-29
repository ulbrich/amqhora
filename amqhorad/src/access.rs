//! Who may do what: accounts, each a key pair with the buckets it may use
//! and whether it may only read. S3 checks a request's signature with the
//! account's secret key (`S3Auth`), then its bucket and operation
//! (`S3Access`); WebDAV, SQL and sync take the keys from the `Authorization`
//! header.

use std::sync::Arc;

use s3s::auth::{S3Auth, SecretKey};
use s3s::{S3Error, S3ErrorCode, S3Result, s3_error};

/// One key pair and what it may do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Account {
    pub access_key: String,
    pub secret_key: String,
    /// The buckets it may use: names, `prefix*` patterns, or `*` for all.
    pub buckets: Vec<String>,
    /// Whether it may only read.
    pub read_only: bool,
    /// The one author its versions may have over `/sync`; `None` for any.
    pub author: Option<String>,
    /// Whether it may delete for good over `/sync`.
    pub may_purge: bool,
}

impl Account {
    /// An account that may do everything.
    pub fn full(access_key: impl Into<String>, secret_key: impl Into<String>) -> Account {
        Account {
            access_key: access_key.into(),
            secret_key: secret_key.into(),
            buckets: vec!["*".into()],
            read_only: false,
            author: None,
            may_purge: true,
        }
    }

    /// Whether it may use the bucket `name` at all.
    pub fn may_use(&self, name: &str) -> bool {
        matches(&self.buckets, name)
    }

    /// Whether it may change the bucket `name`.
    pub fn may_write(&self, name: &str) -> bool {
        !self.read_only && self.may_use(name)
    }
}

/// The accounts of a server. None at all serves anonymously: anyone may do
/// everything.
#[derive(Clone, Debug, Default)]
pub struct Accounts(Arc<Vec<Account>>);

/// What a request may do: an account's rights, or everything when the
/// server serves anonymously.
#[derive(Clone, Debug)]
pub enum Who {
    Anyone,
    Account(Account),
}

impl Who {
    pub fn may_use(&self, bucket: &str) -> bool {
        match self {
            Who::Anyone => true,
            Who::Account(a) => a.may_use(bucket),
        }
    }

    pub fn may_write(&self, bucket: &str) -> bool {
        match self {
            Who::Anyone => true,
            Who::Account(a) => a.may_write(bucket),
        }
    }

    /// [`Account::author`].
    pub fn author(&self) -> Option<&str> {
        match self {
            Who::Anyone => None,
            Who::Account(a) => a.author.as_deref(),
        }
    }

    /// [`Account::may_purge`].
    pub fn may_purge(&self) -> bool {
        match self {
            Who::Anyone => true,
            Who::Account(a) => a.may_purge,
        }
    }

    pub fn read_only(&self) -> bool {
        matches!(self, Who::Account(a) if a.read_only)
    }
}

impl Accounts {
    pub fn new(accounts: Vec<Account>) -> Accounts {
        Accounts(Arc::new(accounts))
    }

    pub fn anonymous(&self) -> bool {
        self.0.is_empty()
    }

    pub fn by_access_key(&self, key: &str) -> Option<&Account> {
        self.0.iter().find(|a| same(a.access_key.as_bytes(), key.as_bytes()))
    }

    /// Who an S3 request is, from the access key s3s verified.
    pub fn s3(&self, access_key: Option<&str>) -> Option<Who> {
        if self.anonymous() {
            return Some(Who::Anyone);
        }
        self.by_access_key(access_key?).cloned().map(Who::Account)
    }

    /// Who a WebDAV, SQL or sync request is: Basic authentication with an access
    /// key as user and its secret key as password, or a secret key as a
    /// bearer token. `None` if the keys are missing or wrong.
    pub fn who(&self, header: Option<&str>) -> Option<Who> {
        use base64::Engine;
        if self.anonymous() {
            return Some(Who::Anyone);
        }
        let header = header.unwrap_or("");
        if let Some(token) = header.strip_prefix("Bearer ") {
            let token = token.trim().as_bytes();
            // every secret is compared, so the time does not tell which matched
            let mut found = None;
            for a in self.0.iter() {
                if same(token, a.secret_key.as_bytes()) && found.is_none() {
                    found = Some(a);
                }
            }
            return found.cloned().map(Who::Account);
        }
        let given = header
            .strip_prefix("Basic ")
            .and_then(|v| base64::engine::general_purpose::STANDARD.decode(v.trim()).ok())?;
        let given = String::from_utf8(given).ok()?;
        let (access, secret) = given.split_once(':')?;
        let a = self.by_access_key(access)?;
        same(secret.as_bytes(), a.secret_key.as_bytes()).then(|| Who::Account(a.clone()))
    }
}

/// Whether the bucket `name` is one of `patterns`: names, `prefix*`
/// patterns, or `*` for all.
pub fn matches(patterns: &[String], name: &str) -> bool {
    patterns.iter().any(|p| match p.strip_suffix('*') {
        Some(prefix) => name.starts_with(prefix),
        None => p == name,
    })
}

/// Compares in time that does not depend on where the bytes differ.
pub fn same(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |d, (x, y)| d | (x ^ y)) == 0
}

#[async_trait::async_trait]
impl S3Auth for Accounts {
    async fn get_secret_key(&self, access_key: &str) -> S3Result<SecretKey> {
        match self.by_access_key(access_key) {
            Some(a) => Ok(SecretKey::from(a.secret_key.clone())),
            None => Err(s3_error!(InvalidAccessKeyId)),
        }
    }
}

/// The S3 operations that only read.
fn reads(op: &str) -> bool {
    op.starts_with("Get") || op.starts_with("Head") || op.starts_with("List")
}

#[async_trait::async_trait]
impl s3s::access::S3Access for Accounts {
    async fn check(&self, cx: &mut s3s::access::S3AccessContext<'_>) -> S3Result<()> {
        let Some(who) = self.s3(cx.credentials().map(|c| c.access_key.as_str())) else {
            return Err(s3_error!(AccessDenied, "the request is not signed with a known key"));
        };
        let op = cx.s3_op().name();
        let denied = || S3Error::with_message(S3ErrorCode::AccessDenied, "this key may not do that here");
        if let Some(bucket) = cx.s3_path().get_bucket_name() {
            let allowed = if reads(op) { who.may_use(bucket) } else { who.may_write(bucket) };
            if !allowed {
                return Err(denied());
            }
        } else if !reads(op) && who.read_only() {
            return Err(denied());
        }
        // a copy reads its source, which may be in another bucket
        if let Some(source) = cx.headers().get("x-amz-copy-source").and_then(|v| v.to_str().ok()) {
            let source = source.trim_start_matches('/');
            let bucket = source.split('/').next().unwrap_or("");
            if !who.may_use(bucket) {
                return Err(denied());
            }
        }
        cx.extensions_mut().insert(who);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn patterns() {
        let a = Account {
            access_key: "a".into(),
            secret_key: "s".into(),
            buckets: vec!["docs".into(), "team-*".into()],
            read_only: false,
            author: None,
            may_purge: false,
        };
        assert!(a.may_use("docs") && a.may_use("team-x") && a.may_use("team-"));
        assert!(!a.may_use("docs2") && !a.may_use("tea"));
        assert!(Account::full("a", "s").may_write("anything"));
        let r = Account { read_only: true, ..a };
        assert!(r.may_use("docs") && !r.may_write("docs"));
    }

    #[test]
    fn headers() {
        use base64::Engine;
        let accounts = Accounts::new(vec![
            Account::full("one", "secret1"),
            Account { read_only: true, ..Account::full("two", "secret2") },
        ]);
        let basic = |s: &str| format!("Basic {}", base64::engine::general_purpose::STANDARD.encode(s));
        assert!(matches!(accounts.who(Some(&basic("one:secret1"))), Some(Who::Account(a)) if a.access_key == "one"));
        assert!(accounts.who(Some(&basic("one:secret2"))).is_none());
        assert!(accounts.who(Some(&basic("nobody:secret1"))).is_none());
        assert!(matches!(accounts.who(Some("Bearer secret2")), Some(Who::Account(a)) if a.read_only));
        assert!(accounts.who(Some("Bearer nope")).is_none());
        assert!(accounts.who(None).is_none());
        assert!(matches!(Accounts::default().who(None), Some(Who::Anyone)));
    }
}
