package amqhora

import (
	"context"
	"database/sql"
	"encoding/hex"
)

const nodeSelect = "SELECT id, parent_id, type, name, head_version_id, is_writable, is_deletable, change_count, " +
	"created_at, updated_at, changed_at, deleted_at FROM nodes"

// versionSelect joins blobs with LEFT JOIN, so that a missing blob shows as
// CORRUPT instead of a missing version.
const versionSelect = "SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, b.size, v.media_type, " +
	"v.comment, v.created_by, v.created_at, v.deleted_at FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash"

func (c *Container) nodes(ctx context.Context, query string, args ...any) ([]Node, error) {
	rows, err := c.conn.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var result []Node
	for rows.Next() {
		var (
			n                         Node
			id, parent, head          []byte
			kind                      string
			created, updated, changed int64
			deleted                   sql.NullInt64
		)
		if err := rows.Scan(&id, &parent, &kind, &n.Name, &head, &n.IsWritable, &n.IsDeletable, &n.ChangeCount,
			&created, &updated, &changed, &deleted); err != nil {
			return nil, err
		}
		if n.ID, err = idFromBytes(id); err != nil {
			return nil, err
		}
		if n.Parent, err = optionalID(parent); err != nil {
			return nil, err
		}
		if n.Head, err = optionalID(head); err != nil {
			return nil, err
		}
		n.Kind = Kind(kind)
		n.CreatedAt, n.UpdatedAt, n.ChangedAt = millis(created), millis(updated), millis(changed)
		if deleted.Valid {
			n.DeletedAt = millis(deleted.Int64)
		}
		result = append(result, n)
	}
	return result, rows.Err()
}

func (c *Container) versions(ctx context.Context, query string, args ...any) ([]Version, error) {
	rows, err := c.conn.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var result []Version
	for rows.Next() {
		var (
			v                      Version
			id, file, parent, hash []byte
			size                   sql.NullInt64
			comment, createdBy     sql.NullString
			created                int64
			deleted                sql.NullInt64
		)
		if err := rows.Scan(&id, &file, &parent, &v.Label, &hash, &size, &v.MediaType, &comment, &createdBy,
			&created, &deleted); err != nil {
			return nil, err
		}
		if v.ID, err = idFromBytes(id); err != nil {
			return nil, err
		}
		if v.File, err = idFromBytes(file); err != nil {
			return nil, err
		}
		if v.Parent, err = optionalID(parent); err != nil {
			return nil, err
		}
		if !size.Valid {
			return nil, fail(CodeCorrupt, "the content of version %s is missing", v.ID)
		}
		v.Hash, v.Size = hex.EncodeToString(hash), size.Int64
		v.Comment, v.CreatedBy = comment.String, createdBy.String
		v.CreatedAt = millis(created)
		if deleted.Valid {
			v.DeletedAt = millis(deleted.Int64)
		}
		result = append(result, v)
	}
	return result, rows.Err()
}

func optionalID(b []byte) (*ID, error) {
	if b == nil {
		return nil, nil
	}
	id, err := idFromBytes(b)
	if err != nil {
		return nil, err
	}
	return &id, nil
}
