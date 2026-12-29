package amqhora

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"modernc.org/sqlite" // pure Go SQLite, bundled: the minimum version is always met
	sqlite3 "modernc.org/sqlite/lib"
)

// ApplicationID is PRAGMA application_id of every container: "AMQ1".
const ApplicationID = 0x414D5131

// FormatVersion is the specification version this package implements
// (meta.format_version).
const FormatVersion = "1.0"

// PackageVersion is the version of this package, written to meta.created_by
// by default.
const PackageVersion = "0.1.0-dev.1"

// DefaultChunkSize is the default size of the chunks content is stored in.
const DefaultChunkSize = 4 << 20

// MaxChunkSize is the largest allowed chunk size.
const MaxChunkSize = 64 << 20

// Memory is the path of a container that lives in memory only.
const Memory = ":memory:"

// Container is an open Amqhora container. It is safe for concurrent use; its
// operations run one at a time on one SQLite connection.
type Container struct {
	sem    chan struct{} // one slot: held by the operation that runs (lock)
	db     *sql.DB
	conn   *dbConn // the one connection every operation uses, with its prepared statements
	clock  Clock
	ids    IDSource
	info   Info
	closed bool // guarded by sem

	random                   io.Reader
	argonMemory, argonPasses uint32
	key                      *dataKey // nil while locked
	serial                   uint64   // the order in which Merge locks two containers

	dbPath     string // the absolute path of the file; "" in memory
	fullSync   bool   // WithFullSync, also for OpenAppDB
	walOnClose bool   // set once Create or Open succeeded: Close switches back from WAL (rule R6)
	readOnly   bool   // opened with ReadOnly

	groups groups     // group commit (commit.go)
	group  *openGroup // the group of writes whose transaction is open; guarded by sem

	// guard, while on, holds the statements compiled on conn to what a
	// function of WithTransaction may do (WriteTx.Exec)
	guard *appGuard
	// then is the WriteTx whose callback runs, if one does; a call on the
	// container from its goroutine fails instead of waiting for the lock
	then atomic.Pointer[WriteTx]

	// cache_search was made or refreshed on this connection, and no other
	// connection had committed then (PRAGMA data_version)
	searchTrusted     bool
	searchDataVersion int64
	// searchIndex, on a container opened read-only, is the temporary
	// database that holds the search index in place of the file's
	// cache_search; opened by the first search
	searchIndex *searchIndex
}

// Info is what the format records about a container (the meta table). It
// never changes.
type Info struct {
	ContainerID      ID        // identity of this container; copies of it share it
	FormatVersion    string    // specification version it was written for, e.g. "1.0"
	MinReaderVersion string    // oldest specification version a reader needs
	CreatedAt        time.Time // UTC
	CreatedBy        string    // the app or library that created it, e.g. "ExampleApp 2.3.0"
	DocumentType     string    // e.g. "application/vnd.example.project"; empty if not set
	ChunkSize        int       // size in bytes of the chunks new content is split into
}

// Create makes a new container at path, which must not exist; if creating
// fails, nothing is left behind. Use Memory for a container in memory. An
// invalid option returns an error matching ErrInvalidArgument.
func Create(ctx context.Context, path string, opts ...CreateOption) (*Container, error) {
	o := buildCreateOptions(opts)
	if err := o.check(); err != nil {
		return nil, err
	}
	if o.chunkSize < 1 || o.chunkSize > MaxChunkSize {
		return nil, invalidArgument("chunk size %d is not between 1 and %d", o.chunkSize, MaxChunkSize)
	}
	if len(o.createdBy) > maxCreatedByBytes || !utf8.ValidString(o.createdBy) {
		return nil, invalidArgument("created-by is longer than %d bytes or not valid UTF-8", maxCreatedByBytes)
	}
	if o.documentType != nil && !ValidMediaType(*o.documentType) {
		return nil, invalidArgument("document type %q is not a media type", *o.documentType)
	}
	if path != Memory {
		// O_EXCL: fails if the file exists, also when another process creates it now
		f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o666)
		if err != nil {
			return nil, err
		}
		if err := f.Close(); err != nil {
			return nil, err
		}
	}
	c, err := connect(ctx, path, o.openOptions)
	if err == nil {
		err = c.initialize(ctx, o)
		if err != nil {
			c.Close()
		}
	}
	if err != nil {
		if path != Memory {
			for _, f := range []string{path, path + "-journal", path + "-wal", path + "-shm"} {
				os.Remove(f)
			}
		}
		return nil, err
	}
	c.walOnClose = c.dbPath != ""
	return c, nil
}

