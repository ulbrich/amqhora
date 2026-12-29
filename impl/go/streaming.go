package amqhora

import (
	"bytes"
	"context"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"database/sql/driver"
	"encoding/binary"
	"errors"
	"fmt"
	gohash "hash"
	"io"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"unicode/utf8"
	"unsafe"

	"golang.org/x/crypto/chacha20poly1305"
	"modernc.org/libc"
	"modernc.org/sqlite"
	sqlite3 "modernc.org/sqlite/lib"
)

// ReadOption configures OpenReader.
type ReadOption func(*readOptions)

type readOptions struct {
	version    *ID
	start, end int64
	hasEnd     bool
}

// OfVersion reads one version of the file instead of its current one.
func OfVersion(id ID) ReadOption { return func(o *readOptions) { o.version = &id } }

// StartAt reads from byte start to the end of the content.
func StartAt(start int64) ReadOption {
	return func(o *readOptions) { o.start, o.end, o.hasEnd = start, 0, false }
}

// ByteRange reads the bytes from start up to, not including, end.
func ByteRange(start, end int64) ReadOption {
	return func(o *readOptions) { o.start, o.end, o.hasEnd = start, end, true }
}

// ErrContentChanged ends a reader of OpenReader whose content went while it
// read: Seal, RekeyWithPassword, RekeyWithKey or CollectGarbage after a change
// replaced or removed it. It is not an *Error: the container is fine; open a
// new reader to read what is there now.
var ErrContentChanged = errors.New("amqhora: the content changed while it was read")

// OpenReader returns the content of a file's current version, or of the
// version OfVersion names, from StartAt or within ByteRange, read one chunk
// at a time, so a large file never has to fit in memory. A file without
// content reads as empty. Reading everything checks the content's hash at
// the end: the last Read or NextChunk returns ErrCorrupt instead of io.EOF if
// it does not match, unless TakeCheck took the check. Sealed chunks are opened and checked one by one. Like Read, it
// returns ErrLocked for sealed content while the container is locked. A start
// or end outside the content returns an error matching ErrInvalidArgument.
//
// ctx governs the reader's later Reads too, not only the call: each chunk is
// read with it, and once it ends, Read returns its error. Other operations can run
// between its Reads; if they replace or remove the content, the reader fails
// with ErrContentChanged. A chunk missing from content that is still there
// is ErrCorrupt.
func (c *Container) OpenReader(ctx context.Context, file ID, opts ...ReadOption) (*ContentReader, error) {
	var o readOptions
	for _, opt := range opts {
		opt(&o)
	}
	var r *ContentReader
	err := c.view(ctx, func() error {
		n, err := c.file(ctx, file)
		if err != nil {
			return err
		}
		id := o.version
		if id == nil {
			id = n.Head
		}
		if id == nil {
			return nil
		}
		v, err := c.versionOf(ctx, n, *id)
		if err != nil {
			return err
		}
		hash, sealed, err := c.blobOf(ctx, v)
		if err != nil {
			return err
		}
		r = &ContentReader{c: c, ctx: ctx, hash: hash, size: v.Size, sealed: sealed}
		// only a whole read checks the hash. hmac.New keeps no reference
		// to the key but pads derived from it, which Lock cannot wipe: the
		// reader drops them at EOF and on Close, and they stay in memory
		// until the garbage collector reclaims them
		if o.start == 0 && (!o.hasEnd || o.end == v.Size) {
			if sealed {
				r.hashing = hmac.New(sha256.New, c.key.content)
			} else {
				r.hashing = sha256.New()
			}
		}
		return c.eachRow(ctx, "SELECT size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", []any{hash},
			func(rows *sql.Rows) error {
				var size int64
				err := rows.Scan(&size)
				r.sizes = append(r.sizes, size)
				return err
			})
	})
	if err != nil {
		return nil, err
	}
	if r == nil {
		if o.start != 0 {
			return nil, invalidArgument("start %d is not 0 for a file without content", o.start)
		}
		if o.hasEnd && o.end != 0 {
			return nil, invalidArgument("end %d is not 0 for a file without content", o.end)
		}
		return &ContentReader{err: io.EOF}, nil
	}
	r.start, r.stop = o.start, r.size
	if o.hasEnd {
		r.stop = o.end
	}
	if r.start < 0 || r.start > r.size {
		r.Close()
		return nil, invalidArgument("start %d is not between 0 and %d", r.start, r.size)
	}
	if r.stop < r.start || r.stop > r.size {
		r.Close()
		return nil, invalidArgument("end %d is not between %d and %d", r.stop, r.start, r.size)
	}
	return r, nil
}

// ContentReader reads content chunk by chunk; see OpenReader. It is an
// io.ReadCloser, and NextChunk hands out whole chunks. Once a read fails,
// every later read fails with the same error.
type ContentReader struct {
	c           *Container
	ctx         context.Context
	hash        []byte
	size        int64
	sealed      bool
	sizes       []int64 // of the chunks, in order
	start, stop int64
	hashing     gohash.Hash // nil unless the whole content is read; dropped at EOF and on Close

	seq    int   // the next chunk
	offset int64 // where the next chunk starts
	buf    []byte
	err    error // returned once buf is empty: io.EOF or why reading failed
}

