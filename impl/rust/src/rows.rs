//! Reading and writing rows: typed columns, where a value of the wrong type
//! or size is damage (`CORRUPT`); values of any type byte for byte (I6:
//! names are bytes; a leading U+FEFF stays); nodes and versions.

use std::cmp::Ordering;

use rusqlite::types::{FromSql, FromSqlResult, ToSqlOutput, ValueRef};
use rusqlite::{Params, Row, Statement, ToSql};

use crate::container::Inner;
use crate::content::Version;
use crate::error::{Code, Db, Error, Result, fail};
use crate::id::{ContentHash, Id};
use crate::node::{Kind, Node};
use crate::options::MAX_CHUNK_SIZE;
use crate::validation::{
    MAX_COMMENT_BYTES, MAX_CREATED_BY_BYTES, MAX_MEDIA_TYPE_BYTES, MAX_PROPERTY_KEY_BYTES, MAX_PROPERTY_VALUE_BYTES,
    MAX_VERSION_BYTES,
};

pub(crate) const NODE_SELECT: &str = "SELECT id, parent_id, type, name, head_version_id, is_writable, is_deletable, \
     keep_copies, change_count, created_at, updated_at, changed_at, deleted_at, name_mac FROM nodes";

/// Joins blobs with LEFT JOIN, so that a missing blob shows as `CORRUPT`
/// instead of a missing version.
pub(crate) const VERSION_SELECT: &str = "SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, b.size, \
     v.media_type, v.comment, v.created_by, v.created_at, v.deleted_at, b.encryption \
     FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash";

/// The SQL that counts one change of a node: `change_count` wraps around
/// past the largest integer (two's complement), as in every implementation.
pub(crate) const COUNT_CHANGE: &str = "change_count = CASE change_count WHEN 9223372036854775807 \
     THEN -9223372036854775807 - 1 ELSE change_count + 1 END";

/// A type a column can hold. Crate-private, unlike rusqlite's `FromSql`,
/// so that the public types ([`Id`], [`ContentHash`], …) implement no trait
/// of SQLite's binding.
pub(crate) trait Column: Sized {
    /// The value; `CORRUPT` for one of the wrong type or size, or text that
    /// is not UTF-8.
    fn column(v: ValueRef<'_>) -> Result<Self>;
}

/// The value of a type rusqlite reads.
fn from_sql<T: FromSql>(v: ValueRef<'_>) -> Result<T> {
    T::column_result(v).map_err(|e| fail(Code::Corrupt, format!("a stored value is damaged: {e}")))
}

macro_rules! column_from_sql {
    ($($t:ty),*) => {
        $(impl Column for $t {
            fn column(v: ValueRef<'_>) -> Result<Self> {
                from_sql(v)
            }
        })*
    };
}

column_from_sql!(i64, u32, bool, String, Vec<u8>, SqlValue, [u8; 16]);

impl<T: Column> Column for Option<T> {
    fn column(v: ValueRef<'_>) -> Result<Self> {
        match v {
            ValueRef::Null => Ok(None),
            v => T::column(v).map(Some),
        }
    }
}

/// A stored ID: a BLOB of 16 bytes.
impl Column for Id {
    fn column(v: ValueRef<'_>) -> Result<Self> {
        from_sql::<[u8; 16]>(v).map(Id)
    }
}

/// A stored hash: a BLOB of 32 bytes.
impl Column for ContentHash {
    fn column(v: ValueRef<'_>) -> Result<Self> {
        from_sql::<[u8; 32]>(v).map(ContentHash)
    }
}

/// A value bound as a parameter by [`params!`]: anything rusqlite binds, and
/// IDs and hashes as their bytes.
pub(crate) trait Param {
    /// The value as rusqlite binds it.
    fn param(&self) -> &dyn ToSql;
}

impl<T: ToSql> Param for T {
    fn param(&self) -> &dyn ToSql {
        self
    }
}

impl Param for Id {
    fn param(&self) -> &dyn ToSql {
        &self.0
    }
}

impl Param for ContentHash {
    fn param(&self) -> &dyn ToSql {
        &self.0
    }
}

impl Param for &Id {
    fn param(&self) -> &dyn ToSql {
        &self.0
    }
}

impl Param for &ContentHash {
    fn param(&self) -> &dyn ToSql {
        &self.0
    }
}

/// Typed columns of a row.
pub(crate) trait RowExt {
    /// Column `i` as `T`; a value of the wrong type or size, or text that is
    /// not UTF-8, is `CORRUPT`. `Option<T>` reads `NULL` as `None`.
    fn col<T: Column>(&self, i: usize) -> Result<T>;
}

impl RowExt for Row<'_> {
    fn col<T: Column>(&self, i: usize) -> Result<T> {
        T::column(self.get_ref(i).db()?)
    }
}