// Open opens an existing container at path. It returns ErrNotAContainer if
// the file is not one (also a directory, or if its schema has unknown
// triggers or views or lacks a part), ErrCorrupt if it is damaged, and
// ErrUnsupportedVersion if it needs a newer version of this package. An
// invalid option returns an error matching ErrInvalidArgument.
func Open(ctx context.Context, path string, opts ...OpenOption) (*Container, error) {
	o := buildOpenOptions(opts)
	if err := o.check(); err != nil {
		return nil, err
	}
	if st, err := os.Stat(path); err != nil {
		return nil, err
	} else if st.IsDir() {
		// SQLite cannot open it; like any other file that is not a container
		return nil, fail(CodeNotAContainer, "%s is a directory", path)
	}
	c, err := connect(ctx, path, o)
	if err != nil {
		return nil, err
	}
	if c.info, err = c.check(ctx); err != nil {
		c.Close()
		if se := (*sqlite.Error)(nil); errors.As(err, &se) && se.Code()&0xff == sqlite3.SQLITE_CORRUPT {
			return nil, failWith(CodeCorrupt, err, "SQLite finds damage")
		}
		return nil, err
	}
	// a read-only container never writes the file, not even to leave WAL
	c.walOnClose = !o.readOnly
	return c, nil
}

// fileURI returns the SQLite URI of an absolute path. On Windows the path
// "C:\x" becomes "file:///C:/x": without the third slash, "C:" would be read as
// the URI's host, which SQLite refuses.
func fileURI(abs string) string {
	return fileURIWith(abs, "mode=rw&"+defensiveParam)
}

// fileURIWith is fileURI with the query given.
func fileURIWith(abs, query string) string {
	p := filepath.ToSlash(abs)
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	return (&url.URL{Scheme: "file", Path: p, RawQuery: query}).String()
}

// OpenAppDB opens a database/sql handle on this container's file, for the
// app's own tables (rule R12): x_<vendor>_<name>, with foreign keys to the
// core tables. The package runs no SQL on them; this handle is the app's,
// with what every connection needs, set on each connection of its pool:
// foreign keys on (R3), trusted_schema off (R4) and a busy timeout of 5 s,
// as the package's.
//
// It uses this package's driver (modernc.org/sqlite), so both may work on
// the file at the same time in one process; a write waits for the other's.
// A file operation and the app's SQL are two transactions: they cannot
// commit together. A container in memory has no file to open
// (ErrInvalidArgument). WithWAL puts the file in WAL mode. The handle of a
// container opened with ReadOnly is read-only too (SQLite's read-only mode
// and query_only), and WithWAL is then ErrInvalidArgument. See the README,
// "Your own tables and SQL".
func (c *Container) OpenAppDB(ctx context.Context, opts ...AppDBOption) (*sql.DB, error) {
	var o appDBOptions
	for _, opt := range opts {
		opt(&o)
	}
	unlock, err := c.acquire(ctx)
	if err != nil {
		return nil, err
	}
	file, readOnly := c.dbPath, c.readOnly
	unlock()
	if file == "" {
		return nil, invalidArgument("a container in memory has no file to connect to")
	}
	if readOnly && o.wal {
		return nil, invalidArgument("a read-only container cannot put its file in WAL mode")
	}
	query := "mode=rw&_pragma=foreign_keys(1)&_pragma=trusted_schema(0)&_pragma=busy_timeout(5000)"
	if readOnly {
		query = "mode=ro&_pragma=query_only(1)&_pragma=foreign_keys(1)&_pragma=trusted_schema(0)&_pragma=busy_timeout(5000)"
	}
	if c.fullSync {
		query += "&_pragma=fullfsync(1)&_pragma=checkpoint_fullfsync(1)"
	}
	if o.wal {
		// every connection of the pool switches when it opens
		query += "&_pragma=journal_mode(WAL)"
	}
	db, err := sql.Open("sqlite", fileURIWith(file, query))
	if err != nil {
		return nil, err
	}
	if err := db.PingContext(ctx); err != nil {
		db.Close()
		return nil, err
	}
	if o.wal {
		// only a read opens the WAL and takes the lock that tells a closing
		// connection this one is here; the pool keeps the connection idle
		var mode string
		var n int64
		err := db.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode)
		if err == nil && !strings.EqualFold(mode, "wal") {
			err = fmt.Errorf("amqhora: the file stays in journal mode %s", mode)
		}
		if err == nil {
			err = db.QueryRowContext(ctx, "SELECT count(*) FROM meta").Scan(&n)
		}
		if err != nil {
			db.Close()
			return nil, err
		}
	}
	return db, nil
}