var errReaderClosed = errors.New("amqhora: read from a closed content reader")

// Read reads the next bytes of the content, as io.Reader.
func (r *ContentReader) Read(p []byte) (int, error) {
	for len(r.buf) == 0 {
		if r.err != nil {
			return 0, r.err
		}
		r.err = r.next()
	}
	n := copy(p, r.buf)
	r.buf = r.buf[n:]
	return n, nil
}

// next fills buf with the next part of the range, if any, or returns io.EOF
// or an error.
func (r *ContentReader) next() error {
	if r.seq >= len(r.sizes) || (r.hashing == nil && r.offset >= r.stop) {
		return r.finish()
	}
	seq, chunkSize := r.seq, r.sizes[r.seq]
	chunkEnd := r.offset + chunkSize
	if chunkEnd > r.start && r.offset < r.stop {
		data, err := r.chunk(seq, chunkSize)
		if err != nil {
			return err
		}
		if r.hashing != nil {
			r.hashing.Write(data)
		}
		from := max(r.start-r.offset, 0)
		to := min(r.stop-r.offset, chunkSize)
		r.buf = data[from:to]
	}
	r.offset = chunkEnd
	r.seq++
	return nil
}

// chunk reads and opens one chunk in one read transaction, so that the
// chunk and the check whether its blob is still there see one state:
// ErrContentChanged if the content is gone, ErrCorrupt if only the chunk is.
func (r *ContentReader) chunk(seq int, size int64) (data []byte, err error) {
	c := r.c
	err = c.view(r.ctx, func() error {
		var found bool
		data, found, err = c.chunkData(r.ctx, r.hash, int64(seq))
		if err != nil {
			return err
		}
		if !found {
			if exists, err := c.flag(r.ctx, "SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", r.hash); err != nil || !exists {
				return or(err, ErrContentChanged)
			}
			return fail(CodeCorrupt, "chunk %d of %x is missing", seq, r.hash)
		}
		if r.sealed {
			if c.key == nil {
				return fail(CodeLocked, "the container is locked")
			}
			if data, err = openChunkOrCorrupt(c.key, r.hash, int64(seq), data); err != nil {
				return err
			}
		}
		return ensure(int64(len(data)) == size, CodeCorrupt, "chunk %d of %x is damaged", seq, r.hash)
	})
	if err != nil {
		return nil, err
	}
	return data, nil
}

// finish checks the hash after a whole read and resets the hash state. The
// reader then drops its reference to it, but an HMAC keeps its padded key
// (derived from the data key) across Reset until it is garbage collected.
func (r *ContentReader) finish() error {
	if h := r.hashing; h != nil {
		r.hashing = nil
		sum := h.Sum(nil)
		h.Reset()
		if r.offset != r.size || !hmac.Equal(sum, r.hash) {
			return fail(CodeCorrupt, "content %x does not match its hash", r.hash)
		}
	}
	return io.EOF
}

// Close ends reading; further Reads fail. It resets the hash state and drops
// the reader's reference to it (an HMAC keeps its padded key across Reset).
func (r *ContentReader) Close() error {
	if r.hashing != nil {
		r.hashing.Reset()
		r.hashing = nil
	}
	r.buf, r.err = nil, errReaderClosed
	return nil
}

// NextChunk returns the next part of the content as one slice: what is left
// of the chunk read last, or the next chunk's part within the range; io.EOF
// at the end. Unlike Read, it hands over the slice the chunk was read into
// instead of copying it, so a server can send it as it is; the caller may
// keep it. Read and NextChunk can be mixed; the checks, the errors and the
// hash check at the end are the same.
func (r *ContentReader) NextChunk() ([]byte, error) {
	for len(r.buf) == 0 {
		if r.err != nil {
			return nil, r.err
		}
		r.err = r.next()
	}
	part := r.buf
	r.buf = nil
	return part, nil
}

// ContentSize is the size of the whole content in bytes, as the version
// records it, whatever range the reader reads; 0 for a file without content.
func (r *ContentReader) ContentSize() int64 { return r.size }

// TakeCheck takes the hash check out of a reader that reads the whole
// content and has not read yet: the reader then returns io.EOF at the end
// without checking, and the caller writes every byte it read to the
// ContentCheck instead, in order, and calls Finish. Hashing costs about as
// much as reading, so a caller can run it in another goroutine while it
// sends the content. It returns nil for a range, for a file without content,
// and once the reader has read; empty content has a check like any other.
func (r *ContentReader) TakeCheck() *ContentCheck {
	if r.hashing == nil || r.seq != 0 || r.err != nil {
		return nil
	}
	check := &ContentCheck{hashing: r.hashing, hash: r.hash, size: r.size}
	r.hashing = nil
	return check
}

// ContentCheck is the hash check of a whole read, taken out of a
// ContentReader with TakeCheck. Like the reader's, a check of sealed content
// holds pads derived from the data key until Finish resets them.
type ContentCheck struct {
	hashing gohash.Hash // nil after Finish
	hash    []byte
	size    int64
	seen    int64
}

