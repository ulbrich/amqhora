package amqhora

import (
	"crypto/rand"
	"io"
)

// CreateOption configures Create.
type CreateOption interface{ applyCreate(*createOptions) }

// OpenOption configures Open.
type OpenOption interface{ applyOpen(*openOptions) }

// Option configures both Create and Open.
type Option interface {
	CreateOption
	OpenOption
}

type openOptions struct {
	clock                    Clock
	ids                      IDSource
	random                   io.Reader
	argonMemory, argonPasses uint32
	argonSet                 bool // by withArgon2, checked by check
	fullSync                 bool
	readOnly                 bool // ReadOnly; Open only
}

type createOptions struct {
	openOptions
	createdBy    string
	documentType *string // nil: none
	chunkSize    int
}

type sharedOption func(*openOptions)

func (f sharedOption) applyOpen(o *openOptions)     { f(o) }
func (f sharedOption) applyCreate(o *createOptions) { f(&o.openOptions) }

type createOnly func(*createOptions)

func (f createOnly) applyCreate(o *createOptions) { f(o) }

type openOnly func(*openOptions)

func (f openOnly) applyOpen(o *openOptions) { f(o) }

// ReadOnly opens the file for reading only (SQLite's read-only mode and
// PRAGMA query_only): whatever would change it fails with the driver's
// error (a *sqlite.Error, SQLITE_READONLY) before its own checks, and the
// file is never written, not even by housekeeping such as Close's switch
// back from WAL (rule R6). A streamed write fails so before it reads its
// source, an import before it checks its target or reads its archive or
// folder. Search fails too: it brings its index up to date first, as it
// cannot tell that another connection left it current. The connections of
// OpenAppDB are read-only too, and WithWAL is refused.
func ReadOnly() OpenOption { return openOnly(func(o *openOptions) { o.readOnly = true }) }

// WithCreatedBy sets meta.created_by of a new container (default:
// "amqhora-go <PackageVersion>").
func WithCreatedBy(s string) CreateOption {
	return createOnly(func(o *createOptions) { o.createdBy = s })
}

// WithChunkSize sets meta.chunk_size of a new container: the size in bytes of
// the chunks content is stored in, 1 byte to MaxChunkSize (default
// DefaultChunkSize). An app may fix it for its file format.
func WithChunkSize(n int) CreateOption { return createOnly(func(o *createOptions) { o.chunkSize = n }) }

// WithDocumentType sets meta.document_type of a new container: which kind of
// app document it is, e.g. "application/vnd.example.project". It must be a
// media type; the empty string is not one, and Create refuses it (leave the
// option out for none).
func WithDocumentType(s string) CreateOption {
	return createOnly(func(o *createOptions) { o.documentType = &s })
}

// WithFullSync makes every commit reach the disk itself on macOS and iOS,
// not only the drive's cache (PRAGMA fullfsync and checkpoint_fullfsync):
// there a plain fsync leaves the data in the drive's cache, where a power
// failure loses it. A full sync takes milliseconds instead of microseconds.
// Other systems flush with every fsync already and ignore it. Default: off,
// as in SQLite. The connections of OpenAppDB get the same setting.
func WithFullSync(on bool) Option {
	return sharedOption(func(o *openOptions) { o.fullSync = on })
}

// withClock, withIDSource, withRandom and withArgon2 fix what a container
// otherwise takes from the system, so that tests and benchmarks get the same
// bytes on every run. Package amqhoratest exports them (hooks.go); apps keep
// the defaults.

// withClock sets the clock (default: SystemClock).
func withClock(c Clock) Option {
	return sharedOption(func(o *openOptions) {
		if c != nil {
			o.clock = c
		}
	})
}

// withIDSource sets the source of new IDs (default: UUIDv7Source with the
// container's clock).
func withIDSource(s IDSource) Option {
	return sharedOption(func(o *openOptions) {
		if s != nil {
			o.ids = s
		}
	})
}

// withRandom sets the source of random bytes: data keys, salts and nonces
// (default: crypto/rand).
func withRandom(r io.Reader) Option {
	return sharedOption(func(o *openOptions) {
		if r != nil {
			o.random = r
		}
	})
}

// withArgon2 sets the cost of new passwords: memory in KiB, 8 to 1,048,576
// (1 GiB), and passes, 1 to 16 (default DefaultArgon2MemoryKiB,
// DefaultArgon2Passes): what every reader accepts. Create and Open return a
// plain error for values outside. The cost is stored with each password, so
// any reader can unlock.
func withArgon2(memoryKiB, passes uint32) Option {
	return sharedOption(func(o *openOptions) {
		o.argonMemory, o.argonPasses, o.argonSet = memoryKiB, passes, true
	})
}

// check returns an error matching ErrInvalidArgument for an option out of
// range.
func (o *openOptions) check() error {
	if o.argonSet && (o.argonMemory < 8 || o.argonMemory > maxArgon2MemoryKiB || o.argonPasses < 1 ||
		o.argonPasses > maxArgon2Passes) {
		return invalidArgument("Argon2id cost %d KiB, %d passes is not between 8 and %d KiB, 1 and %d passes",
			o.argonMemory, o.argonPasses, maxArgon2MemoryKiB, maxArgon2Passes)
	}
	return nil
}

func (o *openOptions) defaults() {
	if o.random == nil {
		o.random = rand.Reader
	}
	if !o.argonSet {
		o.argonMemory, o.argonPasses = DefaultArgon2MemoryKiB, DefaultArgon2Passes
	}
	if o.clock == nil {
		o.clock = SystemClock{}
	}
	if o.ids == nil {
		o.ids = NewUUIDv7Source(o.clock)
	}
}

func buildCreateOptions(opts []CreateOption) createOptions {
	o := createOptions{createdBy: "amqhora-go " + PackageVersion, chunkSize: DefaultChunkSize}
	for _, opt := range opts {
		opt.applyCreate(&o)
	}
	o.defaults()
	return o
}

func buildOpenOptions(opts []OpenOption) openOptions {
	var o openOptions
	for _, opt := range opts {
		opt.applyOpen(&o)
	}
	o.defaults()
	return o
}

// AppDBOption configures OpenAppDB.
type AppDBOption func(*appDBOptions)

type appDBOptions struct {
	wal bool
}

// WithWAL puts the file in WAL mode, so that readers and the one writer do
// not wait for each other, and opens the WAL at once. A connection that only
// switched holds no lock until its first read, so a container closing in
// between would see no other connection and switch the file back to DELETE
// (rule R6). Opened this way, the file stays in WAL mode while a connection
// of the pool is open: keep at least one idle (the default keeps two).
func WithWAL() AppDBOption {
	return func(o *appDBOptions) { o.wal = true }
}