// switchFromWAL switches the file at abs back from WAL to journal_mode DELETE
// (rule R6), if no other connection has it open: it never waits, and leaves
// the file as it is when the switch fails, for the last one to close.
func switchFromWAL(abs string) {
	db, err := sql.Open("sqlite", fileURIWith(abs, "mode=rw"))
	if err != nil {
		return
	}
	defer db.Close()
	ctx := context.Background()
	var mode string
	if db.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode) != nil || !strings.EqualFold(mode, "wal") {
		return
	}
	_ = db.QueryRowContext(ctx, "PRAGMA journal_mode = DELETE").Scan(&mode)
}

// Rule R10: every connection is defensive (SQLITE_DBCONFIG_DEFENSIVE, which
// the driver sets right after sqlite3_open_v2 when the DSN asks for it) and
// bounded (sqlite3_limit), as in the other implementations.
const (
	defensiveParam = "_defensive=1"
	// maxValueBytes is SQLITE_LIMIT_LENGTH: the longest string or BLOB,
	// above every value the format stores (chunks are at most 64 MiB).
	maxValueBytes = 256 << 20
	// maxSQLBytes is SQLITE_LIMIT_SQL_LENGTH: the longest SQL statement.
	maxSQLBytes = 1 << 20
)

// containers counts the containers this process opened.
var containers atomic.Uint64