// Write adds the next bytes the reader returned; it never fails.
func (k *ContentCheck) Write(p []byte) (int, error) {
	if k.hashing != nil {
		k.hashing.Write(p)
		k.seen += int64(len(p))
	}
	return len(p), nil
}

var errCheckFinished = errors.New("amqhora: the content check is finished")

// Finish returns ErrCorrupt unless the bytes written are the whole content
// and match its hash, as the reader's last Read would have reported it. It
// resets the hash state; a second call returns an error that is not an
// *Error.
func (k *ContentCheck) Finish() error {
	h := k.hashing
	if h == nil {
		return errCheckFinished
	}
	k.hashing = nil
	sum := h.Sum(nil)
	h.Reset()
	if k.seen != k.size || !hmac.Equal(sum, k.hash) {
		return fail(CodeCorrupt, "content %x does not match its hash", k.hash)
	}
	return nil
}

var stagingTables atomic.Int64

// writeFrom is Write with a Stream: the IDs and the time are drawn once,
// before the first check; the checks run before the first byte is read and
// again when the version is made (Stream tells the rest).
func (c *Container) writeFrom(ctx context.Context, file ID, r io.Reader, o versionOptions) (ID, error) {
	note := o.note
	var vid ID
	var now int64
	drawn := false
	err := c.stream(ctx, r, &note, func(src *contentSource) (func() error, error) {
		if !drawn {
			drawn = true
			vid, now = c.ids.NextID(), c.now()
		}
		p, err := c.checkWrite(ctx, vid, file, nil, o.mediaType, note, src, now)
		if err == nil && src == nil {
			note.pin(p.note.sealed)
		}
		return func() error {
			if err := c.applyWrite(ctx, p); err != nil {
				return err
			}
			return c.runThen(ctx, now, file, vid, o.then)
		}, err
	})
	if err != nil {
		return ID{}, err
	}
	return vid, nil
}

// createFileFrom is CreateFile with a Stream: the IDs of the file and its
// version and the time are drawn once, before the first check. The checks
// run, in their order, before the first byte is read and again when the
// file is made; none of them depends on the content. If either run fails,
// or r does, or ctx ends, there is no new file.
func (c *Container) createFileFrom(ctx context.Context, parent ID, name string, r io.Reader, node nodeOptions,
	o versionOptions) (ID, error) {
	note := o.note
	var id, vid ID
	var now int64
	drawn := false
	err := c.stream(ctx, r, &note, func(src *contentSource) (func() error, error) {
		if !drawn {
			drawn = true
			id, vid, now = c.ids.NextID(), c.ids.NextID(), c.now()
		}
		p, err := c.checkCreateWithContent(ctx, id, vid, parent, name, node.sealed, o.mediaType, note, src, now)
		if err == nil && src == nil {
			note.pin(p.write.note.sealed)
		}
		return func() error {
			if err := c.applyCreateWithContent(ctx, p); err != nil {
				return err
			}
			return c.runThen(ctx, now, id, vid, o.then)
		}, err
	})
	if err != nil {
		return ID{}, err
	}
	return id, nil
}

// WriteTx is the transaction of a version's WithTransaction, for what an
// app writes with the version: its own rows, and settings of the file.
// Everything commits with the version, or nothing does. Exec and
// SetKeepCopies are valid only while the function it is passed to runs.
type WriteTx struct {
	c         *Container // nil once the function returned
	now       int64
	file, ver ID
	goroutine uint64          // the goroutine the function runs on
	tables    map[string]bool // the ordinary tables, once Exec has read them
	views     map[string]bool // the views, read with the tables
	refused   error           // of the first statement or call that failed; fails the write
	rollbacks uint64          // appGuard.rollbacks when the function started
}

var errWriteTxDone = errors.New("amqhora: the write transaction is over")

// File is the ID of the file the version belongs to.
func (tx *WriteTx) File() ID { return tx.file }

// Version is the ID of the new version.
func (tx *WriteTx) Version() ID { return tx.ver }

// runThen runs then, if not nil, with a WriteTx of the write transaction
// that made the version vid of file; the caller holds the lock. A statement
// that failed (refused, or failed in SQLite), a call on the container from
// then, or a transaction that SQLite rolled back fails the write with the
// first such error, whatever then returns: SQLite undoes only the failed
// statement, so committing would keep part of the function's rows.
func (c *Container) runThen(ctx context.Context, now int64, file, vid ID, then func(tx *WriteTx) error) error {
	if then == nil {
		return nil
	}
	tx := &WriteTx{c: c, now: now, file: file, ver: vid, goroutine: goroutineID(), rollbacks: c.guard.rollbacks.Load()}
	c.then.Store(tx)
	defer func() {
		c.then.Store(nil)
		tx.c = nil
	}()
	err := then(tx)
	switch {
	case tx.refused != nil:
		return tx.refused
	case err != nil:
		return err
	case tx.rolledBack():
		// not by a statement of the function, which would have failed
		return errors.New("amqhora: SQLite rolled back the write transaction")
	}
	return nil
}

