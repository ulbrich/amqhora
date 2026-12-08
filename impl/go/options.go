package amqhora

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
	clock Clock
	ids   IDSource
}

type createOptions struct {
	openOptions
	createdBy    string
	documentType string
	chunkSize    int
}

type sharedOption func(*openOptions)

func (f sharedOption) applyOpen(o *openOptions)     { f(o) }
func (f sharedOption) applyCreate(o *createOptions) { f(&o.openOptions) }

type createOnly func(*createOptions)

func (f createOnly) applyCreate(o *createOptions) { f(o) }

// WithClock sets the clock (default: SystemClock).
func WithClock(c Clock) Option {
	return sharedOption(func(o *openOptions) {
		if c != nil {
			o.clock = c
		}
	})
}

// WithIDSource sets the source of new IDs (default: UUIDv7Source with the
// container's clock).
func WithIDSource(s IDSource) Option {
	return sharedOption(func(o *openOptions) {
		if s != nil {
			o.ids = s
		}
	})
}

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
// app document it is, e.g. "application/vnd.example.project".
func WithDocumentType(s string) CreateOption {
	return createOnly(func(o *createOptions) { o.documentType = s })
}

func (o *openOptions) defaults() {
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
