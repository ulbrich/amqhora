package amqhora

import (
	"context"
	"database/sql"
	"encoding/hex"

	idump "github.com/ulbrich/amqhora/impl/go/internal/dump"
)

// dumpView returns the container's state in canonical form, in a read
// transaction (amqhoratest.DumpOf).
func (c *Container) dumpView(ctx context.Context) (d idump.Dump, err error) {
	err = c.view(ctx, func() error {
		d, err = c.dump(ctx)
		return err
	})
	return d, err
}

func (c *Container) dump(ctx context.Context) (idump.Dump, error) {
	d := idump.Dump{Nodes: []idump.DumpNode{}, Versions: []idump.DumpVersion{}, Blobs: []idump.DumpBlob{},
		Tombstones: []idump.DumpTombstone{},
		Properties: []idump.DumpProperty{}, NodeProperties: []idump.DumpNodeProperty{}, ExtensionTables: []idump.DumpExtension{}, Previews: []idump.DumpPreview{}, Signatures: []idump.DumpSignature{}, Keys: []idump.DumpKey{},
		Unlocked: c.key != nil}
	nodes, err := c.nodes(ctx, nodeSelect+" ORDER BY id")
	if err != nil {
		return d, err
	}
	for _, n := range nodes {
		dn := idump.DumpNode{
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
		dv := idump.DumpVersion{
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
		var t idump.DumpTombstone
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
			p := idump.DumpNodeProperty{Node: hex.EncodeToString(node), Key: lossyUTF8([]byte(key))}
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
			var e idump.DumpExtension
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
		d.Signatures = append(d.Signatures, idump.DumpSignature{
			ID: g.ID.Hex(), Scope: scope, Version: hexOrNil(g.Version), Scheme: g.Scheme, Signer: stringOrNil(g.Signer),
			PublicKey: hexBytesOrNil(g.PublicKey), Payload: lossyUTF8(g.Payload), CreatedAt: g.CreatedAt.UnixMilli(),
		})
	}
	return d, err
}

func (c *Container) dumpKeys(ctx context.Context) ([]idump.DumpKey, error) {
	rows, err := c.conn.QueryContext(ctx, "SELECT id, key_id, kdf, label, created_at FROM encryption_keys ORDER BY id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var keys []idump.DumpKey
	for rows.Next() {
		var k idump.DumpKey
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

func (c *Container) dumpProperties(ctx context.Context) ([]idump.DumpProperty, error) {
	rows, err := c.conn.QueryContext(ctx, "SELECT key, value FROM container_properties ORDER BY key")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	props := []idump.DumpProperty{}
	for rows.Next() {
		var p idump.DumpProperty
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

func (c *Container) dumpBlobs(ctx context.Context) ([]idump.DumpBlob, error) {
	rows, err := c.conn.QueryContext(ctx,
		"SELECT b.hash, b.size, b.encryption IS NOT NULL, c.size FROM blobs b LEFT JOIN blob_chunks c ON c.blob_hash = b.hash "+
			"ORDER BY b.hash, c.seq")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	blobs := []idump.DumpBlob{}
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
			blobs = append(blobs, idump.DumpBlob{Hash: h, Size: size, Chunks: []int64{}, Sealed: sealed})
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
