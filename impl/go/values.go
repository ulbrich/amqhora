package amqhora

import (
	"cmp"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"slices"
	"strings"
	"unicode/utf8"
)

// Sealed values in the app's own tables (SPECIFICATION 2.11, "Values in
// extension tables"): the app stores what SealValue returns, and a rekey
// finds it there and seals it again.

// SealValue seals plain for one place in the app's own table and returns
// what to store there. Neither the password nor the data key leaves the
// package. The value opens only for the same table, column and row (the
// row's primary key, in the key's order: int, int64, string or []byte), so
// nobody can move it to another row unnoticed; after changing a key or
// renaming a table or column, seal the value again.
//
// The table must exist, be STRICT and have a primary key of INTEGER, TEXT or
// BLOB columns; the column must be BLOB or ANY and outside the key
// (ErrInvalidArgument). Then a rekey, by any program, finds the value and
// seals it again. Store it as it is: a rekey does not find one inside other
// data, such as JSON.
//
// Seal and store inside one write transaction of the app's connection
// (BEGIN IMMEDIATE). Otherwise a rekey may come between the two, and nothing
// opens the value any more.
//
// ErrInvalidTable for a name that is no extension table's, then
// ErrNotEncrypted or ErrLocked.
func (g Encryption) SealValue(ctx context.Context, table, column string, row []any, plain []byte) (sealed []byte, err error) {
	c := g.c
	if err := checkValueTable(table); err != nil {
		return nil, err
	}
	err = c.view(ctx, func() error {
		if err := c.requireKey(ctx); err != nil {
			return err
		}
		key, err := keyParts(row)
		if err != nil {
			return err
		}
		if err := c.checkValuePlace(ctx, table, column, key); err != nil {
			return err
		}
		sealed, err = c.seal(c.random, valueContext(table, column, key), plain)
		return err
	})
	return sealed, err
}

// OpenValue opens a value that SealValue sealed for this place:
// ErrInvalidTable, ErrNotEncrypted, ErrLocked, and ErrCorrupt if it is
// damaged, from another place or sealed with another data key.
func (g Encryption) OpenValue(ctx context.Context, table, column string, row []any, sealed []byte) (plain []byte, err error) {
	c := g.c
	if err := checkValueTable(table); err != nil {
		return nil, err
	}
	err = c.view(ctx, func() error {
		if err := c.requireKey(ctx); err != nil {
			return err
		}
		key, err := keyParts(row)
		if err != nil {
			return err
		}
		plain, err = c.open(valueContext(table, column, key), sealed)
		return err
	})
	return plain, err
}

func checkValueTable(table string) error {
	return ensure(ValidExtensionName(table), CodeInvalidTable, "%q is not x_… or cache_… with a-z, 0-9 and _", table)
}

// keyKind is the type of a column of a primary key: SQLite's code in the row
// bytes of a sealed value's context.
type keyKind byte

const (
	keyInteger keyKind = 1
	keyText    keyKind = 3
	keyBlob    keyKind = 4
)

// keyKinds are the declared types a key column can have.
var keyKinds = map[string]keyKind{"INTEGER": keyInteger, "INT": keyInteger, "TEXT": keyText, "BLOB": keyBlob}

// keyPart is one column of a row's key: an int64, a string or a []byte.
type keyPart struct {
	kind  keyKind
	value any
}

// keyParts checks the row of an app's call.
func keyParts(row []any) ([]keyPart, error) {
	parts := make([]keyPart, len(row))
	for i, value := range row {
		switch v := value.(type) {
		case int:
			parts[i] = keyPart{keyInteger, int64(v)}
		case int64:
			parts[i] = keyPart{keyInteger, v}
		case string:
			if !utf8.ValidString(v) {
				return nil, invalidArgument("the row's key is not valid UTF-8")
			}
			parts[i] = keyPart{keyText, v}
		case []byte:
			parts[i] = keyPart{keyBlob, v}
		default:
			return nil, invalidArgument("a row's key is made of int, int64, string and []byte, not %T", value)
		}
	}
	return parts, nil
}

