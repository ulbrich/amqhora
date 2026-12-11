package amqhora

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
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
	mu     sync.Mutex
	db     *sql.DB
	conn   *dbConn // the one connection every operation uses, with its prepared statements
	clock  Clock
	ids    IDSource
	info   Info
	closed bool

	random                   *aheadReader
	dryRun                   bool // checks only: seal draws nothing from random (CreateFileFrom)
	argonMemory, argonPasses uint32
	key                      *dataKey // nil while locked
	serial                   uint64   // the order in which Merge locks two containers

	// cache_search was made or refreshed on this connection, and no other
	// connection had committed then (PRAGMA data_version)
	searchTrusted     bool
	searchDataVersion int64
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
// invalid option returns a plain error, not an *Error.
func Create(ctx context.Context, path string, opts ...CreateOption) (*Container, error) {
	o := buildCreateOptions(opts)
	if err := o.check(); err != nil {
		return nil, err
	}
	if o.chunkSize < 1 || o.chunkSize > MaxChunkSize {
		return nil, fmt.Errorf("amqhora: chunk size %d is not between 1 and %d", o.chunkSize, MaxChunkSize)
	}
	if len(o.createdBy) > maxCreatedByBytes || !utf8.ValidString(o.createdBy) {
		return nil, fmt.Errorf("amqhora: created-by is longer than %d bytes or not valid UTF-8", maxCreatedByBytes)
	}
	if o.documentType != "" && !ValidMediaType(o.documentType) {
		return nil, fmt.Errorf("amqhora: document type %q is not a media type", o.documentType)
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
	return c, nil
}

// Open opens an existing container at path. It returns ErrNotAContainer if
// the file is not one (also a directory, or if its schema has unknown
// triggers or views or lacks a part), ErrCorrupt if it is damaged, and
// ErrUnsupportedVersion if it needs a newer version of this package. An invalid option returns a plain
// error, not an *Error.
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
			return nil, fail(CodeCorrupt, "%v", err)
		}
		return nil, err
	}
	return c, nil
}

// fileURI returns the SQLite URI of an absolute path. On Windows the path
// "C:\x" becomes "file:///C:/x": without the third slash, "C:" would be read as
// the URI's host, which SQLite refuses.
func fileURI(abs string) string {
	p := filepath.ToSlash(abs)
	if !strings.HasPrefix(p, "/") {
		p = "/" + p
	}
	return (&url.URL{Scheme: "file", Path: p, RawQuery: "mode=rw&" + defensiveParam}).String()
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
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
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
	c := &Container{db: db, conn: newDBConn(conn), clock: o.clock, ids: o.ids, random: newAheadReader(o.random),
		argonMemory: o.argonMemory, argonPasses: o.argonPasses, serial: containers.Add(1)}
	// Settings every connection needs; SQLite does not store them in the file.
	// busy_timeout: wait up to 5 s for another connection's write instead of
	// failing at once.
	for _, pragma := range []string{"foreign_keys = ON", "trusted_schema = OFF", "secure_delete = ON", "busy_timeout = 5000"} {
		if _, err := conn.ExecContext(ctx, "PRAGMA "+pragma); err != nil {
			c.Close()
			return nil, err
		}
	}
	return c, nil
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
	if o.documentType != "" {
		meta["document_type"] = o.documentType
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
			return Info{}, fail(CodeNotAContainer, "not a database")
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

// Close closes the container. Closing it again does nothing.
func (c *Container) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return nil
	}
	c.closed = true
	return errors.Join(c.conn.Close(), c.db.Close())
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
	c.mu.Lock()
	defer c.mu.Unlock()
	return stringMap(c.conn.QueryContext(ctx, "SELECT key, value FROM container_properties"))
}

// Get returns the value of one app property; ok is false if it is not set.
func (g Properties) Get(ctx context.Context, key string) (value string, ok bool, err error) {
	c := g.c
	c.mu.Lock()
	defer c.mu.Unlock()
	err = c.conn.QueryRowContext(ctx, "SELECT value FROM container_properties WHERE key = ?", key).Scan(&value)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err == nil {
		err = storedText(value)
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
	if len(key) < 1 || len(key) > maxPropertyKeyBytes || !utf8.ValidString(key) {
		return fail(CodeInvalidProperty, "invalid property key %q", key)
	}
	if len(value) > maxPropertyValueBytes || !utf8.ValidString(value) {
		return fail(CodeInvalidProperty, "invalid value for property %q", key)
	}
	return c.change(ctx, func(int64) error {
		_, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", key, value)
		return err
	})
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
// Transactions and shared helpers; the caller holds c.mu.

func (c *Container) now() int64 { return c.clock.Now().UnixMilli() }

// change runs body in a write transaction with the time of the call.
func (c *Container) change(ctx context.Context, body func(now int64) error) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.now()
	return c.transaction(ctx, true, func() error { return body(now) })
}

// view runs body in a read transaction, so that it sees one state of the
// container.
func (c *Container) view(ctx context.Context, body func() error) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.transaction(ctx, false, body)
}

// insertNew runs body in a write transaction with a new ID, after checking
// that the ID is unused, and returns the ID.
func (c *Container) insertNew(ctx context.Context, body func(id ID, now int64) error) (ID, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.insertNewLocked(ctx, body)
}

// insertNewLocked is insertNew for a caller that holds c.mu already, e.g. to
// change c.key after the commit without another caller seeing it before.
func (c *Container) insertNewLocked(ctx context.Context, body func(id ID, now int64) error) (ID, error) {
	return c.insertNewPrepared(ctx, nil, body)
}

// insertNewPrepared is insertNewLocked that runs prepare with the new ID
// before the write transaction, for work that should not hold the write lock.
func (c *Container) insertNewPrepared(ctx context.Context, prepare func(id ID), body func(id ID, now int64) error) (ID, error) {
	id := c.ids.NextID()
	now := c.now()
	if prepare != nil {
		prepare(id)
	}
	err := c.transaction(ctx, true, func() error {
		if err := c.checkNewID(ctx, id); err != nil {
			return err
		}
		return body(id, now)
	})
	if err != nil {
		return ID{}, err
	}
	return id, nil
}

// insertNewIn is insertNew inside a write transaction the caller runs.
func (c *Container) insertNewIn(ctx context.Context, body func(id ID, now int64) error) (ID, error) {
	id := c.ids.NextID()
	now := c.now()
	if err := c.checkNewID(ctx, id); err != nil {
		return ID{}, err
	}
	if err := body(id, now); err != nil {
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
	if err := body(); err != nil {
		return err
	}
	if _, err := c.conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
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

func millis(ms int64) time.Time { return time.UnixMilli(ms).UTC() }
