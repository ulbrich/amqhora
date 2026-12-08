package amqhora

import (
	"context"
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
}

// DumpProperty is one app property.
type DumpProperty struct {
	Key   string `json:"key"`
	Value string `json:"value"`
}

// DumpNode is one row of the nodes table. IDs are 32 hex digits, times Unix
// milliseconds.
type DumpNode struct {
	ID          string  `json:"id"`
	Parent      *string `json:"parent"`
	Type        string  `json:"type"`
	Name        string  `json:"name"`
	Head        *string `json:"head"`
	IsWritable  bool    `json:"is_writable"`
	IsDeletable bool    `json:"is_deletable"`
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
}

// DumpBlob is one stored content with the sizes of its chunks in order.
type DumpBlob struct {
	Hash   string  `json:"hash"`
	Size   int64   `json:"size"`
	Chunks []int64 `json:"chunks"`
}

// DumpTombstone is one hard-deleted ID.
type DumpTombstone struct {
	ID   string `json:"id"`
	Kind string `json:"kind"`
}

// Dump returns the container's state in canonical form.
func (c *Container) Dump(ctx context.Context) (d Dump, err error) {
	err = c.view(ctx, func() error {
		d, err = c.dump(ctx)
		return err
	})
	return d, err
}

func (c *Container) dump(ctx context.Context) (Dump, error) {
	d := Dump{Nodes: []DumpNode{}, Versions: []DumpVersion{}, Blobs: []DumpBlob{}, Tombstones: []DumpTombstone{}, Properties: []DumpProperty{}}
	nodes, err := c.nodes(ctx, nodeSelect+" ORDER BY id")
	if err != nil {
		return d, err
	}
	for _, n := range nodes {
		dn := DumpNode{
			ID: n.ID.Hex(), Type: string(n.Kind), Name: n.Name,
			IsWritable: n.IsWritable, IsDeletable: n.IsDeletable, ChangeCount: n.ChangeCount,
			CreatedAt: n.CreatedAt.UnixMilli(), UpdatedAt: n.UpdatedAt.UnixMilli(), ChangedAt: n.ChangedAt.UnixMilli(),
		}
		dn.Parent, dn.Head = hexOrNil(n.Parent), hexOrNil(n.Head)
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
			CreatedAt: v.CreatedAt.UnixMilli(),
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
	rows, err := c.conn.QueryContext(ctx, "SELECT id, kind FROM tombstones ORDER BY id")
	if err != nil {
		return d, err
	}
	defer rows.Close()
	for rows.Next() {
		var raw []byte
		var t DumpTombstone
		if err := rows.Scan(&raw, &t.Kind); err != nil {
			return d, err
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
	d.Properties, err = c.dumpProperties(ctx)
	return d, err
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
		props = append(props, p)
	}
	return props, rows.Err()
}

func (c *Container) dumpBlobs(ctx context.Context) ([]DumpBlob, error) {
	rows, err := c.conn.QueryContext(ctx,
		"SELECT b.hash, b.size, c.size FROM blobs b LEFT JOIN blob_chunks c ON c.blob_hash = b.hash ORDER BY b.hash, c.seq")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	blobs := []DumpBlob{}
	for rows.Next() {
		var hash []byte
		var size int64
		var chunk *int64
		if err := rows.Scan(&hash, &size, &chunk); err != nil {
			return nil, err
		}
		h := hex.EncodeToString(hash)
		if len(blobs) == 0 || blobs[len(blobs)-1].Hash != h {
			blobs = append(blobs, DumpBlob{Hash: h, Size: size, Chunks: []int64{}})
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

func stringOrNil(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}
