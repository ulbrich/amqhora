package amqhora

import (
	"context"
	"database/sql"
	"encoding/hex"
)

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

// Dump returns the container's state in canonical form.
func (g Maintenance) Dump(ctx context.Context) (d Dump, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		d, err = c.dump(ctx)
		return err
	})
	return d, err
}

func (c *Container) dump(ctx context.Context) (Dump, error) {
	d := Dump{Nodes: []DumpNode{}, Versions: []DumpVersion{}, Blobs: []DumpBlob{}, Tombstones: []DumpTombstone{},
		Properties: []DumpProperty{}, NodeProperties: []DumpNodeProperty{}, ExtensionTables: []DumpExtension{}, Previews: []DumpPreview{}, Signatures: []DumpSignature{}, Keys: []DumpKey{},
		Unlocked: c.key != nil}
	nodes, err := c.nodes(ctx, nodeSelect+" ORDER BY id")
	if err != nil {
		return d, err
	}
	for _, n := range nodes {
		dn := DumpNode{
			ID: n.ID.Hex(), Type: string(n.Kind), NameSealed: n.NameSealed,
			IsWritable: n.IsWritable, IsDeletable: n.IsDeletable, ChangeCount: n.ChangeCount,
			CreatedAt: n.CreatedAt.UnixMilli(), UpdatedAt: n.UpdatedAt.UnixMilli(), ChangedAt: n.ChangedAt.UnixMilli(),
		}
		dn.Parent, dn.Head = hexOrNil(n.Parent), hexOrNil(n.Head)
		if name := n.Name; !n.NameSealed || c.key != nil {
			dn.Name = &name
		}
		if n.nameMac != nil {
			m := hex.EncodeToString(n.nameMac)
			dn.NameMac = &m
		}
		if n.KeepCopies != KeepAll {
			k := n.KeepCopies
			dn.KeepCopies = &k
		}
		if n.IsDeleted() {
			t := n.DeletedAt.UnixMilli()
			dn.DeletedAt = &t
		}
		d.Nodes = append(d.Nodes, dn)
	}
	versions, err := c.versions(ctx, versionSelect+" ORDER BY v.id")
	if err != nil {
		return d, err
	}
	for _, v := range versions {
		dv := DumpVersion{
			ID: v.ID.Hex(), Node: v.File.Hex(), Parent: hexOrNil(v.Parent), Version: v.Label, Blob: v.Hash,
			MediaType: v.MediaType, Comment: stringOrNil(v.Comment), CreatedBy: stringOrNil(v.CreatedBy),
			CreatedAt: v.CreatedAt.UnixMilli(), Sealed: v.Sealed,
		}
		if v.IsDeleted() {
			t := v.DeletedAt.UnixMilli()
			dv.DeletedAt = &t
		}
		d.Versions = append(d.Versions, dv)
	}
	if d.Blobs, err = c.dumpBlobs(ctx); err != nil {
		return d, err
	}
	rows, err := c.conn.QueryContext(ctx, "SELECT id, kind, node_id, version FROM tombstones ORDER BY id")
	if err != nil {
		return d, err
	}
	defer rows.Close()
	for rows.Next() {
		var raw, node []byte
		var t DumpTombstone
		if err := rows.Scan(&raw, &t.Kind, &node, &t.Version); err != nil {
			return d, err
		}
		if t.Version != nil {
			if err := storedText(*t.Version); err != nil {
				return d, err
			}
		}
		if t.Node = nil; node != nil {
			h := hex.EncodeToString(node)
			t.Node = &h
		}
		id, err := idFromBytes(raw)
		if err != nil {
			return d, err
		}
		t.ID = id.Hex()
		d.Tombstones = append(d.Tombstones, t)
	}
	if err := rows.Err(); err != nil {
		return d, err
	}
	if d.Properties, err = c.dumpProperties(ctx); err != nil {
		return d, err
	}
	if err := c.eachRow(ctx, "SELECT node_id, key, value, typeof(value) = 'text' FROM node_properties ORDER BY node_id, key", nil,
		func(rows *sql.Rows) error {
			var node []byte
			var key string
			var value sql.RawBytes
			var text bool
			if err := rows.Scan(&node, &key, &value, &text); err != nil {
				return err
			}
			p := DumpNodeProperty{Node: hex.EncodeToString(node), Key: lossyUTF8([]byte(key))}
			if text {
				v := lossyUTF8(value)
				p.Value = &v
			}
			d.NodeProperties = append(d.NodeProperties, p)
			return nil
		}); err != nil {
		return d, err
	}
	if err := c.eachRow(ctx, "SELECT name, purpose, owner, changed_at FROM extension_tables ORDER BY name", nil,
		func(rows *sql.Rows) error {
			var e DumpExtension
			var name, purpose string
			var owner sql.NullString
			if err := rows.Scan(&name, &purpose, &owner, &e.ChangedAt); err != nil {
				return err
			}
			e.Name, e.Purpose = lossyUTF8([]byte(name)), lossyUTF8([]byte(purpose))
			if owner.Valid {
				o := lossyUTF8([]byte(owner.String))
				e.Owner = &o
			}
			d.ExtensionTables = append(d.ExtensionTables, e)
			return nil
		}); err != nil {
		return d, err
	}
	if d.Previews, err = c.dumpPreviews(ctx); err != nil {
		return d, err
	}
	keys, err := c.dumpKeys(ctx)
	if err != nil {
		return d, err
	}
	d.Keys = append(d.Keys, keys...)
	sigs, err := c.signatures(ctx, "ORDER BY id")
	for _, g := range sigs {
		scope := "version"
		if g.Version == nil {
			scope = "container"
		}
		d.Signatures = append(d.Signatures, DumpSignature{
			ID: g.ID.Hex(), Scope: scope, Version: hexOrNil(g.Version), Scheme: g.Scheme, Signer: stringOrNil(g.Signer),
			PublicKey: hexBytesOrNil(g.PublicKey), Payload: lossyUTF8(g.Payload), CreatedAt: g.CreatedAt.UnixMilli(),
		})
	}
	return d, err
}

