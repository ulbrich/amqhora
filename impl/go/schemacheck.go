package amqhora

import (
	"context"
	"database/sql"
	"regexp"
	"strings"
	"sync"
)

type schemaObject struct{ typ, sql string }

// canonicalSchema returns the objects schemaSQL creates, as SQLite stores them
// and normalized, by running it on a database in memory once.
var canonicalSchema = sync.OnceValues(func() (map[string]schemaObject, error) {
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		return nil, err
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(schemaSQL); err != nil {
		return nil, err
	}
	rows, err := db.Query("SELECT type, name, sql FROM sqlite_schema WHERE sql IS NOT NULL")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	objects := map[string]schemaObject{}
	for rows.Next() {
		var typ, name, text string
		if err := rows.Scan(&typ, &name, &text); err != nil {
			return nil, err
		}
		objects[name] = schemaObject{typ, normalizeSQL(text)}
	}
	return objects, rows.Err()
})

var (
	sqlComment = regexp.MustCompile(`--[^\n]*`)
	whiteSpace = regexp.MustCompile(`[ \t\n\f\r]+`) // SQLite's white space; U+00A0 is part of a name to SQLite
)

// sqliteInternalTables are the tables SQLite adds on its own: for
// AUTOINCREMENT (allowed in extension tables) and for ANALYZE. Name → their
// fixed SQL, normalized.
var sqliteInternalTables = map[string]string{
	"sqlite_sequence": "CREATE TABLE sqlite_sequence(name,seq)",
	"sqlite_stat1":    "CREATE TABLE sqlite_stat1(tbl,idx,stat)",
	"sqlite_stat4":    "CREATE TABLE sqlite_stat4(tbl,idx,neq,nlt,ndlt,sample)",
}

// normalizeSQL drops "--" comments and turns every run of white space into one
// space, so that comments, line endings and alignment do not count when
// comparing a file's schema with the canonical one. (The schema has no "--"
// inside strings.)
func normalizeSQL(s string) string {
	return strings.TrimSpace(whiteSpace.ReplaceAllString(sqlComment.ReplaceAllString(s, " "), " "))
}

// checkSchema applies rules R9 and R12 of the format (README section 5): every object of
// the canonical schema is there and unchanged (comments and white space
// aside), and every other object is an extension table x_… or an index on one.
func (c *Container) checkSchema(ctx context.Context) error {
	canonical, err := canonicalSchema()
	if err != nil {
		return err
	}
	rows, err := c.conn.QueryContext(ctx, "SELECT type, name, tbl_name, sql FROM sqlite_schema")
	if err != nil {
		return err
	}
	defer rows.Close()
	found := map[string]schemaObject{}
	for rows.Next() {
		var typ, name, table string
		var text sql.NullString
		if err := rows.Scan(&typ, &name, &table, &text); err != nil {
			return err
		}
		_, known := canonical[name]
		_, knownTable := canonical[table]
		switch {
		case known:
			found[name] = schemaObject{typ, normalizeSQL(text.String)}
		case !text.Valid && typ == "index" && knownTable:
			// SQLite's own index for a UNIQUE or PRIMARY KEY constraint
		case typ == "table" && text.Valid && sqliteInternalTables[name] == normalizeSQL(text.String):
			// SQLite's own table for AUTOINCREMENT or ANALYZE
		case (typ == "table" || typ == "index") && strings.HasPrefix(table, "x_"):
			// an extension table, or an index on one
		default:
			return fail(CodeNotAContainer, "unknown %s %s", typ, name)
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for name, want := range canonical {
		if found[name] != want {
			return fail(CodeNotAContainer, "schema object %s is missing or changed", name)
		}
	}
	return nil
}