func connect(ctx context.Context, path string, o openOptions) (*Container, error) {
	dsn := Memory + "?" + defensiveParam
	if path != Memory {
		abs, err := filepath.Abs(path)
		if err != nil {
			return nil, err
		}
		dsn = fileURI(abs)
		if o.readOnly {
			dsn = fileURIWith(abs, "mode=ro&"+defensiveParam)
		}
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	file := ""
	if path != Memory {
		file, _ = filepath.Abs(path) // succeeded above
	}
	db.SetMaxOpenConns(1)
	conn, err := db.Conn(ctx)
	if err != nil {
		db.Close()
		return nil, err
	}
	for _, l := range []struct{ id, value int }{
		{sqlite3.SQLITE_LIMIT_LENGTH, maxValueBytes},
		{sqlite3.SQLITE_LIMIT_SQL_LENGTH, maxSQLBytes},
	} {
		if _, err := sqlite.Limit(conn, l.id, l.value); err != nil {
			conn.Close()
			db.Close()
			return nil, err
		}
	}
	guard := new(appGuard)
	if err := conn.Raw(func(driverConn any) error {
		a, ok := driverConn.(sqlite.AuthorizerRegisterer)
		if !ok {
			return errors.New("amqhora: the SQLite driver has no authorizer")
		}
		h, ok := driverConn.(sqlite.HookRegisterer)
		if !ok {
			return errors.New("amqhora: the SQLite driver has no rollback hook")
		}
		h.RegisterRollbackHook(func() { guard.rollbacks.Add(1) })
		return a.RegisterAuthorizer(appTablesOnly(guard))
	}); err != nil {
		conn.Close()
		db.Close()
		return nil, err
	}
	dbc := newDBConn(conn)
	c := &Container{sem: make(chan struct{}, 1), db: db, conn: dbc, clock: o.clock, ids: o.ids, random: o.random,
		argonMemory: o.argonMemory, argonPasses: o.argonPasses, serial: containers.Add(1), dbPath: file, fullSync: o.fullSync,
		readOnly: o.readOnly, guard: guard}
	dbc.shielded = c.shielded
	// Settings every connection needs; SQLite does not store them in the file.
	// busy_timeout: wait up to 5 s for another connection's write instead of
	// failing at once.
	pragmas := []string{"foreign_keys = ON", "trusted_schema = OFF", "secure_delete = ON", "busy_timeout = 5000"}
	if o.fullSync {
		pragmas = append(pragmas, "fullfsync = ON", "checkpoint_fullfsync = ON")
	}
	if o.readOnly {
		// also temporary tables: a streamed write fails before it reads
		pragmas = append(pragmas, "query_only = ON")
	}
	for _, pragma := range pragmas {
		if _, err := conn.ExecContext(ctx, "PRAGMA "+pragma); err != nil {
			c.Close()
			return nil, err
		}
	}
	return c, nil
}

// appGuard is what appTablesOnly needs: whether it is on, and the ordinary
// tables of the main database, which WriteTx.Exec reads from sqlite_schema
// before it turns it on.
type appGuard struct {
	on     atomic.Bool
	tables map[string]bool
	// views are the views of main: a callback reads none of them
	views map[string]bool
	// rollbacks counts the transactions SQLite rolled back on the
	// connection, also on its own after an error: WriteTx tells by it that
	// its transaction is gone
	rollbacks atomic.Uint64
}

// readable reports whether a callback may read table of database db: an
// ordinary table of main other than the search index (rule R12: the package
// reads cache_search only if it wrote it, and a write through its own
// connection would not show in PRAGMA data_version), or the schema.
func (g *appGuard) readable(db, table string) bool {
	// SQLite names no database for a table whose columns a statement does
	// not read, as in SELECT count(*) FROM t
	if (db != "main" && db != "") || table == "cache_search" || strings.HasPrefix(table, "cache_search_") {
		return false
	}
	return g.tables[table] || table == "sqlite_master" || table == "sqlite_schema"
}

// writable reports whether a callback may write table of database db: a
// readable table of the app (x_… or cache_…, rule R12).
func (g *appGuard) writable(db, table string) bool {
	return g.readable(db, table) && g.tables[table] &&
		(strings.HasPrefix(table, "x_") || strings.HasPrefix(table, "cache_"))
}

// appTablesOnly is SQLite's authorizer for the package's connection: while
// the guard is on, a statement may read the ordinary tables (appGuard.readable)
// and write only the app's (appGuard.writable); no virtual table, not even
// an eponymous one such as pragma_table_info, no recursive query, no PRAGMA,
// ATTACH, transaction, savepoint or change to the schema. Every library
// draws this line. SQLite asks it when it compiles a statement, so a cached
// statement costs nothing more.
func appTablesOnly(g *appGuard) sqlite.AuthorizerFn {
	return func(action sqlite.AuthorizerActionCode, table, _, db, inner string) sqlite.AuthorizerReturnCode {
		if !g.on.Load() {
			return sqlite.AuthorizerOK
		}
		switch action {
		case sqlite.AuthSelect, sqlite.AuthFunction:
			return sqlite.AuthorizerOK
		case sqlite.AuthRead:
			// inner names the inner-most trigger or view the read comes
			// from: a statement that reads a view but none of its columns,
			// as SELECT count(*) FROM v, shows SQLite's authorizer only the
			// tables below the view
			if g.readable(db, table) && !g.views[inner] {
				return sqlite.AuthorizerOK
			}
		case sqlite.AuthInsert, sqlite.AuthUpdate, sqlite.AuthDelete:
			if g.writable(db, table) {
				return sqlite.AuthorizerOK
			}
		}
		return sqlite.AuthorizerDeny
	}
}

func (c *Container) initialize(ctx context.Context, o createOptions) error {
	var objects int
	if err := c.conn.QueryRowContext(ctx, "SELECT count(*) FROM sqlite_schema").Scan(&objects); err != nil {
		return err
	}
	if objects != 0 {
		return errors.New("amqhora: a new container needs an empty database")
	}
	now := c.now()
	meta := map[string]string{
		"format":             "amqhora",
		"format_version":     FormatVersion,
		"min_reader_version": FormatVersion,
		"container_id":       c.ids.NextID().String(),
		"created_at":         strconv.FormatInt(now, 10),
		"created_by":         o.createdBy,
		"chunk_size":         strconv.Itoa(o.chunkSize),
	}
	if o.documentType != nil {
		meta["document_type"] = *o.documentType
	}
	// No effect inside a transaction, so before it; the schema repeats it.
	// Create always starts from a new database, where it takes effect.
	if err := c.incrementalVacuum(ctx); err != nil {
		return err
	}
	err := c.transaction(ctx, true, func() error {
		if _, err := c.conn.ExecContext(ctx, schemaSQL); err != nil {
			return fmt.Errorf("amqhora: schema: %w", err)
		}
		for k, v := range meta {
			if _, err := c.conn.ExecContext(ctx, "INSERT INTO meta (key, value) VALUES (?, ?)", k, v); err != nil {
				return err
			}
		}
		_, err := c.conn.ExecContext(ctx,
			"INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES (?, NULL, ?, '', ?, ?, ?)",
			RootID[:], string(KindRoot), now, now, now)
		return err
	})
	if err != nil {
		return err
	}
	c.info, err = readInfo(meta)
	return err
}

func (c *Container) incrementalVacuum(ctx context.Context) error {
	if _, err := c.conn.ExecContext(ctx, "PRAGMA auto_vacuum = INCREMENTAL"); err != nil {
		return err
	}
	var mode int
	if err := c.conn.QueryRowContext(ctx, "PRAGMA auto_vacuum").Scan(&mode); err != nil {
		return err
	}
	if mode != 2 {
		return fmt.Errorf("amqhora: auto_vacuum is %d, not incremental", mode)
	}
	return nil
}

// check checks that the database is a container this package can read and
// returns its Info.
func (c *Container) check(ctx context.Context) (Info, error) {
	var appID, version int64
	if err := c.conn.QueryRowContext(ctx, "PRAGMA application_id").Scan(&appID); err != nil {
		// SQLITE_NOTADB: not a database at all. Anything else (busy, I/O, the
		// context) is not about the file's kind and passes through.
		if se := (*sqlite.Error)(nil); errors.As(err, &se) && se.Code()&0xff == sqlite3.SQLITE_NOTADB {
			return Info{}, failWith(CodeNotAContainer, err, "not a database")
		}
		return Info{}, err
	}
	if appID != ApplicationID {
		return Info{}, fail(CodeNotAContainer, "wrong application ID %x", appID)
	}
	if err := c.conn.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return Info{}, err
	}
	if version > SchemaVersion {
		return Info{}, fail(CodeUnsupportedVersion, "schema version %d is newer than %d", version, SchemaVersion)
	}
	if version != SchemaVersion {
		return Info{}, fail(CodeNotAContainer, "unknown schema version %d", version)
	}
	if err := c.checkSchema(ctx); err != nil {
		return Info{}, err
	}
	if err := c.quickCheck(ctx); err != nil {
		return Info{}, err
	}
	meta, err := c.meta(ctx)
	if err != nil {
		return Info{}, err
	}
	info, err := readInfo(meta)
	if err != nil {
		return Info{}, err
	}
	if compareVersions(info.MinReaderVersion, FormatVersion) > 0 {
		return Info{}, fail(CodeUnsupportedVersion, "the container needs a reader for version %s", info.MinReaderVersion)
	}
	return info, nil
}