// rolledBack reports whether SQLite has rolled back the write transaction
// since the function started: on SQLITE_FULL, IOERR, BUSY, NOMEM or
// INTERRUPT it may ("Response To Errors Within A Transaction"), and OR
// ROLLBACK or RAISE(ROLLBACK) in a statement or a trigger does. Another
// statement would then run outside the transaction, and commit on its own.
func (tx *WriteTx) rolledBack() bool {
	return tx.c.guard.rollbacks.Load() != tx.rollbacks
}

// refuse records err as the reason the write fails, unless one is recorded,
// and returns it. From then on every call of the function is refused.
func (tx *WriteTx) refuse(err error) error {
	if tx.refused == nil {
		tx.refused = err
	}
	return err
}

// notFromThen returns an error if the caller is the function of a
// WithTransaction on c: it runs under c's lock, so its call would wait for
// itself.
func (c *Container) notFromThen() error {
	tx := c.then.Load()
	if tx == nil || tx.goroutine != goroutineID() {
		return nil
	}
	return tx.refuse(invalidArgument("the function of WithTransaction called its container, " +
		"whose lock it runs under"))
}

// goroutineID is the number of the calling goroutine, from the first line
// of its stack trace ("goroutine 7 [running]:"); 0 if that cannot be read.
// Go offers no other way to tell goroutines apart; it is called only while
// the callback of a write runs.
func goroutineID() uint64 {
	var buf [40]byte
	line := string(buf[:runtime.Stack(buf[:], false)])
	line = strings.TrimPrefix(line, "goroutine ")
	if i := strings.IndexByte(line, ' '); i > 0 {
		if id, err := strconv.ParseUint(line[:i], 10, 64); err == nil {
			return id
		}
	}
	return 0
}

// sqliteSpace reports whether ch is white space to SQLite's tokenizer: a
// space, \t, \n, \f or \r. A vertical tab is not, nor is any byte above
// ASCII.
func sqliteSpace(ch byte) bool {
	return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\f' || ch == '\r'
}

// skipLeading returns the index of the first byte of query at or after i
// that SQLite's tokenizer reads as neither white space nor part of a comment.
// Its white space is a run that starts with sqliteSpace and may go on with a
// vertical tab too: " \vSELECT" starts with SELECT, "\vSELECT" with a byte
// SQLite refuses.
func skipLeading(query string, i int) int {
	for i < len(query) {
		switch ch := query[i]; {
		case sqliteSpace(ch):
			for i++; i < len(query) && (sqliteSpace(query[i]) || query[i] == '\v'); i++ {
			}
		case strings.HasPrefix(query[i:], "--"):
			end := strings.IndexByte(query[i:], '\n')
			if end < 0 {
				return len(query)
			}
			i += end + 1
		case strings.HasPrefix(query[i:], "/*"):
			end := strings.Index(query[i+2:], "*/")
			if end < 0 {
				return len(query)
			}
			i += end + 4
		default:
			return i
		}
	}
	return i
}

// statementProblem returns why Exec refuses query before SQLite compiles
// any of it, or "" if it holds exactly one statement: no NUL character
// (SQLite would stop reading at it), no empty statement first, and nothing
// but white space (sqliteSpace, never a vertical tab) and comments after the
// semicolon that ends the statement, outside a string, quoted name or
// comment. The driver would run the statements of a longer string one by
// one, each compiled only after the one before ran, and compiling some
// (PRAGMA) already applies them. Every library draws this line.
func statementProblem(query string) string {
	if strings.IndexByte(query, 0) >= 0 {
		return "a NUL character"
	}
	started, ended := false, false
	for i := skipLeading(query, 0); i < len(query); i++ {
		switch ch := query[i]; {
		case sqliteSpace(ch):
		case ch == '-' && i+1 < len(query) && query[i+1] == '-':
			for i < len(query) && query[i] != '\n' {
				i++
			}
		case ch == '/' && i+1 < len(query) && query[i+1] == '*':
			end := strings.Index(query[i+2:], "*/")
			if end < 0 {
				i = len(query) // a comment to the end
				break
			}
			i += end + 3
		case ended:
			return "more than one statement"
		case ch == ';':
			if !started {
				return "an empty statement first"
			}
			ended = true
		default:
			started = true
			if ch == '\'' || ch == '"' || ch == '`' || ch == '[' {
				closing := ch
				if ch == '[' {
					closing = ']'
				}
				// a doubled quote inside reads as two quoted parts in a row
				end := strings.IndexByte(query[i+1:], closing)
				if end < 0 {
					return "" // SQLite refuses the open quote, and stops there
				}
				i += end + 1
			}
		}
	}
	if !started {
		return "no statement"
	}
	return ""
}

// firstKeyword returns the first word of query in upper case (ASCII), after
// white space and comments (skipLeading); "" if it does not start with a
// letter. Exec refuses EXPLAIN and VACUUM by it: EXPLAIN shows a program
// instead of running it, and VACUUM cannot run in a transaction; every
// library refuses both before they are compiled.
func firstKeyword(query string) string {
	i := skipLeading(query, 0)
	j := i
	for j < len(query) && (query[j] >= 'a' && query[j] <= 'z' || query[j] >= 'A' && query[j] <= 'Z') {
		j++
	}
	return strings.ToUpper(query[i:j])
}

