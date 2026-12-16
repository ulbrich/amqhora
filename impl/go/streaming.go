package amqhora

import (
	"bytes"
	"context"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"errors"
	"fmt"
	gohash "hash"
	"io"
	"sync/atomic"

	"golang.org/x/crypto/chacha20poly1305"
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

// TakeCheck takes the hash check out of a reader that reads the whole
// content and has not read yet: the reader then returns io.EOF at the end
// without checking, and the caller writes every byte it read to the
// ContentCheck instead, in order, and calls Finish. Hashing costs about as
// much as reading, so a caller can run it in another goroutine while it
// sends the content. It returns nil for a range, for empty content, and once
// the reader has read.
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

// WriteFrom is Write with content read from r until io.EOF, chunk by chunk,
// so it never has to fit in memory. The ID of the new version and the time
// are drawn once, before the first check, as in Write. The checks of Write
// run before the first byte is read, and again when the version is made.
// Meanwhile the content waits in a temporary
// table of this container's connection, and other operations can run.
// Sealed content waits there sealed with a throw-away key of this call,
// since temporary tables can reach the disk; staging draws nothing from the
// container's random source, so WriteFrom draws what Write draws for the
// same content. If the data key changes meanwhile, sealed content fails with
// ErrLocked. An error from r is returned as it is.
func (c *Container) WriteFrom(ctx context.Context, file ID, r io.Reader, mediaType string, opts ...VersionOption) (ID, error) {
	return c.WriteFromWith(ctx, file, r, mediaType, nil, opts...)
}

// WriteFromWith is WriteFrom that also runs then in the transaction that
// makes the version, after it, with the version's ID: what then writes
// commits with the version, or neither does. An error from then rolls the
// version back and is returned; so does a panic, which goes on. then must not
// call the container, whose lock it runs under; tx offers what it can do
// instead. A nil then is WriteFrom.
func (c *Container) WriteFromWith(ctx context.Context, file ID, r io.Reader, mediaType string,
	then func(tx *WriteTx, version ID) error, opts ...VersionOption) (ID, error) {
	note := buildNote(opts)
	var vid ID
	var now int64
	err := c.stream(ctx, r, note, func(src *contentSource) (func() error, error) {
		if src == nil {
			vid, now = c.ids.NextID(), c.now()
		}
		p, err := c.checkWrite(ctx, vid, file, nil, mediaType, note, src, now)
		return func() error {
			if err := c.applyWrite(ctx, p); err != nil || then == nil {
				return err
			}
			return c.runThen(ctx, now, func(tx *WriteTx) error { return then(tx, vid) })
		}, err
	})
	if err != nil {
		return ID{}, err
	}
	return vid, nil
}

// CreateFileFrom is CreateFileWithContent with content read from r until
// io.EOF, chunk by chunk, as WriteFrom reads it. The IDs of the file and its
// version and the time are drawn once, before the first check. The checks of
// CreateFileWithContent run, in their order, before the first byte is read
// and again when the file is made; none of them depends on the content. If
// either run fails, or r does, or ctx ends, there is no new file. An error
// from r is returned as it is.
func (c *Container) CreateFileFrom(ctx context.Context, parent ID, name string, r io.Reader, mediaType string,
	opts ...FileOption) (ID, error) {
	return c.CreateFileFromWith(ctx, parent, name, r, mediaType, nil, opts...)
}

// CreateFileFromWith is CreateFileFrom that also runs then in the
// transaction that makes the file, after it, with the IDs of the file and
// its version, as WriteFromWith does.
func (c *Container) CreateFileFromWith(ctx context.Context, parent ID, name string, r io.Reader, mediaType string,
	then func(tx *WriteTx, file, version ID) error, opts ...FileOption) (ID, error) {
	var o nodeOptions
	var note versionNote
	for _, opt := range opts {
		opt.applyFile(&o, &note)
	}
	var id, vid ID
	var now int64
	err := c.stream(ctx, r, note, func(src *contentSource) (func() error, error) {
		if src == nil {
			id, vid, now = c.ids.NextID(), c.ids.NextID(), c.now()
		}
		p, err := c.checkCreateWithContent(ctx, id, vid, parent, name, o.sealed, mediaType, note, src, now)
		return func() error {
			if err := c.applyCreateWithContent(ctx, p); err != nil || then == nil {
				return err
			}
			return c.runThen(ctx, now, func(tx *WriteTx) error { return then(tx, id, vid) })
		}, err
	})
	if err != nil {
		return ID{}, err
	}
	return id, nil
}

// WriteTx is the transaction of WriteFromWith and CreateFileFromWith, for
// what an app writes with a version: its own rows, and settings of the file.
// Everything commits with the version, or nothing does. It is valid only
// while the function it is passed to runs.
type WriteTx struct {
	c   *Container // nil once the function returned
	now int64
}

var errWriteTxDone = errors.New("amqhora: the write transaction is over")

// runThen runs then with a WriteTx of the write transaction; the caller
// holds the lock.
func (c *Container) runThen(ctx context.Context, now int64, then func(tx *WriteTx) error) error {
	tx := &WriteTx{c: c, now: now}
	defer func() { tx.c = nil }()
	return then(tx)
}

// Exec runs one SQL statement in the transaction and returns the number of
// rows it changed. It may read any table, but write only the app's own
// tables, named x_… or cache_… (rule R12): anything else, and any change to
// the schema, returns an error matching ErrInvalidArgument before it runs,
// since it would skip the package's checks. SQLite's authorizer enforces
// this while the statement is compiled.
func (tx *WriteTx) Exec(ctx context.Context, query string, args ...any) (int64, error) {
	c := tx.c
	if c == nil {
		return 0, errWriteTxDone
	}
	// checked when it is compiled, so not a cached statement; the flag stays
	// set while it runs, in case SQLite compiles it again
	c.appOnly.Store(true)
	defer c.appOnly.Store(false)
	stmt, err := c.conn.Conn.PrepareContext(ctx, query)
	if err != nil {
		return 0, invalidArgument("%s: %v", query, err)
	}
	defer stmt.Close()
	res, err := stmt.ExecContext(ctx, args...)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

// SetKeepCopies is Container.SetKeepCopies, with its checks, in this
// transaction.
func (tx *WriteTx) SetKeepCopies(ctx context.Context, file ID, copies int) error {
	if tx.c == nil {
		return errWriteTxDone
	}
	return tx.c.setKeepCopies(ctx, file, copies, tx.now)
}

// stream is the two passes of WriteFromWith and CreateFileFromWith. check
// runs the operation's checks; without a source (src nil) it is the first
// pass, in a read transaction or inside an open group of writes, and draws
// the IDs and the time. Then r is staged without the lock, and in one write
// (grouped) check runs again with the staged content and the function it
// returns makes the change. Meanwhile the write counts as coming, so that
// writes before it leave their group open for it.
func (c *Container) stream(ctx context.Context, r io.Reader, note versionNote,
	check func(src *contentSource) (apply func() error, err error)) error {
	coming := c.groups.come()
	defer coming.arrive()
	var key stagingKey
	err := c.viewJoining(ctx, func() error {
		runFirstPassHook()
		if _, err := check(nil); err != nil {
			return err
		}
		key = c.stagingKey(note)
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

// stagingKey is the data key that staged content is hashed with, if sealed.
type stagingKey struct {
	sealed bool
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
	var hashing gohash.Hash
	if key.sealed {
		hashing = hmac.New(sha256.New, key.mac)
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
	return st, nil
}

// drop removes the staging table; it takes the lock, so call it after the
// transaction.
func (st *staged) drop(ctx context.Context) { st.t.drop(ctx) }

// source is the staged content as the source of a version.
func (st *staged) source(ctx context.Context) contentSource {
	return contentSource{size: st.size, hash: st.hash, chunks: st.chunks(ctx)}
}

// hash is the hash of the staged content, the last check of a write:
// ErrLocked if the data key changed since it was staged.
func (st *staged) hash() ([]byte, error) {
	if st.sealed && (st.t.c.key == nil || st.t.c.key.id != st.keyID) {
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