var (
	versionPattern = regexp.MustCompile(`^[0-9]+(\.[0-9]+)*$`)
	decimalPattern = regexp.MustCompile(`^-?[0-9]+$`)
)

// maxTime is the largest time, in milliseconds, a container may record.
const maxTime = 8_640_000_000_000_000

// readInfo checks and parses the meta table; anything missing or malformed
// means the database is not a container.
func readInfo(meta map[string]string) (Info, error) {
	broken := func(key string) error { return fail(CodeNotAContainer, "meta.%s is missing or malformed", key) }
	if meta["format"] != "amqhora" {
		return Info{}, broken("format")
	}
	info := Info{
		FormatVersion:    meta["format_version"],
		MinReaderVersion: meta["min_reader_version"],
		CreatedBy:        meta["created_by"],
		DocumentType:     meta["document_type"],
	}
	if !versionPattern.MatchString(info.FormatVersion) {
		return Info{}, broken("format_version")
	}
	if _, ok := meta["min_reader_version"]; !ok {
		info.MinReaderVersion = info.FormatVersion
	}
	if !versionPattern.MatchString(info.MinReaderVersion) {
		return Info{}, broken("min_reader_version")
	}
	var err error
	if info.ContainerID, err = ParseID(meta["container_id"]); err != nil {
		return Info{}, broken("container_id")
	}
	// plain decimal digits only, as in every implementation; the range is
	// what Dart's DateTime covers (±8.64e15 ms)
	if !decimalPattern.MatchString(meta["created_at"]) {
		return Info{}, broken("created_at")
	}
	created, err := strconv.ParseInt(meta["created_at"], 10, 64)
	if err != nil || created > maxTime || created < -maxTime {
		return Info{}, broken("created_at")
	}
	info.CreatedAt = millis(created)
	if !decimalPattern.MatchString(meta["chunk_size"]) || strings.HasPrefix(meta["chunk_size"], "-") {
		return Info{}, broken("chunk_size")
	}
	if info.ChunkSize, err = strconv.Atoi(meta["chunk_size"]); err != nil || info.ChunkSize < 1 || info.ChunkSize > MaxChunkSize {
		return Info{}, broken("chunk_size")
	}
	return info, nil
}

// compareVersions compares versions like "1.0" and "1.2"; both match
// versionPattern. Numbers of any length compare correctly.
func compareVersions(a, b string) int {
	pa, pb := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < len(pa) || i < len(pb); i++ {
		var x, y string
		if i < len(pa) {
			x = strings.TrimLeft(pa[i], "0")
		}
		if i < len(pb) {
			y = strings.TrimLeft(pb[i], "0")
		}
		if len(x) != len(y) {
			return len(x) - len(y)
		}
		if d := strings.Compare(x, y); d != 0 {
			return d
		}
	}
	return 0
}

