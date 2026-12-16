package amqhora

import (
	"context"
	"database/sql"
	"strings"
)

// maxStatements bounds the statement cache; SQL beyond it runs unprepared.
const maxStatements = 512

// dbConn is the one connection of a container with a cache of prepared
// statements, so that SQLite parses each SQL text once per connection
// instead of on every call. A statement whose rows are still open cannot run
// again (it would be reset under the reader), so query marks it busy until
// its rows are closed, and SQL that meets a busy statement runs unprepared.
// QueryContext of the embedded connection does not use the cache.
//
// Only plain DML and transaction control is cached: schema changes,
// pragmas, VACUUM and ATTACH run as before. SQLite prepares a cached
// statement again by itself after a schema change; forget drops them all
// anyway when the container changes its schema (merge suspends triggers,
// VACUUM) and before the connection closes.
type dbConn struct {
	*sql.Conn
	stmts map[string]*sql.Stmt
	busy  map[string]bool
}

func newDBConn(conn *sql.Conn) *dbConn {
	return &dbConn{Conn: conn, stmts: map[string]*sql.Stmt{}, busy: map[string]bool{}}
}

// cachedPrefixes are the statements the cache keeps.
var cachedPrefixes = []string{"SELECT", "INSERT", "UPDATE", "DELETE", "WITH", "REPLACE", "BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE"}

// cacheable reports whether query is a statement the cache keeps.
func cacheable(query string) bool {
	q := strings.TrimLeft(query, " \t\r\n")
	for _, p := range cachedPrefixes {
		if len(q) >= len(p) && strings.EqualFold(q[:len(p)], p) {
			return true
		}
	}
	return false
}

// stmt returns the cached statement for query, preparing it on first use;
// nil if query is not cached or preparing failed (the caller then runs it
// unprepared, which reports the same error).
func (d *dbConn) stmt(ctx context.Context, query string) *sql.Stmt {
	if d.busy[query] {
		return nil
	}
	if s, ok := d.stmts[query]; ok {
		return s
	}
	if len(d.stmts) >= maxStatements || !cacheable(query) {
		return nil
	}
	s, err := d.Conn.PrepareContext(ctx, query)
	if err != nil {
		return nil
	}
	d.stmts[query] = s
	return s
}

func (d *dbConn) ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error) {
	if s := d.stmt(ctx, query); s != nil {
		return s.ExecContext(ctx, args...)
	}
	return d.Conn.ExecContext(ctx, query, args...)
}

// QueryRowContext is safe with the cache: Scan reads the row and resets the
// statement before anything else runs.
func (d *dbConn) QueryRowContext(ctx context.Context, query string, args ...any) *sql.Row {
	if s := d.stmt(ctx, query); s != nil {
		return s.QueryRowContext(ctx, args...)
	}
	return d.Conn.QueryRowContext(ctx, query, args...)
}

// query is QueryContext through the cache. The caller must call done, which
// closes the rows, before it runs the same SQL again.
func (d *dbConn) query(ctx context.Context, query string, args ...any) (rows *sql.Rows, done func(), err error) {
	s := d.stmt(ctx, query)
	if s == nil {
		rows, err = d.Conn.QueryContext(ctx, query, args...)
	} else {
		rows, err = s.QueryContext(ctx, args...)
	}
	if err != nil {
		return nil, nil, err
	}
	if s == nil {
		return rows, func() { rows.Close() }, nil
	}
	d.busy[query] = true
	return rows, func() {
		rows.Close()
		delete(d.busy, query)
	}, nil
}

// forget closes every cached statement.
func (d *dbConn) forget() {
	for q, s := range d.stmts {
		_ = s.Close()
		delete(d.stmts, q)
	}
}

func (d *dbConn) Close() error {
	d.forget()
	return d.Conn.Close()
}