// Exec runs one SQL statement in the transaction and returns the number of
// rows it changed. Every library draws the same line (rule R12): the
// statement may read the ordinary tables of the main database (no view, no
// temporary table) other than the search index (cache_search and its tables
// cache_search_…), and write only the app's own tables, named x_… or cache_…
// other than those; SQLite writes sqlite_sequence for an AUTOINCREMENT
// column of such a table on its own. It must not use a virtual
// table (FTS5, or a table-valued function such as pragma_table_info), WITH
// RECURSIVE, PRAGMA, ATTACH or DETACH, BEGIN, COMMIT, SAVEPOINT or a change
// to the schema, EXPLAIN or VACUUM. query must be exactly one statement:
// no NUL character, no empty statement first (";INSERT …"), nothing but
// white space and comments after its semicolon (SQLite's white space: a
// vertical tab is not), and not only white space and comments; nothing after
// the first statement is compiled. White space before the statement is
// SQLite's tokenizer's: a run that starts with a space, \t, \n, \f or \r
// may go on with a vertical tab too. Parameters are positional only: ? and
// ?NNN, never :a, @a, $a or #a, and args must give exactly as many values
// as the statement takes (sqlite3_bind_parameter_count), none of them a
// sql.NamedArg and each one the driver can bind.
// Anything else returns an error matching ErrInvalidArgument before any of
// it runs: it would skip the package's checks, or let the package trust a
// search index it did not write. SQLite's authorizer enforces this while the
// statement is compiled.
//
// A statement that fails, refused, not compiling (a missing table, a syntax
// error: ErrInvalidArgument) or failed in SQLite (a broken constraint,
// RAISE(ABORT) in a trigger, a full disk), fails the whole
// write, even if the function ignores the error, as any failed call of the
// function does (SetKeepCopies too): every later statement is refused
// without running, and the write rolls back and returns the error
// of the first statement that failed, whatever the function returns. SQLite
// undoes only the failed statement, so committing would keep part of the
// function's rows. Write a statement whose failure the app expects so that
// it does not fail: INSERT … ON CONFLICT DO NOTHING, CREATE TABLE IF NOT
// EXISTS (the latter on the app's own connection).
func (tx *WriteTx) Exec(ctx context.Context, query string, args ...any) (int64, error) {
	if tx.c == nil {
		return 0, errWriteTxDone
	}
	if tx.refused != nil {
		return 0, invalidArgument("%q: an earlier call of the function failed: %v", query, tx.refused)
	}
	changed, err := tx.exec(ctx, query, args)
	if err != nil {
		return 0, tx.refuse(err)
	}
	return changed, nil
}

// exec is Exec once the function's statements have not failed.
func (tx *WriteTx) exec(ctx context.Context, query string, args []any) (int64, error) {
	c := tx.c
	if tx.rolledBack() {
		return 0, tx.refuse(invalidArgument("%s: the transaction is gone", query))
	}
	if problem := statementProblem(query); problem != "" {
		return 0, tx.refuse(invalidArgument("%q: %s", query, problem))
	}
	if kw := firstKeyword(query); kw == "EXPLAIN" || kw == "VACUUM" {
		return 0, tx.refuse(invalidArgument("%q: %s is not allowed", query, kw))
	}
	if tx.tables == nil {
		tables, views, err := ordinaryTables(ctx, c)
		if err != nil {
			return 0, err
		}
		tx.tables, tx.views = tables, views
	}
	ctx = c.conn.uninterrupted(ctx)
	// the driver reports sqlite3_changes(), which a statement that writes
	// nothing leaves at the count of an earlier one; total_changes() tells
	totalBefore, err := rowsChangedSoFar(ctx, c)
	if err != nil {
		return 0, err
	}
	changed, err := tx.run(ctx, query, args)
	if err != nil {
		return 0, err
	}
	totalAfter, err := rowsChangedSoFar(ctx, c)
	if err != nil || totalAfter == totalBefore {
		return 0, err
	}
	return changed, nil
}

// run compiles and runs one statement of the callback under the guard.
func (tx *WriteTx) run(ctx context.Context, query string, args []any) (int64, error) {
	c := tx.c
	// checked when it is compiled, so not a cached statement; the guard stays
	// on while it runs, in case SQLite compiles it again
	c.guard.tables, c.guard.views = tx.tables, tx.views
	c.guard.on.Store(true)
	defer c.guard.on.Store(false)
	params, named, err := parameters(c.conn.Conn, query)
	if err != nil {
		return 0, tx.refuse(invalidArgument("%q: %v", query, err))
	}
	if named != "" {
		return 0, tx.refuse(invalidArgument("%q: the named parameter %s; only ? and ?NNN are allowed", query, named))
	}
	if len(params) != len(args) {
		return 0, tx.refuse(invalidArgument("%q takes %d parameters, %d given", query, len(params), len(args)))
	}
	values, err := positionalValues(args, params)
	if err != nil {
		return 0, tx.refuse(invalidArgument("%q: %v", query, err))
	}
	var changed int64
	refused := false
	err = c.conn.Conn.Raw(func(dc any) error {
		prepare, ok := dc.(driver.ConnPrepareContext)
		if !ok {
			refused = true
			return errors.New("the driver cannot prepare a statement with a context")
		}
		stmt, err := prepare.PrepareContext(ctx, query)
		if err != nil {
			refused = true
			return err
		}
		defer stmt.Close()
		exec, ok := stmt.(driver.StmtExecContext)
		if !ok {
			refused = true
			return errors.New("the driver cannot run a statement with a context")
		}
		res, err := exec.ExecContext(ctx, values)
		if err != nil {
			// an error that is not SQLite's is the driver's binding: a value
			// it cannot bind, which is refused like a wrong count
			var se *sqlite.Error
			refused = !errors.As(err, &se)
			return err
		}
		changed, err = res.RowsAffected()
		return err
	})
	if err != nil {
		// a cancelled or expired context is the caller's, whichever way the
		// driver reports it (SQLite's interrupt or the context's own error),
		// never a refusal
		if refused && !errors.Is(err, context.Canceled) && !errors.Is(err, context.DeadlineExceeded) {
			return 0, tx.refuse(invalidArgument("%q: %v", query, err))
		}
		return 0, err
	}
	return changed, nil
}