// Close closes the container; it waits for the operation that runs. Closing
// it again does nothing. Every other method that returns an error then
// returns ErrClosed (see ErrClosed for the few without one).
func (c *Container) Close() error {
	if err := c.notFromThen(); err != nil {
		return err
	}
	c.sem <- struct{}{}
	defer func() { <-c.sem }()
	if c.closed {
		return nil
	}
	// the writes of an open group learn whether it committed
	_ = c.settle()
	c.closed = true
	if c.key != nil {
		c.key.wipe()
		c.key = nil
	}
	err := errors.Join(c.conn.Close(), c.db.Close(), c.searchIndex.close())
	c.searchIndex = nil
	if c.walOnClose {
		switchFromWAL(c.dbPath)
	}
	return err
}

// Info returns what the format records about this container.
func (c *Container) Info() Info { return c.info }

// quickCheck runs PRAGMA quick_check, which also checks CHECK constraints,
// table by table if the file has a virtual table (integrityChecks).
func (c *Container) quickCheck(ctx context.Context) error {
	checks, err := c.integrityChecks(ctx, "quick_check")
	if err != nil {
		return err
	}
	for _, q := range checks {
		var integrity string
		if err := c.conn.QueryRowContext(ctx, q).Scan(&integrity); err != nil {
			return err
		}
		if integrity != "ok" {
			return fail(CodeCorrupt, "PRAGMA quick_check: %s", integrity)
		}
	}
	return nil
}

// integrityChecks returns the statements that run pragma (quick_check or
// integrity_check) over the file. The whole-file pragma would also run the
// integrity check of every virtual table, which is code of the table's
// module on data a file controls: FTS5 parses its shadow tables for it. So
// with a virtual table in the file (cache_search, or an app's x_ table),
// every other table is checked on its own instead, the shadow tables
// included as plain tables (SQLite's b-tree and page checks only); the
// virtual tables themselves are never read before cache_search is dropped
// and built again (Search).
func (c *Container) integrityChecks(ctx context.Context, pragma string) ([]string, error) {
	var virtual bool
	if err := c.conn.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'table' "+
		"AND sql LIKE 'create virtual%')").Scan(&virtual); err != nil {
		return nil, err
	}
	if !virtual {
		return []string{"PRAGMA " + pragma}, nil
	}
	rows, err := c.conn.QueryContext(ctx, "SELECT name FROM sqlite_schema WHERE type = 'table' "+
		"AND sql NOT LIKE 'create virtual%' ORDER BY name")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	checks := []string{"PRAGMA " + pragma + "(sqlite_schema)"}
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			return nil, err
		}
		checks = append(checks, "PRAGMA "+pragma+"(\""+strings.ReplaceAll(name, "\"", "\"\"")+"\")")
	}
	return checks, rows.Err()
}

// meta returns the meta table; text that is not valid UTF-8 means the
// database is not a container.
func (c *Container) meta(ctx context.Context) (map[string]string, error) {
	m, err := stringMap(c.conn.QueryContext(ctx, "SELECT key, value FROM meta"))
	if errors.Is(err, ErrCorrupt) {
		return nil, fail(CodeNotAContainer, "meta has text that is not valid UTF-8")
	}
	return m, err
}

// ---------------------------------------------------------------------------
// App properties

// Properties are the app's own key-value metadata of the container. Get them
// with Container.Properties; the view holds no state of its own.
type Properties struct{ c *Container }

// Properties returns the container's properties group.
func (c *Container) Properties() Properties { return Properties{c} }

// All returns the app's own container metadata.
func (g Properties) All(ctx context.Context) (map[string]string, error) {
	c := g.c
	unlock, err := c.lock(ctx)
	if err != nil {
		return nil, err
	}
	defer unlock()
	rows, err := c.conn.QueryContext(ctx, "SELECT key, value FROM container_properties")
	return propertyMap("container_properties", rows, err)
}

// Get returns the value of one app property; ok is false if it is not set.
func (g Properties) Get(ctx context.Context, key string) (value string, ok bool, err error) {
	c := g.c
	unlock, err := c.lock(ctx)
	if err != nil {
		return
	}
	defer unlock()
	err = c.conn.QueryRowContext(ctx, "SELECT value FROM container_properties WHERE key = ?", key).Scan(&value)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err == nil {
		err = storedText(value)
	}
	if err == nil {
		err = checkPropertyRow("container_properties", key, value)
	}
	if err != nil {
		return "", false, err
	}
	return value, true, nil
}

