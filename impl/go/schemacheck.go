package amqhora

import (
	"context"
	"database/sql"
	"regexp"
	"slices"
	"strings"
	"sync"
	"unicode/utf8"
)

type schemaObject struct{ typ, sql string }

// canonicalSchema returns the objects schemaSQL creates, as SQLite stores them
// and normalized, built once.
var canonicalSchema = sync.OnceValues(func() (map[string]schemaObject, error) { return schemaObjects(schemaSQL) })

// schemaObjects returns the objects schema creates, as SQLite stores them and
// normalized, by running it on a database in memory.
func schemaObjects(schema string) (map[string]schemaObject, error) {
	// sql.Open fails only for a driver name that is not registered, and this
	// package registers "sqlite" by importing the driver
	db, _ := sql.Open("sqlite", ":memory:")
	defer db.Close()
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(schema); err != nil {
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
}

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
	// every run of SQLite's white space is one space by now; strings.TrimSpace
	// would also trim Unicode spaces such as U+00A0 and U+0085
	return strings.Trim(whiteSpace.ReplaceAllString(sqlComment.ReplaceAllString(s, " "), " "), " ")
}

// optimisationIndexes are the indexes of the canonical schema that a file may
// lack: they were added after the first files were written and change no
// structure. Check reports a missing one, Repair creates it.
var optimisationIndexes = []string{"nodes_parent", "nodes_head", "tombstones_version"}

// checkSchema applies rules R9 and R12 of the format (SPECIFICATION section 5): every object of
// the canonical schema is there and unchanged (comments and white space
// aside), but for optimisationIndexes, which may be missing, and every other
// object is an extension table x_… or a derived table cache_… (with the
// shadow tables of an FTS5 table such as cache_search, which share its
// prefix), or an index on one.
func (c *Container) checkSchema(ctx context.Context) error {
	canonical, err := canonicalSchema()
	if err != nil {
		return err
	}
	// type, name and tbl_name are text, sql is text or NULL: anything else
	// (a BLOB, a number) the other libraries cannot read as text
	found := map[string]schemaObject{}
	err = c.eachRow(ctx, "SELECT type, name, tbl_name, sql, typeof(type) = 'text' AND typeof(name) = 'text' AND "+
		"typeof(tbl_name) = 'text' AND typeof(sql) IN ('text', 'null') FROM sqlite_schema", nil, func(rows *sql.Rows) error {
		var rawType, rawName, rawTable, rawText []byte
		var isText bool
		if err := rows.Scan(&rawType, &rawName, &rawTable, &rawText, &isText); err != nil {
			return err
		}
		if !isText {
			return fail(CodeNotAContainer, "the schema has an entry that is not text")
		}
		// R10: text in the schema that is not UTF-8 is damage, also in an
		// extension table's statement
		for _, b := range [][]byte{rawType, rawName, rawTable, rawText} {
			if !utf8.Valid(b) {
				return fail(CodeNotAContainer, "the schema has text that is not valid UTF-8")
			}
		}
		typ, name, table := string(rawType), string(rawName), string(rawTable)
		text := sql.NullString{String: string(rawText), Valid: rawText != nil}
		_, known := canonical[name]
		_, knownTable := canonical[table]
		switch {
		case known:
			found[name] = schemaObject{typ, normalizeSQL(text.String)}
		case !text.Valid && typ == "index" && knownTable:
			// SQLite's own index for a UNIQUE or PRIMARY KEY constraint
		case typ == "table" && text.Valid && sqliteInternalTables[name] == normalizeSQL(text.String):
			// SQLite's own table for AUTOINCREMENT or ANALYZE
		case (typ == "table" || typ == "index") && isExtensionTable(table):
			// an extension or derived table, or an index on one
		default:
			return fail(CodeNotAContainer, "unknown %s %s", typ, name)
		}
		return nil
	})
	if err != nil {
		return err
	}
	for name, want := range canonical {
		if _, there := found[name]; !there && slices.Contains(optimisationIndexes, name) {
			continue
		}
		if found[name] != want {
			return fail(CodeNotAContainer, "schema object %s is missing or changed", name)
		}
	}
	return nil
}

// isExtensionTable reports whether a table may be added to a container
// (rule R12): its name starts with x_ (app data) or cache_ (derived data).
func isExtensionTable(name string) bool {
	return strings.HasPrefix(name, "x_") || strings.HasPrefix(name, "cache_")
}

// missingIndexes returns the optimisation indexes the file lacks, and the SQL
// that creates each, in the order of optimisationIndexes.
func (c *Container) missingIndexes(ctx context.Context) (names, create []string, err error) {
	for _, name := range optimisationIndexes {
		var there bool
		err := c.conn.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'index' AND name = ?)",
			name).Scan(&there)
		if err != nil {
			return nil, nil, err
		}
		if !there {
			names = append(names, name)
			create = append(create, indexSQL[name])
		}
	}
	return names, create, nil
}

// indexSQL is the CREATE INDEX statement of each optimisation index, as
// schemaSQL has it.
var indexSQL = indexStatements(schemaSQL)

// indexStatements returns the CREATE INDEX statement of each optimisation
// index in schema, white space normalized; it panics if one is missing.
func indexStatements(schema string) map[string]string {
	out := map[string]string{}
	for _, stmt := range strings.Split(sqlComment.ReplaceAllString(schema, ""), ";") {
		fields := strings.Fields(stmt)
		if len(fields) >= 3 && fields[0] == "CREATE" && fields[1] == "INDEX" &&
			slices.Contains(optimisationIndexes, fields[2]) {
			out[fields[2]] = strings.Join(fields, " ")
		}
	}
	for _, name := range optimisationIndexes {
		if out[name] == "" {
			panic("amqhora: schema.sql has no index " + name)
		}
	}
	return out
}