// parameters compiles the first statement of query on conn and returns
// SQLite's name of each of its parameters, in order (sqlite3_bind_parameter_count
// of them): "" for ? and the first spelling of ?NNN ("?2", "?02"), and the
// first named one (:a, @a, $a, #a), or "" if all are ? or ?NNN. The caller
// has refused a query with a NUL character, so the C string holds all of it.
func parameters(conn *sql.Conn, query string) (names []string, named string, err error) {
	err = conn.Raw(func(dc any) error {
		db, tls, ok := driverHandle(dc)
		if !ok {
			return errors.New("the driver's connection cannot be reached to count the parameters")
		}
		text, err := libc.CString(query)
		if err != nil {
			return err
		}
		defer libc.Xfree(tls, text)
		out := tls.Alloc(int(unsafe.Sizeof(uintptr(0))))
		defer tls.Free(int(unsafe.Sizeof(uintptr(0))))
		*(*uintptr)(cMemory(out)) = 0
		rc := sqlite3.Xsqlite3_prepare_v2(tls, db, text, -1, out, 0)
		stmt := *(*uintptr)(cMemory(out))
		if stmt != 0 {
			n := int(sqlite3.Xsqlite3_bind_parameter_count(tls, stmt))
			names = make([]string, n)
			for i := range n {
				names[i] = libc.GoString(sqlite3.Xsqlite3_bind_parameter_name(tls, stmt, int32(i+1)))
				if named == "" && names[i] != "" && names[i][0] != '?' {
					named = names[i]
				}
			}
			sqlite3.Xsqlite3_finalize(tls, stmt)
		}
		if rc != sqlite3.SQLITE_OK {
			return errors.New(libc.GoString(sqlite3.Xsqlite3_errmsg(tls, db)))
		}
		return nil
	})
	return names, named, err
}

// positionalValues converts args to the values the driver binds, as
// database/sql would (driver.DefaultParameterConverter, which calls a
// driver.Valuer), so that a value it cannot bind is refused like a wrong
// count rather than failing in the driver. A sql.NamedArg is refused: values
// are bound by position only. Value k goes to parameter k: SQLite numbers
// ?NNN as NNN, and the driver finds such a parameter by its name ("?2"), so
// one spelled with leading zeros ("?02") is passed under that name too.
func positionalValues(args []any, names []string) ([]driver.NamedValue, error) {
	values := make([]driver.NamedValue, len(args))
	for i, arg := range args {
		if named, ok := arg.(sql.NamedArg); ok {
			return nil, fmt.Errorf("value %d is named (%s); values are bound by position only", i+1, named.Name)
		}
		v, err := driver.DefaultParameterConverter.ConvertValue(arg)
		if err != nil {
			return nil, fmt.Errorf("value %d: %w", i+1, err)
		}
		// SQLite would store the bytes as they are, as text it cannot read
		if s, ok := v.(string); ok && !utf8.ValidString(s) {
			return nil, fmt.Errorf("value %d is not valid UTF-8", i+1)
		}
		values[i] = driver.NamedValue{Ordinal: i + 1, Value: v}
		if name := names[i]; strings.HasPrefix(name, "?0") {
			values[i].Name = name[1:]
		}
	}
	return values, nil
}

// rowsChangedSoFar is SQLite's count of the rows the connection has changed.
func rowsChangedSoFar(ctx context.Context, c *Container) (int64, error) {
	var n int64
	err := c.conn.Conn.QueryRowContext(ctx, "SELECT total_changes()").Scan(&n)
	return n, err
}

// ordinaryTables reads the ordinary tables of main, which are not virtual,
// and its views, from sqlite_schema.
func ordinaryTables(ctx context.Context, c *Container) (tables, views map[string]bool, err error) {
	rows, done, err := c.conn.query(ctx, "SELECT name, type FROM main.sqlite_schema WHERE type = 'view' "+
		"OR (type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL TABLE%')")
	if err != nil {
		return nil, nil, err
	}
	defer done()
	tables, views = map[string]bool{}, map[string]bool{}
	for rows.Next() {
		var name, kind string
		if err := rows.Scan(&name, &kind); err != nil {
			return nil, nil, err
		}
		if kind == "view" {
			views[name] = true
		} else {
			tables[name] = true
		}
	}
	return tables, views, rows.Err()
}

