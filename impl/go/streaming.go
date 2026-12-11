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
// the end: the last Read returns ErrCorrupt instead of io.EOF if it does not
// match. Sealed chunks are opened and checked one by one. Like Read, it
// returns ErrLocked for sealed content while the container is locked. A start
// or end outside the content returns a plain error, not an *Error.
//
// The reader uses ctx for every chunk it reads. Other operations can run
// between its Reads; if they replace or remove the content, the reader fails
// with ErrContentChanged. A chunk missing from content that is still there
// is ErrCorrupt.
func (c *Container) OpenReader(ctx context.Context, file ID, opts ...ReadOption) (io.ReadCloser, error) {
	var o readOptions
	for _, opt := range opts {
		opt(&o)
	}
	var r *contentReader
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
		r = &contentReader{c: c, ctx: ctx, hash: hash, size: v.Size, sealed: sealed}
		if sealed {
			r.macKey = bytes.Clone(c.key.content)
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
			return nil, fmt.Errorf("amqhora: start %d is not 0 for a file without content", o.start)
		}
		if o.hasEnd && o.end != 0 {
			return nil, fmt.Errorf("amqhora: end %d is not 0 for a file without content", o.end)
		}
		return &contentReader{err: io.EOF}, nil
	}
	r.start, r.stop = o.start, r.size
	if o.hasEnd {
		r.stop = o.end
	}
	if r.start < 0 || r.start > r.size {
		r.Close()
		return nil, fmt.Errorf("amqhora: start %d is not between 0 and %d", r.start, r.size)
	}
	if r.stop < r.start || r.stop > r.size {
		r.Close()
		return nil, fmt.Errorf("amqhora: end %d is not between %d and %d", r.stop, r.start, r.size)
	}
	if r.start == 0 && r.stop == r.size {
		if r.sealed {
			r.hashing = hmac.New(sha256.New, r.macKey)
		} else {
			r.hashing = sha256.New()
		}
	}
	return r, nil
}

// contentReader reads content chunk by chunk; see OpenReader.
type contentReader struct {
	c           *Container
	ctx         context.Context
	hash        []byte
	size        int64
	sealed      bool
	macKey      []byte
	sizes       []int64 // of the chunks, in order
	start, stop int64
	hashing     gohash.Hash // nil unless the whole content is read

	seq    int   // the next chunk
	offset int64 // where the next chunk starts
	buf    []byte
	err    error // returned once buf is empty: io.EOF or why reading failed
}

var errReaderClosed = errors.New("amqhora: read from a closed content reader")