// valueContext binds a sealed value to its table, column and row. Each part
// of the key comes with its type and length, so that no two keys look the
// same.
func valueContext(table, column string, row []keyPart) []byte {
	var key []byte
	for _, part := range row {
		var value []byte
		switch v := part.value.(type) {
		case int64:
			value = be64(v)
		case string:
			value = []byte(v)
		case []byte:
			value = v
		}
		key = append(key, byte(part.kind))
		key = append(key, be64(int64(len(value)))...)
		key = append(key, value...)
	}
	return sealContext(table+"."+column, key)
}

// valueTable is a table of an app that can hold sealed values: STRICT, so
// that a key has one type, and with a primary key of integers, text and
// BLOBs.
type valueTable struct {
	name    string
	key     []keyColumn // in the key's order
	columns []string    // those that can hold a sealed value, in the table's order
}

type keyColumn struct {
	position int
	name     string
	kind     keyKind
}

// quoted is name as an identifier in SQL.
func quoted(name string) string { return `"` + strings.ReplaceAll(name, `"`, `""`) + `"` }

// keySQL joins the quoted columns of the key, each followed by suffix.
func (t *valueTable) keySQL(suffix, separator string) string {
	parts := make([]string, len(t.key))
	for i, k := range t.key {
		parts[i] = quoted(k.name) + suffix
	}
	return strings.Join(parts, separator)
}

// findSQL selects the keys of the rows whose column holds a value sealed
// under the header ?, in the key's order.
func (t *valueTable) findSQL(column string) string {
	c := quoted(column)
	return fmt.Sprintf("SELECT %s FROM %s WHERE typeof(%s) = 'blob' AND length(%[3]s) >= %[4]d "+
		"AND substr(%[3]s, 1, %[5]d) = ? ORDER BY %[6]s",
		t.keySQL("", ", "), quoted(t.name), c, sealedOverhead, 1+keyIDSize, t.keySQL(" COLLATE BINARY", ", "))
}

func (t *valueTable) rowSQL() string { return " WHERE " + t.keySQL(" = ? COLLATE BINARY", " AND ") }

func (t *valueTable) readSQL(column string) string {
	return "SELECT " + quoted(column) + " FROM " + quoted(t.name) + t.rowSQL()
}

func (t *valueTable) updateSQL(column string) string {
	return "UPDATE " + quoted(t.name) + " SET " + quoted(column) + " = ?" + t.rowSQL()
}

// checkValuePlace: would a rekey find a value sealed for this place? Else an
// error matching ErrInvalidArgument.
func (c *Container) checkValuePlace(ctx context.Context, table, column string, row []keyPart) error {
	t, err := c.valueTable(ctx, table)
	if err != nil {
		return err
	}
	if t == nil {
		return invalidArgument("%s is not a STRICT table with a primary key of INTEGER, TEXT or BLOB", table)
	}
	if !slices.Contains(t.columns, column) {
		return invalidArgument("%s has no column %q of type BLOB or ANY outside its key", table, column)
	}
	if !slices.EqualFunc(t.key, row, func(k keyColumn, p keyPart) bool { return k.kind == p.kind }) {
		return invalidArgument("the row does not match the primary key of %s", table)
	}
	// a collation or function only the app's connection has would make the
	// rekey fail: better now
	ignore := func(*sql.Rows) error { return nil }
	if err := c.eachRow(ctx, "EXPLAIN "+t.findSQL(column), make([]any, 1), ignore); err != nil {
		return err
	}
	return c.eachRow(ctx, "EXPLAIN "+t.updateSQL(column), make([]any, 1+len(t.key)), ignore)
}

// valueTable returns the table name if it can hold sealed values, else nil.
func (c *Container) valueTable(ctx context.Context, name string) (*valueTable, error) {
	strict, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM pragma_table_list(?) "+
		"WHERE schema = 'main' AND type = 'table' AND strict)", name)
	if err != nil || !strict {
		return nil, err
	}
	t, usable := &valueTable{name: name}, true
	err = c.eachRow(ctx, "SELECT name, upper(type), pk, hidden FROM pragma_table_xinfo(?) ORDER BY cid", []any{name},
		func(rows *sql.Rows) error {
			var column, declared string
			var position, hidden int
			if err := rows.Scan(&column, &declared, &position, &hidden); err != nil {
				return err
			}
			if position > 0 {
				kind, ok := keyKinds[declared]
				usable = usable && ok
				t.key = append(t.key, keyColumn{position, column, kind})
			} else if hidden == 0 && (declared == "BLOB" || declared == "ANY") {
				t.columns = append(t.columns, column)
			}
			return nil
		})
	if err != nil || !usable || len(t.key) == 0 {
		return nil, err
	}
	slices.SortFunc(t.key, func(a, b keyColumn) int { return cmp.Compare(a.position, b.position) })
	return t, nil
}