/// The bytes of a BLOB; anything else is `CORRUPT`.
pub(crate) fn blob(v: ValueRef<'_>) -> Result<&[u8]> {
    match v {
        ValueRef::Blob(b) => Ok(b),
        _ => Err(fail(Code::Corrupt, "a stored value is not a BLOB")),
    }
}

/// Stored text as a string, exactly; `CORRUPT` if it is not UTF-8.
pub(crate) fn utf8(b: &[u8]) -> Result<String> {
    String::from_utf8(b.to_vec()).map_err(|_| fail(Code::Corrupt, "stored text is not valid UTF-8"))
}

/// Runs a prepared query and turns every row into a value.
pub(crate) fn collect<T>(
    stmt: &mut Statement<'_>,
    params: impl Params,
    mut f: impl FnMut(&Row<'_>) -> Result<T>,
) -> Result<Vec<T>> {
    let mut rows = stmt.query(params).db()?;
    let mut found = Vec::new();
    while let Some(r) = rows.next().db()? {
        found.push(f(r)?);
    }
    Ok(found)
}

/// A value of any SQLite type, owned and byte for byte: text that is not
/// UTF-8 stays as it is.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum SqlValue {
    Null,
    Integer(i64),
    Real(f64),
    Text(Vec<u8>),
    Blob(Vec<u8>),
}

impl From<ValueRef<'_>> for SqlValue {
    fn from(v: ValueRef<'_>) -> SqlValue {
        match v {
            ValueRef::Null => SqlValue::Null,
            ValueRef::Integer(i) => SqlValue::Integer(i),
            ValueRef::Real(x) => SqlValue::Real(x),
            ValueRef::Text(b) => SqlValue::Text(b.to_vec()),
            ValueRef::Blob(b) => SqlValue::Blob(b.to_vec()),
        }
    }
}

impl FromSql for SqlValue {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        Ok(value.into())
    }
}

impl ToSql for SqlValue {
    fn to_sql(&self) -> rusqlite::Result<ToSqlOutput<'_>> {
        Ok(ToSqlOutput::Borrowed(match self {
            SqlValue::Null => ValueRef::Null,
            SqlValue::Integer(i) => ValueRef::Integer(*i),
            SqlValue::Real(x) => ValueRef::Real(*x),
            SqlValue::Text(b) => ValueRef::Text(b),
            SqlValue::Blob(b) => ValueRef::Blob(b),
        }))
    }
}

impl SqlValue {
    /// Text as it is stored.
    pub(crate) fn text(s: &str) -> SqlValue {
        SqlValue::Text(s.as_bytes().to_vec())
    }

    /// The bytes of text or a BLOB; `None` for anything else.
    pub(crate) fn bytes(&self) -> Option<&[u8]> {
        match self {
            SqlValue::Text(b) | SqlValue::Blob(b) => Some(b),
            _ => None,
        }
    }

    /// Orders values of any type as SQLite does: NULL, then numbers (an
    /// integer before an equal real), then text (byte order, which is code
    /// point order), then BLOBs byte by byte.
    pub(crate) fn sqlite_cmp(&self, other: &SqlValue) -> Ordering {
        use SqlValue::*;
        let rank = |v: &SqlValue| match v {
            Null => 0,
            Integer(_) | Real(_) => 1,
            Text(_) => 2,
            Blob(_) => 3,
        };
        match (self, other) {
            (Integer(p), Integer(q)) => p.cmp(q),
            // 1 and 1.0 are equal to SQLite: the integer first
            (Integer(p), Real(q)) => cmp_int_float(*p, *q).then(Ordering::Less),
            (Real(p), Integer(q)) => cmp_int_float(*q, *p).reverse().then(Ordering::Greater),
            (Real(p), Real(q)) => p.partial_cmp(q).unwrap_or(Ordering::Equal),
            (Text(p), Text(q)) | (Blob(p), Blob(q)) => p.cmp(q),
            _ => rank(self).cmp(&rank(other)),
        }
    }
}

