// Package dump holds the types of the canonical dump of the conformance
// tests, which package amqhoratest exports.
package dump

// Dump is a container's state in the canonical form of the conformance tests.
// It encodes with encoding/json to exactly that form.
type Dump struct {
	Nodes      []DumpNode      `json:"nodes"`      // sorted by ID
	Versions   []DumpVersion   `json:"versions"`   // sorted by ID
	Blobs      []DumpBlob      `json:"blobs"`      // sorted by hash
	Tombstones []DumpTombstone `json:"tombstones"` // sorted by ID
	Properties []DumpProperty  `json:"properties"` // sorted by key
	// NodeProperties are sorted by node, then key.
	NodeProperties []DumpNodeProperty `json:"node_properties"`
	// ExtensionTables is the register of extension tables, sorted by name.
	ExtensionTables []DumpExtension `json:"extension_tables"`
	Previews        []DumpPreview   `json:"previews"`   // sorted by node and size
	Signatures      []DumpSignature `json:"signatures"` // sorted by ID
	Keys            []DumpKey       `json:"keys"`       // sorted by ID
	Unlocked        bool            `json:"unlocked"`   // whether this connection holds the data key
}

// DumpKey is one wrapping of the data key, without the wrapped key.
type DumpKey struct {
	ID        string  `json:"id"`
	KeyID     string  `json:"key_id"`
	KDF       string  `json:"kdf"`
	Label     *string `json:"label"`
	CreatedAt int64   `json:"created_at"`
}

// DumpSignature is one signature without its signature bytes.
type DumpSignature struct {
	ID        string  `json:"id"`
	Scope     string  `json:"scope"`
	Version   *string `json:"version"`
	Scheme    string  `json:"scheme"`
	Signer    *string `json:"signer"`
	PublicKey *string `json:"public_key"` // hex; nil without one (cms)
	Payload   string  `json:"payload"`
	CreatedAt int64   `json:"created_at"`
}

// DumpProperty is one app property.
type DumpProperty struct {
	Key   string `json:"key"`
	Value string `json:"value"`
}

// DumpNodeProperty is one property of a node; Value is nil for a stored
// value that is not text.
type DumpNodeProperty struct {
	Node  string  `json:"node"`
	Key   string  `json:"key"`
	Value *string `json:"value"`
}

// DumpExtension is one entry of the register of extension tables.
type DumpExtension struct {
	Name      string  `json:"name"`
	Purpose   string  `json:"purpose"`
	Owner     *string `json:"owner"`
	ChangedAt int64   `json:"changed_at"`
}

// DumpNode is one row of the nodes table. IDs are 32 hex digits, times Unix
// milliseconds.
type DumpNode struct {
	ID          string  `json:"id"`
	Parent      *string `json:"parent"`
	Type        string  `json:"type"`
	Name        *string `json:"name"` // nil for a sealed name while locked
	NameSealed  bool    `json:"name_sealed"`
	NameMac     *string `json:"name_mac"`
	Head        *string `json:"head"`
	IsWritable  bool    `json:"is_writable"`
	IsDeletable bool    `json:"is_deletable"`
	KeepCopies  *int    `json:"keep_copies"` // nil: keep every version
	ChangeCount int64   `json:"change_count"`
	CreatedAt   int64   `json:"created_at"`
	UpdatedAt   int64   `json:"updated_at"`
	ChangedAt   int64   `json:"changed_at"`
	DeletedAt   *int64  `json:"deleted_at"`
}

// DumpVersion is one row of the versions table.
type DumpVersion struct {
	ID        string  `json:"id"`
	Node      string  `json:"node"`
	Parent    *string `json:"parent"`
	Version   string  `json:"version"`
	Blob      string  `json:"blob"`
	MediaType string  `json:"media_type"`
	Comment   *string `json:"comment"`
	CreatedBy *string `json:"created_by"`
	CreatedAt int64   `json:"created_at"`
	DeletedAt *int64  `json:"deleted_at"`
	Sealed    bool    `json:"sealed"`
}

// DumpBlob is one stored content with the plain sizes of its chunks in order.
type DumpBlob struct {
	Hash   string  `json:"hash"`
	Size   int64   `json:"size"`
	Chunks []int64 `json:"chunks"`
	Sealed bool    `json:"sealed"`
}

// DumpTombstone is one hard-deleted ID. A version's tombstone also names its
// file and version string.
type DumpTombstone struct {
	ID      string  `json:"id"`
	Kind    string  `json:"kind"`
	Node    *string `json:"node"`
	Version *string `json:"version"`
}

// DumpPreview is one preview, with its image as SHA-256 (nil if sealed while
// locked) and size.
type DumpPreview struct {
	Node      string  `json:"node"`
	MaxPx     int     `json:"max_px"`
	MediaType string  `json:"media_type"`
	Hash      *string `json:"hash"`
	Size      int     `json:"size"`
	CreatedAt int64   `json:"created_at"`
	Sealed    bool    `json:"sealed"`
}