// SetKeepCopies is Container.SetKeepCopies, with its checks, in this
// transaction. Like a statement of Exec, any error it returns, a failed
// check (ErrNotFound, ErrNotAFile, ErrInvalidArgument …) included, fails
// the whole write with the first error even if the function ignores it,
// and it is refused once a call of the function failed or SQLite rolled
// the transaction back.
func (tx *WriteTx) SetKeepCopies(ctx context.Context, file ID, copies int) error {
	if tx.c == nil {
		return errWriteTxDone
	}
	if tx.refused != nil {
		return invalidArgument("SetKeepCopies: an earlier call of the function failed: %v", tx.refused)
	}
	if tx.rolledBack() {
		return tx.refuse(invalidArgument("SetKeepCopies: the transaction is gone"))
	}
	if err := tx.c.setKeepCopies(ctx, file, copies, tx.now); err != nil {
		return tx.refuse(err)
	}
	return nil
}

// stream is the two passes of a write of a Stream. check runs the
// operation's checks; without a source (src nil) it is the first
// pass, in a read transaction or inside an open group of writes, and draws
// the IDs and the time. Then r is staged without the lock, and in one write
// (grouped) check runs again with the staged content and the function it
// returns makes the change. Meanwhile the write counts as coming, so that
// writes before it leave their group open for it. The first pass pins the
// sealing it resolved in note (versionNote.pin), and the content is staged
// in that form.
func (c *Container) stream(ctx context.Context, r io.Reader, note *versionNote,
	check func(src *contentSource) (apply func() error, err error)) error {
	if c.readOnly {
		return c.refuseReadOnly(ctx)
	}
	coming := c.groups.come()
	defer coming.arrive()
	var key stagingKey
	err := c.viewJoining(ctx, func() error {
		runFirstPassHook()
		if _, err := check(nil); err != nil {
			return err
		}
		key = c.stagingKey(*note)
		return nil
	})
	if err != nil {
		return err
	}
	defer clear(key.mac)
	st, err := c.stage(ctx, r, key)
	if err != nil {
		return err
	}
	// dropping the table takes the lock, which the write released
	defer st.drop(ctx)
	src := st.source(ctx)
	return c.grouped(ctx, coming, func() error {
		apply, err := check(&src)
		if err != nil {
			return err
		}
		return apply()
	})
}