/// Compares an integer with a real exactly, also beyond 2^53.
fn cmp_int_float(i: i64, f: f64) -> Ordering {
    const TWO_63: f64 = 9_223_372_036_854_775_808.0;
    if f.is_nan() {
        return Ordering::Greater;
    }
    if f >= TWO_63 {
        return Ordering::Less;
    }
    if f < -TWO_63 {
        return Ordering::Greater;
    }
    let t = f.trunc();
    i.cmp(&(t as i64)).then_with(|| 0.0f64.partial_cmp(&(f - t)).unwrap_or(Ordering::Equal))
}

/// A size or count the file stores, which cannot be negative.
pub(crate) fn unsigned(n: i64, what: &str) -> Result<u64> {
    u64::try_from(n).map_err(|_| fail(Code::Corrupt, format!("{what} is negative")))
}

/// A row that breaks the schema's CHECK constraints: a read-only open lets
/// one through (SPECIFICATION R10), so every read checks the values it uses.
fn broken(what: &str) -> Error {
    fail(Code::Corrupt, format!("a stored row breaks the schema: {what}"))
}

/// Column `i` as a flag of the schema: 0 or 1.
pub(crate) fn flag_col(r: &Row<'_>, i: usize) -> Result<bool> {
    match r.col::<i64>(i)? {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err(broken("a flag is neither 0 nor 1")),
    }
}

/// Column `i` as an `encryption` column of `blobs` or `previews`: whether
/// the value is sealed.
pub(crate) fn sealed_col(r: &Row<'_>, i: usize) -> Result<bool> {
    match r.col::<Option<String>>(i)?.as_deref() {
        None => Ok(false),
        Some("xchacha20poly1305") => Ok(true),
        Some(_) => Err(broken("an unknown encryption")),
    }
}

/// Column `i` as `blobs.compression`: whether the content is compressed.
pub(crate) fn compressed_col(r: &Row<'_>, i: usize) -> Result<bool> {
    match r.col::<Option<String>>(i)?.as_deref() {
        None => Ok(false),
        Some("deflate") => Ok(true),
        Some(_) => Err(broken("an unknown compression")),
    }
}

/// Text of at most `max` bytes, or `NULL`, or a BLOB (sealed).
fn short_text(v: ValueRef<'_>, max: usize, what: &str) -> Result<()> {
    match v {
        ValueRef::Null | ValueRef::Blob(_) => Ok(()),
        ValueRef::Text(t) if t.len() <= max => Ok(()),
        _ => Err(broken(what)),
    }
}

/// The CHECK constraints of a node row beyond the types of its columns.
#[allow(clippy::too_many_arguments)]
pub(crate) fn check_node_row(
    kind: Kind,
    parent: Option<Id>,
    name: ValueRef<'_>,
    mac: Option<&[u8]>,
    head: Option<Id>,
    keep: Option<i64>,
    deleted: Option<i64>,
) -> Result<()> {
    if (kind == Kind::Root) != parent.is_none() {
        return Err(broken("only the root has no parent"));
    }
    if keep.is_some_and(|k| k < 0) {
        return Err(broken("keep_copies is negative"));
    }
    if kind != Kind::File && (head.is_some() || keep != Some(0)) {
        return Err(broken("a folder has a head or keeps copies"));
    }
    let name_ok = match (kind, name, mac) {
        (Kind::Root, ValueRef::Text(t), _) => t.is_empty() && deleted.is_none(),
        (Kind::Root, _, _) => false,
        (_, ValueRef::Text(t), None) => std::str::from_utf8(t).map_or(true, crate::validation::valid_name),
        (_, ValueRef::Blob(_), Some(m)) => m.len() == 32,
        _ => false,
    };
    if !name_ok {
        return Err(broken("a node's name"));
    }
    Ok(())
}

/// The CHECK constraints of a version row beyond the types of its columns.
pub(crate) fn check_version_row(
    label: &str,
    media_type: &str,
    comment: ValueRef<'_>,
    created_by: ValueRef<'_>,
) -> Result<()> {
    let l = label.as_bytes();
    let label_ok = l.len() <= MAX_VERSION_BYTES
        && matches!(l.first(), Some(b'1'..=b'9'))
        && l.iter().all(|&b| b.is_ascii_digit() || b == b'.')
        && !label.contains("..")
        && !label.contains(".0")
        && !label.ends_with('.');
    if !label_ok {
        return Err(broken("a version string"));
    }
    if !stored_media_type(media_type) {
        return Err(broken("a version's media type"));
    }
    short_text(comment, MAX_COMMENT_BYTES, "a comment")?;
    short_text(created_by, MAX_CREATED_BY_BYTES, "an author")
}

