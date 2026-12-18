//! Conditional requests (RFC 9110, section 13): `If-Match`,
//! `If-None-Match`, `If-Modified-Since` and `If-Unmodified-Since`.

use crate::objects::ObjectInfo;

/// An entity tag in a condition: one value, several, or `*` for any.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Tag {
    Any,
    Value(String),
    /// A list, as HTTP headers give it; quotes taken off.
    Values(Vec<String>),
}

impl Tag {
    fn matches(&self, info: Option<&ObjectInfo>) -> bool {
        match (self, info) {
            (_, None) => false,
            (Tag::Any, Some(_)) => true,
            (Tag::Value(v), Some(i)) => v.trim_matches('"') == i.etag,
            (Tag::Values(vs), Some(i)) => vs.contains(&i.etag),
        }
    }

    /// The tags of an `If-Match` (`strong`) or `If-None-Match` header: `*`,
    /// or a list of entity tags. The server's tags are strong, so a weak tag
    /// (`W/"…"`) never matches in `If-Match`, and matches as the same tag
    /// in `If-None-Match` (RFC 9110, section 8.8.3.2).
    pub fn parse(header: &str, strong: bool) -> Tag {
        if header.trim() == "*" {
            return Tag::Any;
        }
        let values = header
            .split(',')
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .filter_map(|t| match t.strip_prefix("W/") {
                Some(_) if strong => None,
                Some(weak) => Some(weak.trim_matches('"').to_string()),
                None => Some(t.trim_matches('"').to_string()),
            })
            .collect();
        Tag::Values(values)
    }
}

/// The conditions of a request; times in Unix seconds.
#[derive(Clone, Debug, Default)]
pub struct Conditions {
    pub if_match: Option<Tag>,
    pub if_none_match: Option<Tag>,
    pub if_modified_since: Option<i64>,
    pub if_unmodified_since: Option<i64>,
}

/// What the conditions decide.
#[derive(Debug, PartialEq, Eq)]
pub enum Verdict {
    /// Go on.
    Proceed,
    /// 304: the client's copy is current (reads only).
    NotModified,
    /// 412: a condition fails.
    Failed,
}

impl Conditions {
    /// The verdict for a read of `info`, in RFC 9110's order: `If-Match`,
    /// else `If-Unmodified-Since`; then `If-None-Match`, else
    /// `If-Modified-Since`.
    pub fn read(&self, info: &ObjectInfo) -> Verdict {
        let modified = info.modified.div_euclid(1000);
        match (&self.if_match, self.if_unmodified_since) {
            (Some(t), _) if !t.matches(Some(info)) => return Verdict::Failed,
            (None, Some(since)) if modified > since => return Verdict::Failed,
            _ => {}
        }
        match (&self.if_none_match, self.if_modified_since) {
            (Some(t), _) if t.matches(Some(info)) => Verdict::NotModified,
            (None, Some(since)) if modified <= since => Verdict::NotModified,
            _ => Verdict::Proceed,
        }
    }

    /// The verdict for a write onto `current`, which is `None` if nothing
    /// is there: `If-Match` needs a matching object, `If-None-Match` none.
    pub fn write(&self, current: Option<&ObjectInfo>) -> Verdict {
        if self.if_match.as_ref().is_some_and(|t| !t.matches(current)) {
            return Verdict::Failed;
        }
        if self.if_none_match.as_ref().is_some_and(|t| t.matches(current)) {
            return Verdict::Failed;
        }
        Verdict::Proceed
    }

    /// Whether a write has conditions to check.
    pub fn any(&self) -> bool {
        self.if_match.is_some() || self.if_none_match.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn info(etag: &str, modified_s: i64) -> ObjectInfo {
        ObjectInfo {
            node: amqhora::Id::ROOT,
            version: None,
            size: 0,
            etag: etag.into(),
            media_type: "a/b".into(),
            modified: modified_s * 1000 + 999,
            sealed: false,
            headers: Default::default(),
        }
    }

    #[test]
    fn reads() {
        let i = info("abc", 100);
        let c = |m: Option<Tag>, n: Option<Tag>, ms: Option<i64>, us: Option<i64>| Conditions {
            if_match: m,
            if_none_match: n,
            if_modified_since: ms,
            if_unmodified_since: us,
        };
        let v = |s: &str| Some(Tag::Value(s.into()));
        assert_eq!(c(None, None, None, None).read(&i), Verdict::Proceed);
        assert_eq!(c(v("\"abc\""), None, None, None).read(&i), Verdict::Proceed);
        assert_eq!(c(v("x"), None, None, None).read(&i), Verdict::Failed);
        assert_eq!(c(None, None, None, Some(99)).read(&i), Verdict::Failed);
        assert_eq!(c(None, None, None, Some(100)).read(&i), Verdict::Proceed, "seconds, not milliseconds");
        assert_eq!(c(v("abc"), None, None, Some(1)).read(&i), Verdict::Proceed, "If-Match wins");
        assert_eq!(c(None, v("abc"), None, None).read(&i), Verdict::NotModified);
        assert_eq!(c(None, Some(Tag::Any), None, None).read(&i), Verdict::NotModified);
        assert_eq!(c(None, None, Some(100), None).read(&i), Verdict::NotModified);
        assert_eq!(c(None, None, Some(99), None).read(&i), Verdict::Proceed);
        assert_eq!(c(None, v("x"), Some(100), None).read(&i), Verdict::Proceed, "If-None-Match wins");
    }

    #[test]
    fn writes() {
        let i = info("abc", 1);
        let any = Conditions { if_none_match: Some(Tag::Any), ..Default::default() };
        assert_eq!(any.write(Some(&i)), Verdict::Failed);
        assert_eq!(any.write(None), Verdict::Proceed);
        let m = Conditions { if_match: Some(Tag::Value("abc".into())), ..Default::default() };
        assert_eq!(m.write(Some(&i)), Verdict::Proceed);
        assert_eq!(m.write(None), Verdict::Failed);
        assert!(m.any() && !Conditions::default().any());
    }

    #[test]
    fn header_lists() {
        let i = info("abc", 100);
        let m = |h: &str| Conditions { if_match: Some(Tag::parse(h, true)), ..Default::default() };
        let n = |h: &str| Conditions { if_none_match: Some(Tag::parse(h, false)), ..Default::default() };
        assert_eq!(m("*").write(Some(&i)), Verdict::Proceed);
        assert_eq!(m("\"x\", \"abc\"").write(Some(&i)), Verdict::Proceed);
        assert_eq!(m("W/\"abc\"").write(Some(&i)), Verdict::Failed, "weak tags never match strongly");
        assert_eq!(m("\"x\"").write(Some(&i)), Verdict::Failed);
        assert_eq!(n("W/\"abc\"").write(Some(&i)), Verdict::Failed);
        assert_eq!(n("\"x\"").write(Some(&i)), Verdict::Proceed);
        assert_eq!(n("*").write(None), Verdict::Proceed);
    }
}