// storedValue is where a rekey found a sealed value that opens; not what it
// holds, since an app's table can be large.
type storedValue struct {
	table  *valueTable
	column string
	row    []keyPart
}

// checkValues finds every value sealed with the key from in the apps'
// tables: by table name, then the column's place, then the key. One that
// does not open is ErrCorrupt.
func (c *Container) checkValues(ctx context.Context, from *dataKey) ([]storedValue, error) {
	var names []string
	// a virtual table has no root page
	if err := c.eachRow(ctx, "SELECT name FROM sqlite_schema WHERE type = 'table' AND rootpage > 0 "+
		"AND (substr(name, 1, 2) = 'x_' OR substr(name, 1, 6) = 'cache_') ORDER BY name", nil, func(rows *sql.Rows) error {
		var name string
		err := rows.Scan(&name)
		names = append(names, name)
		return err
	}); err != nil {
		return nil, err
	}
	header := append([]byte{sealedVersion}, from.id[:]...)
	var found []storedValue
	for _, name := range names {
		if !ValidExtensionName(name) {
			continue
		}
		t, err := c.valueTable(ctx, name)
		if err != nil {
			return nil, err
		}
		if t == nil {
			continue
		}
		for _, column := range t.columns {
			start := len(found)
			if err := c.eachRow(ctx, t.findSQL(column), []any{header}, func(rows *sql.Rows) error {
				row, err := t.scanKey(rows)
				found = append(found, storedValue{t, column, row})
				return err
			}); err != nil {
				return nil, err
			}
			for _, v := range found[start:] {
				if _, err := c.openStored(ctx, v, from); err != nil {
					return nil, err
				}
			}
		}
	}
	return found, nil
}

// scanKey reads the key of a row that findSQL found.
func (t *valueTable) scanKey(rows *sql.Rows) ([]keyPart, error) {
	values := make([]any, len(t.key))
	into := make([]any, len(t.key))
	for i := range values {
		into[i] = &values[i]
	}
	if err := rows.Scan(into...); err != nil {
		return nil, err
	}
	row, err := keyParts(values)
	if err != nil {
		return nil, fail(CodeCorrupt, "a row of %s with a sealed value has a damaged key", t.name)
	}
	return row, nil
}

// args are the parameters of rowSQL.
func (v storedValue) args() []any {
	args := make([]any, len(v.row))
	for i, part := range v.row {
		args[i] = part.value
	}
	return args
}

// openStored reads and opens v, sealed with the key from.
func (c *Container) openStored(ctx context.Context, v storedValue, from *dataKey) ([]byte, error) {
	var sealed []byte
	if err := c.conn.QueryRowContext(ctx, v.table.readSQL(v.column), v.args()...).Scan(&sealed); err != nil {
		return nil, err
	}
	plain, err := openWith(from.seal, from.id, valueContext(v.table.name, v.column, v.row), sealed)
	if errors.Is(err, errSealed) {
		return nil, fail(CodeCorrupt, "a sealed value in %s.%s does not open: it is damaged, or its row or name changed",
			v.table.name, v.column)
	}
	return plain, err
}

// resealValues seals with c.key, the new key, what checkValues found, sealed
// with the key from now, in that order.
func (c *Container) resealValues(ctx context.Context, values []storedValue, from *dataKey) error {
	for _, v := range values {
		plain, err := c.openStored(ctx, v, from)
		if err != nil {
			return err
		}
		value := openedValue{place: valueContext(v.table.name, v.column, v.row), plain: plain}
		err = c.resealValue(ctx, v.table.updateSQL(v.column), value, v.args()...)
		clear(plain)
		if err != nil {
			return err
		}
	}
	return nil
}