/// The schema's check of `versions.media_type`: at most 255 bytes, GLOB
/// `[A-Za-z0-9]*/[A-Za-z0-9]*`; looser than [`crate::valid_media_type`].
fn stored_media_type(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() <= MAX_MEDIA_TYPE_BYTES
        && b.first().is_some_and(u8::is_ascii_alphanumeric)
        && b.windows(2).skip(1).any(|w| w[0] == b'/' && w[1].is_ascii_alphanumeric())
}

/// The CHECK constraints of a chunk.
pub(crate) fn check_chunk(seq: i64, size: i64) -> Result<()> {
    if seq < 0 || !(1..=MAX_CHUNK_SIZE as i64).contains(&size) {
        return Err(broken("a chunk's number or size"));
    }
    Ok(())
}

/// The CHECK constraints of a property of the container or a node.
pub(crate) fn check_property_row(key: &str, value: ValueRef<'_>) -> Result<()> {
    if key.is_empty() || key.len() > MAX_PROPERTY_KEY_BYTES {
        return Err(broken("a property's key"));
    }
    match value {
        ValueRef::Text(t) if t.len() > MAX_PROPERTY_VALUE_BYTES => Err(broken("a property's value")),
        _ => Ok(()),
    }
}

/// The CHECK constraints of a preview beyond the types of its columns.
pub(crate) fn check_preview(max_px: i64, media_type: &str) -> Result<()> {
    if !(16..=4096).contains(&max_px) || !["image/png", "image/jpeg", "image/webp"].contains(&media_type) {
        return Err(broken("a preview's size or media type"));
    }
    Ok(())
}

/// The CHECK constraints of a signature beyond the types of its columns.
pub(crate) fn check_signature(
    scope: &str,
    version: Option<Id>,
    scheme: &str,
    signer: ValueRef<'_>,
    public_key: Option<&[u8]>,
    signature: &[u8],
) -> Result<()> {
    let ok = match scope {
        "version" => version.is_some(),
        "container" => version.is_none(),
        _ => false,
    } && match scheme {
        "ed25519" => public_key.is_some_and(|k| k.len() == 32) && signature.len() == 64,
        "cms" => true,
        _ => false,
    } && !matches!(signer, ValueRef::Text(t) if t.len() > MAX_CREATED_BY_BYTES);
    if !ok {
        return Err(broken("a signature's scope, scheme, key or signer"));
    }
    Ok(())
}

/// The CHECK constraints of a tombstone beyond the types of its columns.
pub(crate) fn check_tombstone(kind: &str, node: Option<Id>, version: Option<&str>) -> Result<()> {
    match (kind, node, version) {
        ("node", None, None) | ("version", Some(_), Some(_)) => Ok(()),
        _ => Err(broken("a tombstone's kind")),
    }
}

/// The CHECK constraints of a registered extension table.
pub(crate) fn check_extension(name: &str, purpose: &str, owner: Option<&str>) -> Result<()> {
    if !crate::metadata::valid_extension_name(name)
        || purpose.is_empty()
        || purpose.len() > 65536
        || owner.is_some_and(|o| o.is_empty() || o.len() > MAX_CREATED_BY_BYTES)
    {
        return Err(broken("an extension table's name, purpose or owner"));
    }
    Ok(())
}

/// The CHECK constraints of a key wrapping beyond the types of its columns.
pub(crate) fn check_wrapping(kdf: &str, has_params: bool, label: ValueRef<'_>) -> Result<()> {
    let ok = match kdf {
        "argon2id" => has_params,
        "raw" => !has_params,
        _ => false,
    } && !matches!(label, ValueRef::Text(l) if l.len() > MAX_CREATED_BY_BYTES);
    if !ok {
        return Err(broken("a key wrapping's kdf or label"));
    }
    Ok(())
}