func (r *contentReader) Read(p []byte) (int, error) {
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
func (r *contentReader) next() error {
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

// chunk reads and opens one chunk: ErrContentChanged if the content is gone,
// ErrCorrupt if only the chunk is.
func (r *contentReader) chunk(seq int, size int64) ([]byte, error) {
	c := r.c
	c.mu.Lock()
	defer c.mu.Unlock()
	data, found, err := c.chunkData(r.ctx, r.hash, int64(seq))
	if err != nil {
		return nil, err
	}
	if !found {
		if exists, err := c.flag(r.ctx, "SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", r.hash); err != nil || !exists {
			return nil, or(err, ErrContentChanged)
		}
		return nil, fail(CodeCorrupt, "chunk %d of %x is missing", seq, r.hash)
	}
	if r.sealed {
		if c.key == nil {
			return nil, fail(CodeLocked, "the container is locked")
		}
		if data, err = openChunkOrCorrupt(c.key, r.hash, int64(seq), data); err != nil {
			return nil, err
		}
	}
	if int64(len(data)) != size {
		return nil, fail(CodeCorrupt, "chunk %d of %x is damaged", seq, r.hash)
	}
	return data, nil
}

// finish checks the hash after a whole read.
func (r *contentReader) finish() error {
	if r.hashing != nil {
		if r.offset != r.size || !hmac.Equal(r.hashing.Sum(nil), r.hash) {
			return fail(CodeCorrupt, "content %x does not match its hash", r.hash)
		}
	}
	return io.EOF
}

// Close ends reading; further Reads fail.
func (r *contentReader) Close() error {
	clear(r.macKey)
	r.buf, r.err = nil, errReaderClosed
	return nil
}

var stagingTables atomic.Int64

// WriteFrom is Write with content read from r until io.EOF, chunk by chunk,
// so it never has to fit in memory. The checks of Write run before the first
// byte is read and again when the version is made; until then the content
// waits in a temporary table of this container's connection, and other
// operations can run. Sealed content waits there sealed with a throw-away key
// of this call, since temporary tables can reach the disk; staging draws
// nothing from the container's random source, so WriteFrom draws what Write
// draws for the same content. If the data key changes meanwhile, sealed
// content fails with ErrLocked. An error from r is returned as it is.
func (c *Container) WriteFrom(ctx context.Context, file ID, r io.Reader, mediaType string, opts ...VersionOption) (ID, error) {
	note := buildNote(opts)
	var key stagingKey
	err := c.view(ctx, func() error {
		if _, err := c.checkWrite(ctx, file, mediaType, note); err != nil {
			return err
		}
		key = c.stagingKey(note)
		return nil
	})
	if err != nil {
		return ID{}, err
	}
	defer clear(key.mac)
	st, err := c.stage(ctx, r, key)
	if err != nil {
		return ID{}, err
	}
	defer st.drop(ctx)
	return c.writeVersion(ctx, file, st.size, mediaType, note, st.hash, st.chunks(ctx))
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
	var o nodeOptions
	var note versionNote
	for _, opt := range opts {
		opt.applyFile(&o, &note)
	}
	create := c.createBody(ctx, KindFile, parent, name, o.sealed)
	checks := func(id, vid ID, now int64, write func(vid ID, now int64) error) error {
		if err := c.checkNewID(ctx, id); err != nil {
			return err
		}
		if err := create(id, now); err != nil {
			return err
		}
		if err := c.checkNewID(ctx, vid); err != nil {
			return err
		}
		return write(vid, now)
	}

	// the checks in a transaction that is always rolled back
	c.mu.Lock()
	id, vid, now := c.ids.NextID(), c.ids.NextID(), c.now()
	var key stagingKey
	c.dryRun = true
	err := c.transaction(ctx, true, func() error {
		defer func() { c.dryRun = false }()
		err := checks(id, vid, now, func(ID, int64) error {
			if _, err := c.checkWrite(ctx, id, mediaType, note); err != nil {
				return err
			}
			key = c.stagingKey(note)
			return nil
		})
		return or(err, errDryRun)
	})
	c.mu.Unlock()
	if !errors.Is(err, errDryRun) {
		return ID{}, err
	}
	defer clear(key.mac)

	st, err := c.stage(ctx, r, key)
	if err != nil {
		return ID{}, err
	}
	defer st.drop(ctx)
	c.mu.Lock()
	defer c.mu.Unlock()
	err = c.transaction(ctx, true, func() error {
		return checks(id, vid, now, c.writeBody(ctx, id, st.size, mediaType, note, st.hash, st.chunks(ctx)))
	})
	if err != nil {
		return ID{}, err
	}
	return id, nil
}

// zeros reads as zero bytes.
type zeros struct{}

func (zeros) Read(p []byte) (int, error) {
	clear(p)
	return len(p), nil
}

// errDryRun rolls back a transaction whose checks passed.
var errDryRun = errors.New("dry run")

// stagingKey is the data key that staged content is hashed with, if sealed.
type stagingKey struct {
	sealed bool
	id     [keyIDSize]byte
	mac    []byte
}

// stagingKey copies the data key for content written with note; the caller
// holds c.mu and has checked that the key is there if note is sealed.
func (c *Container) stagingKey(note versionNote) stagingKey {
	if !note.sealed {
		return stagingKey{}
	}
	return stagingKey{sealed: true, id: c.key.id, mac: bytes.Clone(c.key.content)}
}

// staged is content read into a temporary table of the container's
// connection, waiting to become a version.
type staged struct {
	c       *Container
	table   string
	keyID   [keyIDSize]byte
	sealed  bool
	staging cipher.AEAD // nil for plain content
	sum     []byte      // the hash, keyed if sealed
	count   int
	size    int64
}

// stagingNonce is the nonce of staged chunk seq. The staging key never
// reaches the file and seals for one call only, so a counter is a safe nonce.
func stagingNonce(seq int) []byte {
	n := make([]byte, chacha20poly1305.NonceSizeX)
	binary.BigEndian.PutUint64(n[len(n)-8:], uint64(seq))
	return n
}

// stage reads r to its end into a new temporary table, sealed with a
// throw-away key if key is sealed; it draws nothing from the container's
// random source and takes c.mu only for each statement.
func (c *Container) stage(ctx context.Context, r io.Reader, key stagingKey) (_ *staged, err error) {
	st := &staged{c: c, keyID: key.id, sealed: key.sealed,
		table: fmt.Sprintf("temp.amqhora_staging_%d", stagingTables.Add(1))}
	if key.sealed {
		k := make([]byte, chacha20poly1305.KeySize)
		if _, err := rand.Read(k); err != nil {
			return nil, err
		}
		st.staging, err = chacha20poly1305.NewX(k)
		clear(k)
		if err != nil {
			return nil, err
		}
	}
	if err := st.exec(ctx, "CREATE TABLE "+st.table+" (seq INTEGER PRIMARY KEY, data BLOB NOT NULL)"); err != nil {
		return nil, err
	}
	defer func() {
		if err != nil {
			st.drop(ctx)
		}
	}()
	var hashing gohash.Hash
	if key.sealed {
		hashing = hmac.New(sha256.New, key.mac)
	} else {
		hashing = sha256.New()
	}
	buf := make([]byte, c.info.ChunkSize)
	for eof := false; !eof; {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		var n int
		if n, eof, err = fill(r, buf); err != nil {
			return nil, err
		}
		if n == 0 {
			continue
		}
		hashing.Write(buf[:n])
		data := buf[:n]
		if st.staging != nil {
			data = st.staging.Seal(nil, stagingNonce(st.count), data, nil)
		}
		if err := st.exec(ctx, "INSERT INTO "+st.table+" (seq, data) VALUES (?, ?)", st.count, data); err != nil {
			return nil, err
		}
		st.count++
		st.size += int64(n)
	}
	st.sum = hashing.Sum(nil)
	return st, nil
}

func (st *staged) exec(ctx context.Context, query string, args ...any) error {
	st.c.mu.Lock()
	defer st.c.mu.Unlock()
	_, err := st.c.conn.ExecContext(ctx, query, args...)
	return err
}

// drop removes the table; it takes c.mu, so call it after the transaction.
func (st *staged) drop(ctx context.Context) {
	_ = st.exec(context.WithoutCancel(ctx), "DROP TABLE "+st.table)
}

// hash is the hash of the staged content for writeBody: ErrLocked if the data
// key changed since it was staged.
func (st *staged) hash() ([]byte, error) {
	if st.sealed && st.c.key.id != st.keyID {
		return nil, fail(CodeLocked, "the data key changed")
	}
	return st.sum, nil
}

// chunks emits the staged content for writeBody; the caller holds c.mu.
func (st *staged) chunks(ctx context.Context) func(emit func([]byte) error) error {
	return func(emit func([]byte) error) error {
		for seq := range st.count {
			var data []byte
			if err := st.c.conn.QueryRowContext(ctx, "SELECT data FROM "+st.table+" WHERE seq = ?", seq).Scan(&data); err != nil {
				return err
			}
			if st.staging != nil {
				var err error
				if data, err = st.staging.Open(data[:0], stagingNonce(seq), data, nil); err != nil {
					return fail(CodeCorrupt, "a staged chunk does not open")
				}
			}
			if err := emit(data); err != nil {
				return err
			}
		}
		return nil
	}
}