// Set sets an app property. Keys have 1 to 255 bytes, values at most
// 64 KiB, both valid UTF-8; otherwise it returns ErrInvalidProperty.
func (g Properties) Set(ctx context.Context, key, value string) error {
	c := g.c
	if err := checkSetProperty(key, value); err != nil {
		return err
	}
	return c.change(ctx, func(int64) error {
		_, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", key, value)
		return err
	})
}

// checkSetProperty runs the checks of Properties.Set, which need no
// container. Order: SPECIFICATION 3.3, set_property.
func checkSetProperty(key, value string) error {
	if err := ensure(len(key) >= 1 && len(key) <= maxPropertyKeyBytes && utf8.ValidString(key), CodeInvalidProperty,
		"invalid property key %q", key); err != nil {
		return err
	}
	return ensure(len(value) <= maxPropertyValueBytes && utf8.ValidString(value), CodeInvalidProperty,
		"invalid value for property %q", key)
}

// Remove removes an app property; nothing happens if it is not set.
func (g Properties) Remove(ctx context.Context, key string) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		_, err := c.conn.ExecContext(ctx, "DELETE FROM container_properties WHERE key = ?", key)
		return err
	})
}

// ---------------------------------------------------------------------------
// The lock, transactions and shared helpers; the caller holds the lock.

// lock waits until no other operation of this container runs, or until ctx
// ends (ctx.Err()), and returns the function that lets the next one run,
// which does nothing when called again: defer it right away. It
// returns ErrClosed after Close. Operations run one at a time: they share
// one SQLite connection and the data key.
func (c *Container) lock(ctx context.Context) (unlock func(), err error) {
	if unlock, err = c.acquire(ctx); err != nil {
		return nil, err
	}
	// for what runs without a transaction; transaction checks again in its
	// snapshot
	if err := c.dropStaleKey(ctx); err != nil {
		unlock()
		return nil, err
	}
	if afterStaleCheckHook != nil {
		afterStaleCheckHook()
	}
	return unlock, nil
}

// afterStaleCheckHook, if set, runs in lock after the check for a stale data
// key, with the lock held; for tests (see firstPassHook).
var afterStaleCheckHook func()

// acquire is lock without the check for a stale data key: for Lock, which
// must not depend on a query, and for IsUnlocked, which runs the check itself
// and ignores its error. Like every call that takes the lock, it commits an
// open group of writes first (commit.go), so that whoever holds the lock sees
// only committed state and may begin a transaction; a failed commit fails the
// writes of the group, which learn it.
func (c *Container) acquire(ctx context.Context) (unlock func(), err error) {
	if unlock, err = c.acquireJoining(ctx); err != nil {
		return nil, err
	}
	_ = c.settle()
	return unlock, nil
}