impl Inner {
    /// The values a query gives, one per row.
    pub(crate) fn rows<T>(
        &self,
        sql: &str,
        params: impl Params,
        f: impl FnMut(&Row<'_>) -> Result<T>,
    ) -> Result<Vec<T>> {
        collect(&mut *self.conn.prepare_cached(sql).db()?, params, f)
    }

    /// The value of the first row a query gives; `None` without rows.
    pub(crate) fn row<T>(
        &self,
        sql: &str,
        params: impl Params,
        f: impl FnOnce(&Row<'_>) -> Result<T>,
    ) -> Result<Option<T>> {
        let mut stmt = self.conn.prepare_cached(sql).db()?;
        let mut rows = stmt.query(params).db()?;
        match rows.next().db()? {
            Some(r) => f(r).map(Some),
            None => Ok(None),
        }
    }

    /// The nodes a query on [`NODE_SELECT`] returns.
    pub(crate) fn nodes(&self, sql: &str, params: impl Params) -> Result<Vec<Node>> {
        self.rows(sql, params, |r| {
            let id: Id = r.col(0)?;
            let kind = Kind::parse(&r.col::<String>(2)?).ok_or_else(|| fail(Code::Corrupt, "unknown node type"))?;
            let (parent, head, keep, deleted, mac) =
                (r.col(1)?, r.col(4)?, r.col::<Option<i64>>(7)?, r.col(12)?, r.col::<Option<Vec<u8>>>(13)?);
            check_node_row(kind, parent, r.get_ref(3).db()?, mac.as_deref(), head, keep, deleted)?;
            let (name, name_sealed) = self.open_name(id, r.get_ref(3).db()?)?;
            let keep_copies = match keep {
                None => None,
                Some(k) => Some(unsigned(k, "keep_copies")?),
            };
            Ok(Node {
                id,
                parent,
                kind,
                name,
                name_sealed,
                head,
                is_writable: flag_col(r, 5)?,
                is_deletable: flag_col(r, 6)?,
                keep_copies,
                // past the largest integer it wraps around: as unsigned it counts on
                change_count: r.col::<i64>(8)?,
                created_at: r.col(9)?,
                updated_at: r.col(10)?,
                changed_at: r.col(11)?,
                deleted_at: deleted,
                name_mac: mac,
            })
        })
    }

    /// The versions a query on [`VERSION_SELECT`] returns.
    pub(crate) fn versions(&self, sql: &str, params: impl Params) -> Result<Vec<Version>> {
        self.rows(sql, params, |r| {
            let id: Id = r.col(0)?;
            let Some(size) = r.col::<Option<i64>>(5)? else {
                return Err(fail(Code::Corrupt, format!("the content of version {id} is missing")));
            };
            let (comment_value, created_by_value) = (r.get_ref(7).db()?, r.get_ref(8).db()?);
            let (label, media_type): (String, String) = (r.col(3)?, r.col(6)?);
            check_version_row(&label, &media_type, comment_value, created_by_value)?;
            let has_text = comment_value != ValueRef::Null || created_by_value != ValueRef::Null;
            let (comment, _) = self.open_text(&version_context("comment", id), comment_value)?;
            let (created_by, _) = self.open_text(&version_context("created_by", id), created_by_value)?;
            Ok(Version {
                id,
                file: r.col(1)?,
                parent: r.col(2)?,
                label,
                hash: r.col(4)?,
                size: unsigned(size, "a content size")?,
                media_type,
                comment,
                created_by,
                created_at: r.col(9)?,
                deleted_at: r.col(10)?,
                sealed: sealed_col(r, 11)?,
                has_text,
            })
        })
    }

    /// Whether a query that selects one boolean gives true.
    pub(crate) fn flag(&self, sql: &str, params: impl Params) -> Result<bool> {
        let mut stmt = self.conn.prepare_cached(sql).db()?;
        stmt.query_row(params, |r| r.get::<_, bool>(0)).db()
    }

    /// The IDs a query selects.
    pub(crate) fn select_ids(&self, sql: &str, params: impl Params) -> Result<Vec<Id>> {
        self.rows(sql, params, |r| r.col(0))
    }
}

/// The associated data of a version's sealed comment or author.
pub(crate) fn version_context(column: &str, id: Id) -> Vec<u8> {
    crate::encryption::seal_context(&format!("versions.{column}"), &[&id.0])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn values_in_sqlite_order() {
        use Ordering::*;
        use SqlValue::*;
        for (x, y, want) in [
            (Null, Integer(0), Less),
            (Integer(1), Real(1.0), Less),
            (Real(1.0), Integer(1), Greater),
            (Integer(7), Real(6.5), Greater),
            (Integer(i64::MAX), Real(9.223_372_036_854_776e18), Less),
            (Integer(9_007_199_254_740_993), Real(9_007_199_254_740_992.0), Greater),
            (Real(2.5), Text(b"1".to_vec()), Less),
            (Text(b"b".to_vec()), Blob(vec![0]), Less),
            (Blob(vec![1]), Blob(vec![1, 0]), Less),
        ] {
            assert_eq!(x.sqlite_cmp(&y), want, "{x:?} {y:?}");
        }
    }
}