// refuseReadOnly returns the error every write on a read-only container
// fails with, SQLite's refusal of its write transaction (SQLITE_READONLY),
// for a streamed write: like a write from memory, it fails with it before
// its own checks, and before it reads its source.
func (c *Container) refuseReadOnly(ctx context.Context) error {
	unlock, err := c.acquire(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	return c.transaction(ctx, true, func() error {
		// unreachable: SQLite opened the file read-only
		return errors.New("amqhora: the container is read-only")
	})
}

// stagingKey is the data key that staged content is hashed with, if sealed;
// both also hashes it plain, for content whose form only the write
// transaction decides (an import's update like the current version).
type stagingKey struct {
	sealed bool
	both   bool
	id     [keyIDSize]byte
	mac    []byte
}

// stagingKey copies the data key for content written with note; the caller
// holds the lock and has checked that the key is there if note is sealed.
func (c *Container) stagingKey(note versionNote) stagingKey {
	if !note.sealed {
		return stagingKey{}
	}
	return stagingKey{sealed: true, id: c.key.id, mac: bytes.Clone(c.key.content)}
}

// stagingTable is a temporary table of the container's connection that
// holds staged content: the chunks of one or more entries.
type stagingTable struct {
	c    *Container
	name string
}

// newStagingTable makes a staging table; it takes the lock for the statement.
func (c *Container) newStagingTable(ctx context.Context) (*stagingTable, error) {
	t := &stagingTable{c: c, name: fmt.Sprintf("temp.amqhora_staging_%d", stagingTables.Add(1))}
	if err := t.exec(ctx, "CREATE TABLE "+t.name+" (entry INTEGER NOT NULL, seq INTEGER NOT NULL, data BLOB NOT NULL, "+
		"PRIMARY KEY (entry, seq))"); err != nil {
		return nil, err
	}
	return t, nil
}

// exec runs one statement on the staging table under the lock, taken with
// acquireJoining: staged content needs no data key, so the query for a stale one
// would only cost a read per chunk, and could keep drop from running.
func (t *stagingTable) exec(ctx context.Context, query string, args ...any) error {
	// temporary, so it may run inside a group of writes
	unlock, err := t.c.acquireJoining(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	_, err = t.c.conn.ExecContext(ctx, query, args...)
	t.c.settleAfter(err)
	return err
}

// drop removes the table; it takes the lock, so call it after the transaction.
func (t *stagingTable) drop(ctx context.Context) {
	_ = t.exec(context.WithoutCancel(ctx), "DROP TABLE "+t.name)
}

// staged is content read into a staging table, waiting to become a version.
type staged struct {
	t       *stagingTable
	entry   int
	keyID   [keyIDSize]byte
	sealed  bool
	staging cipher.AEAD // nil for plain content
	sum     []byte      // the hash, keyed if sealed
	plain   []byte      // the plain hash of sealed content staged for both forms, else nil
	count   int
	size    int64
}

// stagingNonce is the nonce of staged chunk seq. The staging key never
// reaches the file and seals for one entry only, so a counter is a safe nonce.
func stagingNonce(seq int) []byte {
	n := make([]byte, chacha20poly1305.NonceSizeX)
	binary.BigEndian.PutUint64(n[len(n)-8:], uint64(seq))
	return n
}

// stage reads r to its end into a new staging table, sealed with a
// throw-away key if key is sealed; it draws nothing from the container's
// random source and takes the lock only for each statement.
func (c *Container) stage(ctx context.Context, r io.Reader, key stagingKey) (*staged, error) {
	t, err := c.newStagingTable(ctx)
	if err != nil {
		return nil, err
	}
	done := false
	defer func() {
		// also if r panics
		if !done {
			t.drop(ctx)
		}
	}()
	buf := make([]byte, c.info.ChunkSize)
	st, err := t.stage(ctx, 0, key, func(f func([]byte) error) error {
		for eof := false; !eof; {
			var n int
			var err error
			if n, eof, err = fill(r, buf); err != nil {
				return err
			}
			if err := f(buf[:n]); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	done = true
	return st, nil
}

// stage stores the pieces that each passes to its function as entry of the
// table, sealed with a throw-away key if key is sealed; the pieces have the
// container's chunk size, the last one may be shorter, and empty ones are
// skipped. It checks ctx before each piece.
func (t *stagingTable) stage(ctx context.Context, entry int, key stagingKey, each func(func([]byte) error) error) (*staged, error) {
	st := &staged{t: t, entry: entry, keyID: key.id, sealed: key.sealed}
	if key.sealed {
		// crypto/rand, not the container's random source: this key and its
		// ciphertexts live only in the connection's temporary table and never
		// reach the file, so they are no draws of the operation
		k := make([]byte, chacha20poly1305.KeySize)
		if _, err := rand.Read(k); err != nil {
			return nil, err
		}
		var err error
		st.staging, err = chacha20poly1305.NewX(k)
		clear(k)
		if err != nil {
			return nil, err
		}
	}
	var hashing, plain gohash.Hash
	if key.sealed {
		hashing = hmac.New(sha256.New, key.mac)
		if key.both {
			plain = sha256.New()
		}
	} else {
		hashing = sha256.New()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	err := each(func(piece []byte) error {
		if len(piece) == 0 {
			return nil
		}
		hashing.Write(piece)
		if plain != nil {
			plain.Write(piece)
		}
		data := piece
		if st.staging != nil {
			data = st.staging.Seal(nil, stagingNonce(st.count), data, nil)
		}
		if err := t.exec(ctx, "INSERT INTO "+t.name+" (entry, seq, data) VALUES (?, ?, ?)", entry, st.count, data); err != nil {
			return err
		}
		st.count++
		st.size += int64(len(piece))
		return ctx.Err()
	})
	if err != nil {
		return nil, err
	}
	st.sum = hashing.Sum(nil)
	if plain != nil {
		st.plain = plain.Sum(nil)
	}
	return st, nil
}

// drop removes the staging table; it takes the lock, so call it after the
// transaction.
func (st *staged) drop(ctx context.Context) { st.t.drop(ctx) }

// source is the staged content as the source of a version.
func (st *staged) source(ctx context.Context) contentSource {
	return contentSource{size: st.size, hash: st.hash, chunks: st.chunks(ctx)}
}

// hash is the hash of the staged content, checked right after the key:
// ErrLocked if the data key changed since it was staged, also from none to
// one. sealed is how the version is stored, which the staging chose when the
// checks first ran, or, for content staged in both forms, the write's checks.
func (st *staged) hash(sealed bool) ([]byte, error) {
	switch {
	case !sealed && st.plain != nil:
		return st.plain, nil
	case !sealed && st.sealed:
		return nil, errors.New("amqhora: internal error: content staged in the other form")
	}
	if sealed && (!st.sealed || st.t.c.key == nil || st.t.c.key.id != st.keyID) {
		return nil, fail(CodeLocked, "the data key changed")
	}
	return st.sum, nil
}

// chunks emits the staged content for applyWrite; the caller holds the lock.
func (st *staged) chunks(ctx context.Context) func(emit func([]byte) error) error {
	return func(emit func([]byte) error) error {
		for seq := range st.count {
			var data []byte
			if err := st.t.c.conn.QueryRowContext(ctx, "SELECT data FROM "+st.t.name+" WHERE entry = ? AND seq = ?", st.entry, seq).
				Scan(&data); err != nil {
				return err
			}
			if st.staging != nil {
				var err error
				if data, err = st.staging.Open(data[:0], stagingNonce(seq), data, nil); err != nil {
					// the staging table is this connection's own: not the file's fault
					return fmt.Errorf("amqhora: internal error: staged chunk %d does not open: %w", seq, err)
				}
			}
			if err := emit(data); err != nil {
				return err
			}
		}
		return nil
	}
}