// acquireJoining takes the lock without committing an open group of writes,
// for work that may run inside it: the writes of the group, the checks a
// write makes before it reads its content, and the statements on a staging
// table, which need no data key.
func (c *Container) acquireJoining(ctx context.Context) (unlock func(), err error) {
	if err := c.notFromThen(); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	select {
	case c.sem <- struct{}{}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if c.closed {
		<-c.sem
		return nil, ErrClosed
	}
	// idempotent: an operation may release the lock early (two-pass
	// operations, derivations) and again in a deferred call, also after a
	// panic, without releasing the lock of the operation that runs then
	var once sync.Once
	return func() { once.Do(func() { <-c.sem }) }, nil
}

// firstPassHook, if set, runs inside the first pass of a two-pass operation
// (the checks before the long work), with the lock held; for tests. The test
// hooks (this, afterStaleCheckHook, beforeDerive, beforeImportRead,
// mergeHook, newKeyHook) are package variables: a test that sets one must not call t.Parallel, nor may any
// test that could run while it is set.
var firstPassHook func()

func runFirstPassHook() {
	if firstPassHook != nil {
		firstPassHook()
	}
}

func (c *Container) now() int64 { return c.clock.Now().UnixMilli() }

// change runs body in a write transaction with the time of the call; writes
// of other goroutines at the same time may share its commit (grouped).
func (c *Container) change(ctx context.Context, body func(now int64) error) error {
	return c.grouped(ctx, nil, func() error { return body(c.now()) })
}

// view runs body in a read transaction, so that it sees one state of the
// container.
func (c *Container) view(ctx context.Context, body func() error) error {
	unlock, err := c.lock(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	return c.transaction(ctx, false, body)
}

// writeTx runs body in a write transaction.
func (c *Container) writeTx(ctx context.Context, body func() error) error {
	unlock, err := c.lock(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	return c.transaction(ctx, true, body)
}

// insertNew draws a new ID and the time and runs body with them in a write
// transaction, as change does, and returns the ID. body checks the ID first
// (checkNewID).
func (c *Container) insertNew(ctx context.Context, body func(id ID, now int64) error) (ID, error) {
	var id ID
	err := c.grouped(ctx, nil, func() error {
		id = c.ids.NextID()
		return body(id, c.now())
	})
	if err != nil {
		return ID{}, err
	}
	return id, nil
}

// transaction runs body in BEGIN IMMEDIATE (write) or a deferred transaction
// and rolls back on an error or a panic.
func (c *Container) transaction(ctx context.Context, write bool, body func() error) error {
	begin := "BEGIN DEFERRED"
	if write {
		begin = "BEGIN IMMEDIATE"
	}
	if _, err := c.conn.ExecContext(ctx, begin); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, _ = c.conn.ExecContext(context.WithoutCancel(ctx), "ROLLBACK")
		}
	}()
	if err := c.dropStaleKey(ctx); err != nil {
		return err
	}
	if err := body(); err != nil {
		return err
	}
	if _, err := c.conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
	return nil
}

// dropStaleKey wipes and forgets the data key if its key_id is no longer in
// encryption_keys: another connection rekeyed (SPECIFICATION 2.11). The
// operation then sees the container locked and fails with ErrLocked where it
// checks for the key, so nothing is sealed with a key no wrapping holds and
// no sealed value reads as damaged. The caller holds the lock; in a
// transaction, the query sees its snapshot. One indexed lookup, only while
// unlocked.
func (c *Container) dropStaleKey(ctx context.Context) error {
	if c.key == nil {
		return nil
	}
	found, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)", c.key.id[:])
	if err != nil || found {
		return err
	}
	c.key.wipe()
	c.key = nil
	return nil
}

func (c *Container) checkNewID(ctx context.Context, id ID) error {
	used, err := c.idUsed(ctx, id)
	if err != nil || used {
		return or(err, fail(CodeIDTaken, "ID %s is in use", id))
	}
	buried, err := c.idBuried(ctx, id)
	if err != nil || buried {
		return or(err, fail(CodeHardDeleted, "ID %s was hard-deleted", id))
	}
	return nil
}

// idUsed reports whether a node, version, signature or key wrapping has the ID.
func (c *Container) idUsed(ctx context.Context, id ID) (bool, error) {
	return c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) "+
		"OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)", id[:])
}

// idBuried reports whether the ID belonged to a purged node or version.
func (c *Container) idBuried(ctx context.Context, id ID) (bool, error) {
	return c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)", id[:])
}

func (c *Container) flag(ctx context.Context, query string, args ...any) (bool, error) {
	var v bool
	err := c.conn.QueryRowContext(ctx, query, args...).Scan(&v)
	return v, err
}

// ensure is a check of an operation: nil if ok holds, else an *Error with
// code. The check functions (check…) name each check's code at its call.
func ensure(ok bool, code Code, format string, args ...any) error {
	if ok {
		return nil
	}
	return fail(code, format, args...)
}

// refuse is a check that asks the database whether something forbids the
// operation: refuse(code, …)(found, err) is err if set, else an *Error with
// code if found.
func refuse(code Code, format string, args ...any) func(found bool, err error) error {
	return func(found bool, err error) error {
		if err != nil || !found {
			return err
		}
		return fail(code, format, args...)
	}
}

// or returns err if it is set, else failure: for checks that can fail with a
// database error or with a rule violation.
func or(err, failure error) error {
	if err != nil {
		return err
	}
	return failure
}

func stringMap(rows *sql.Rows, err error) (map[string]string, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	m := map[string]string{}
	for rows.Next() {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			return nil, err
		}
		if err := storedText(k, v); err != nil {
			return nil, err
		}
		m[k] = v
	}
	return m, rows.Err()
}

// propertyMap is stringMap for the properties of table, each checked
// (checkPropertyRow).
func propertyMap(table string, rows *sql.Rows, err error) (map[string]string, error) {
	m, err := stringMap(rows, err)
	for k, v := range m {
		if err == nil {
			err = checkPropertyRow(table, k, v)
		}
	}
	if err != nil {
		return nil, err
	}
	return m, nil
}

func millis(ms int64) time.Time { return time.UnixMilli(ms).UTC() }