func (c *Container) dumpKeys(ctx context.Context) ([]DumpKey, error) {
	rows, err := c.conn.QueryContext(ctx, "SELECT id, key_id, kdf, label, created_at FROM encryption_keys ORDER BY id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var keys []DumpKey
	for rows.Next() {
		var k DumpKey
		var id, keyID []byte
		if err := rows.Scan(&id, &keyID, &k.KDF, &k.Label, &k.CreatedAt); err != nil {
			return nil, err
		}
		if k.Label != nil {
			if err := storedText(*k.Label); err != nil {
				return nil, err
			}
		}
		k.ID, k.KeyID = hex.EncodeToString(id), hex.EncodeToString(keyID)
		keys = append(keys, k)
	}
	return keys, rows.Err()
}

func (c *Container) dumpProperties(ctx context.Context) ([]DumpProperty, error) {
	rows, err := c.conn.QueryContext(ctx, "SELECT key, value FROM container_properties ORDER BY key")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	props := []DumpProperty{}
	for rows.Next() {
		var p DumpProperty
		if err := rows.Scan(&p.Key, &p.Value); err != nil {
			return nil, err
		}
		if err := storedText(p.Key, p.Value); err != nil {
			return nil, err
		}
		props = append(props, p)
	}
	return props, rows.Err()
}

func (c *Container) dumpBlobs(ctx context.Context) ([]DumpBlob, error) {
	rows, err := c.conn.QueryContext(ctx,
		"SELECT b.hash, b.size, b.encryption IS NOT NULL, c.size FROM blobs b LEFT JOIN blob_chunks c ON c.blob_hash = b.hash "+
			"ORDER BY b.hash, c.seq")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	blobs := []DumpBlob{}
	for rows.Next() {
		var hash []byte
		var size int64
		var sealed bool
		var chunk *int64
		if err := rows.Scan(&hash, &size, &sealed, &chunk); err != nil {
			return nil, err
		}
		h := hex.EncodeToString(hash)
		if len(blobs) == 0 || blobs[len(blobs)-1].Hash != h {
			blobs = append(blobs, DumpBlob{Hash: h, Size: size, Chunks: []int64{}, Sealed: sealed})
		}
		if chunk != nil {
			last := &blobs[len(blobs)-1]
			last.Chunks = append(last.Chunks, *chunk)
		}
	}
	return blobs, rows.Err()
}

func hexOrNil(id *ID) *string {
	if id == nil {
		return nil
	}
	h := id.Hex()
	return &h
}

// hexBytesOrNil returns b in hex, nil for a NULL column.
func hexBytesOrNil(b []byte) *string {
	if b == nil {
		return nil
	}
	s := hex.EncodeToString(b)
	return &s
}

func stringOrNil(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}
