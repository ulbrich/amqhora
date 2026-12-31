//! Sealed values in the app's own tables (SPECIFICATION 2.11, "Values in
//! extension tables"): the app stores what [`Encryption::seal_value`]
//! returns, and a rekey finds it there and seals it again.

use crate::container::Inner;
use crate::encryption::{DataKey, SEALED_OVERHEAD, open_with, seal_context, sealed_header};
use crate::error::{Code, Db, Error, Result, fail};
use crate::groups::Encryption;
use crate::metadata::valid_extension_name;
use crate::rows::{RowExt, SqlValue};

/// One column of the primary key of a row in the app's own table, for
/// [`Encryption::seal_value`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyPart<'a> {
    /// A column `INTEGER` or `INT`.
    Integer(i64),
    /// A column `TEXT`.
    Text(&'a str),
    /// A column `BLOB`, such as the 16 bytes of an [`Id`](crate::Id).
    Blob(&'a [u8]),
}

impl KeyPart<'_> {
    fn kind(&self) -> KeyKind {
        match self {
            KeyPart::Integer(_) => KeyKind::Integer,
            KeyPart::Text(_) => KeyKind::Text,
            KeyPart::Blob(_) => KeyKind::Blob,
        }
    }

    /// The part in the row bytes: SQLite's code of its type, its length as 8
    /// bytes big-endian, and its bytes, so that no two keys look the same.
    fn encode(&self) -> Vec<u8> {
        let number;
        let (code, bytes): (u8, &[u8]) = match self {
            KeyPart::Integer(i) => {
                number = i.to_be_bytes();
                (1, &number)
            }
            KeyPart::Text(s) => (3, s.as_bytes()),
            KeyPart::Blob(b) => (4, b),
        };
        let mut out = vec![code];
        out.extend_from_slice(&(bytes.len() as u64).to_be_bytes());
        out.extend_from_slice(bytes);
        out
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum KeyKind {
    Integer,
    Text,
    Blob,
}

/// Binds a sealed value to its table, column and row.
fn value_context(table: &str, column: &str, row: &[KeyPart<'_>]) -> Vec<u8> {
    let parts: Vec<Vec<u8>> = row.iter().map(KeyPart::encode).collect();
    seal_context(&format!("{table}.{column}"), &parts.iter().map(Vec::as_slice).collect::<Vec<_>>())
}

/// `name` as an identifier in SQL.
fn quoted(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

/// A table of an app that can hold sealed values: `STRICT`, so that a key
/// has one type, and with a primary key of integers, text and BLOBs.
struct ValueTable {
    name: String,
    /// The primary key, in its order.
    key: Vec<(String, KeyKind)>,
    /// The columns that can hold a sealed value, in the table's order.
    columns: Vec<String>,
}

impl ValueTable {
    /// Finds the sealed values of `column` under the header `?`, by key.
    fn find_sql(&self, column: &str) -> String {
        let (table, column) = (quoted(&self.name), quoted(column));
        let list = |suffix: &str| {
            self.key.iter().map(|(k, _)| format!("{}{suffix}", quoted(k))).collect::<Vec<_>>().join(", ")
        };
        format!(
            "SELECT {}, {column} FROM {table} WHERE typeof({column}) = 'blob' AND length({column}) >= {SEALED_OVERHEAD} \
             AND substr({column}, 1, 17) = ? ORDER BY {}",
            list(""),
            list(" COLLATE BINARY")
        )
    }

    fn row_sql(&self) -> String {
        self.key.iter().map(|(k, _)| format!("{} = ? COLLATE BINARY", quoted(k))).collect::<Vec<_>>().join(" AND ")
    }

    fn update_sql(&self, column: &str) -> String {
        format!("UPDATE {} SET {} = ? WHERE {}", quoted(&self.name), quoted(column), self.row_sql())
    }

    fn read_sql(&self, column: &str) -> String {
        format!("SELECT {} FROM {} WHERE {}", quoted(column), quoted(&self.name), self.row_sql())
    }
}

/// A sealed value a rekey found and could open: where it is, not what it
/// holds, since an app's table can be large.
pub(crate) struct SealedValue {
    table: usize,
    column: usize,
    row: Vec<SqlValue>,
}

/// What a rekey seals again in the app's tables.
pub(crate) struct ValuePlan {
    tables: Vec<ValueTable>,
    values: Vec<SealedValue>,
}

/// The key of a row as SQLite returned it.
fn key_parts(row: &[SqlValue]) -> Result<Vec<KeyPart<'_>>> {
    row.iter()
        .map(|v| match v {
            SqlValue::Integer(i) => Ok(KeyPart::Integer(*i)),
            SqlValue::Text(b) => std::str::from_utf8(b).map(KeyPart::Text).map_err(|_| ()),
            SqlValue::Blob(b) => Ok(KeyPart::Blob(b)),
            _ => Err(()),
        })
        .collect::<std::result::Result<_, ()>>()
        .map_err(|()| fail(Code::Corrupt, "a row with a sealed value has a damaged key"))
}

impl Encryption<'_> {
    /// Seals `plain` for one place in the app's own table and returns what
    /// to store there. Neither the password nor the data key leaves the
    /// library. The value opens only for the same `table`, `column` and
    /// `row` (the row's primary key, in the key's order), so nobody can move
    /// it to another row unnoticed; after changing a key or renaming a table
    /// or column, seal the value again.
    ///
    /// The table must exist, be `STRICT` and have a primary key of
    /// `INTEGER`, `TEXT` or `BLOB` columns; the column must be `BLOB` or
    /// `ANY` and outside the key ([`Error::InvalidArgument`]). Then a rekey,
    /// by any program, finds the value and seals it again. Store it as it
    /// is: a rekey does not find one inside other data, such as JSON.
    ///
    /// Seal and store inside one write transaction of the app's connection
    /// (`BEGIN IMMEDIATE`). Otherwise a rekey may come between the two, and
    /// nothing opens the value any more.
    ///
    /// `INVALID_TABLE` for a name that is no extension table's, then
    /// `NOT_ENCRYPTED` or `LOCKED`.
    pub fn seal_value(&self, table: &str, column: &str, row: &[KeyPart<'_>], plain: &[u8]) -> Result<Vec<u8>> {
        check_table_name(table)?;
        self.c.view(|i| {
            let key = i.require_key()?;
            i.check_value_place(table, column, row)?;
            i.seal_for(key, &value_context(table, column, row), plain)
        })
    }

    /// Opens a value that [`Encryption::seal_value`] sealed for this place:
    /// `INVALID_TABLE`, `NOT_ENCRYPTED`, `LOCKED`, and `CORRUPT` if it is
    /// damaged, from another place or sealed with another data key.
    pub fn open_value(&self, table: &str, column: &str, row: &[KeyPart<'_>], sealed: &[u8]) -> Result<Vec<u8>> {
        check_table_name(table)?;
        self.c.view(|i| {
            i.require_key()?;
            i.open(&value_context(table, column, row), sealed)
        })
    }
}

fn check_table_name(table: &str) -> Result<()> {
    ensure!(valid_extension_name(table), Code::InvalidTable, "{table:?} is not x_… or cache_… with a-z, 0-9 and _");
    Ok(())
}

impl Inner {
    /// Whether a rekey would find a value sealed for this place.
    fn check_value_place(&self, table: &str, column: &str, row: &[KeyPart<'_>]) -> Result<()> {
        let invalid = |m: String| Err(Error::InvalidArgument(m));
        let Some(found) = self.value_table(table)? else {
            return invalid(format!("{table} is not a STRICT table with a primary key of INTEGER, TEXT or BLOB"));
        };
        if !found.columns.iter().any(|c| c == column) {
            return invalid(format!("{table} has no column {column:?} of type BLOB or ANY outside its key"));
        }
        if !found.key.iter().map(|(_, kind)| *kind).eq(row.iter().map(KeyPart::kind)) {
            return invalid(format!("the row does not match the primary key of {table}"));
        }
        // a collation or function only the app's connection has would make
        // the rekey fail: better now
        self.conn.prepare_cached(&found.find_sql(column)).db()?;
        self.conn.prepare_cached(&found.update_sql(column)).db()?;
        Ok(())
    }

    /// The table `name` if it can hold sealed values.
    fn value_table(&self, name: &str) -> Result<Option<ValueTable>> {
        let strict =
            "SELECT EXISTS (SELECT 1 FROM pragma_table_list(?) WHERE schema = 'main' AND type = 'table' AND strict)";
        if !self.flag(strict, [name])? {
            return Ok(None);
        }
        let info =
            self.rows("SELECT name, upper(type), pk, hidden FROM pragma_table_xinfo(?) ORDER BY cid", [name], |r| {
                Ok((r.col::<String>(0)?, r.col::<String>(1)?, r.col::<i64>(2)?, r.col::<i64>(3)?))
            })?;
        let (mut key, mut columns) = (Vec::new(), Vec::new());
        for (column, declared, pk, hidden) in info {
            if pk > 0 {
                let kind = match declared.as_str() {
                    "INTEGER" | "INT" => KeyKind::Integer,
                    "TEXT" => KeyKind::Text,
                    "BLOB" => KeyKind::Blob,
                    _ => return Ok(None),
                };
                key.push((pk, column, kind));
            } else if hidden == 0 && matches!(declared.as_str(), "BLOB" | "ANY") {
                columns.push(column);
            }
        }
        key.sort_unstable_by_key(|(pk, ..)| *pk);
        let key: Vec<_> = key.into_iter().map(|(_, column, kind)| (column, kind)).collect();
        Ok((!key.is_empty()).then(|| ValueTable { name: name.into(), key, columns }))
    }

    /// Finds every value sealed with `from` in the apps' tables: by table
    /// name, then the column's place, then the key. One that does not open
    /// is `CORRUPT`, as any other sealed value.
    pub(crate) fn check_values(&self, from: &DataKey) -> Result<ValuePlan> {
        // a virtual table has no root page
        let names = self.rows(
            "SELECT name FROM sqlite_schema WHERE type = 'table' AND rootpage > 0 \
             AND (substr(name, 1, 2) = 'x_' OR substr(name, 1, 6) = 'cache_') ORDER BY name",
            [],
            |r| r.col::<String>(0),
        )?;
        let mut plan = ValuePlan { tables: Vec::new(), values: Vec::new() };
        for name in names.iter().filter(|n| valid_extension_name(n)) {
            let Some(table) = self.value_table(name)? else { continue };
            for (column, column_name) in table.columns.iter().enumerate() {
                let mut found = self.conn.prepare(&table.find_sql(column_name)).db()?;
                let mut rows = found.query([&sealed_header(from)[..]]).db()?;
                while let Some(r) = rows.next().db()? {
                    let row = (0..table.key.len()).map(|k| r.col::<SqlValue>(k)).collect::<Result<Vec<_>>>()?;
                    let sealed: Vec<u8> = r.col(table.key.len())?;
                    let context = value_context(name, column_name, &key_parts(&row)?);
                    ensure!(
                        open_with(&from.seal, &from.id, &context, &sealed).is_some(),
                        Code::Corrupt,
                        "a sealed value in {name}.{column_name} does not open: it is damaged, or its row or name changed"
                    );
                    plan.values.push(SealedValue { table: plan.tables.len(), column, row });
                }
            }
            plan.tables.push(table);
        }
        Ok(plan)
    }

    /// Seals with `to` what [`Inner::check_values`] found, in that order.
    pub(crate) fn reseal_values(&self, plan: &ValuePlan, from: &DataKey, to: &DataKey) -> Result<()> {
        for v in &plan.values {
            let table = &plan.tables[v.table];
            let column = &table.columns[v.column];
            let context = value_context(&table.name, column, &key_parts(&v.row)?);
            let sealed: Vec<u8> = self
                .row(&table.read_sql(column), rusqlite::params_from_iter(&v.row), |r| r.col(0))?
                .ok_or_else(|| Error::Internal("a sealed value went".into()))?;
            let plain = open_with(&from.seal, &from.id, &context, &sealed)
                .ok_or_else(|| Error::Internal("a checked value changed".into()))?;
            let value = SqlValue::Blob(self.seal_for(to, &context, &plain)?);
            let changed = self
                .conn
                .prepare_cached(&table.update_sql(column))
                .db()?
                .execute(rusqlite::params_from_iter(std::iter::once(&value).chain(&v.row)))
                .db()?;
            if changed != 1 {
                return Err(Error::Internal(format!("{changed} rows of {} have one key", table.name)));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Every implementation must bind a value to the same bytes.
    #[test]
    fn the_context_is_the_formats() {
        let row = [KeyPart::Blob(&[7, 8]), KeyPart::Integer(-2), KeyPart::Text("é")];
        let mut want = b"x_acme_notes.body\0".to_vec();
        want.extend([4, 0, 0, 0, 0, 0, 0, 0, 2, 7, 8]);
        want.extend([1, 0, 0, 0, 0, 0, 0, 0, 8, 255, 255, 255, 255, 255, 255, 255, 254]);
        want.extend([3, 0, 0, 0, 0, 0, 0, 0, 2, 0xc3, 0xa9]);
        assert_eq!(value_context("x_acme_notes", "body", &row), want);
    }
}
