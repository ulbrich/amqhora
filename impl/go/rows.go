package amqhora

import (
	"context"
	"database/sql"
	"encoding/hex"
	"strings"
	"unicode/utf8"
)

// countChange is the SQL assignment that counts one change of a node. The count wraps from the largest
// to the smallest 64-bit integer, as in Go, instead of failing with SQLite's integer overflow.
const countChange = "change_count = CASE change_count WHEN 9223372036854775807 " +
	"THEN -9223372036854775807 - 1 ELSE change_count + 1 END"

const nodeSelect = "SELECT id, parent_id, type, name, head_version_id, is_writable, is_deletable, keep_copies, change_count, " +
	"created_at, updated_at, changed_at, deleted_at, name_mac FROM nodes"

// childStep is the recursive step of a walk down the tree in a CTE
// down(id): the children of every node in down, live or in the trash, found
// through the index nodes_parent. UNION keeps a damaged file with a cycle
// from looping.
const childStep = `
		  UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id`

// versionSelect joins blobs with LEFT JOIN, so that a missing blob shows as
// CORRUPT instead of a missing version.
const versionSelect = "SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, b.size, v.media_type, " +
	"v.comment, v.created_by, v.created_at, v.deleted_at, b.compression, b.encryption " +
	"FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash"

func (c *Container) nodes(ctx context.Context, query string, args ...any) ([]Node, error) {
	rows, done, err := c.conn.query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer done()
	var result []Node
	for rows.Next() {
		var (
			n                         Node
			id, parent, head          []byte
			kind                      string
			created, updated, changed int64
			writable, deletable       int64
			deleted, keep             sql.NullInt64
			name                      any
		)
		if err := rows.Scan(&id, &parent, &kind, &name, &head, &writable, &deletable, &keep, &n.ChangeCount,
			&created, &updated, &changed, &deleted, &n.nameMac); err != nil {
			return nil, err
		}
		if err := checkNodeRow(kind, parent, head, name, n.nameMac, writable, deletable, keep, deleted); err != nil {
			return nil, err
		}
		n.IsWritable, n.IsDeletable = writable == 1, deletable == 1
		n.KeepCopies = KeepAll
		if keep.Valid {
			n.KeepCopies = int(keep.Int64)
		}
		if n.ID, err = idFromBytes(id); err != nil {
			return nil, err
		}
		if n.Name, n.NameSealed, err = c.openName(id, name); err != nil {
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
	rows, done, err := c.conn.query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer done()
	var result []Version
	for rows.Next() {
		var (
			v                      Version
			id, file, parent, hash []byte
			size                   sql.NullInt64
			comment, createdBy     any
			created                int64
			deleted                sql.NullInt64
			compression, sealing   sql.NullString
		)
		if err := rows.Scan(&id, &file, &parent, &v.Label, &hash, &size, &v.MediaType, &comment, &createdBy,
			&created, &deleted, &compression, &sealing); err != nil {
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
		if err := storedText(v.Label, v.MediaType); err != nil {
			return nil, err
		}
		if len(hash) != 32 {
			return nil, corruptRow("versions")
		}
		if err := checkVersionRow(v.Label, v.MediaType, comment, createdBy); err != nil {
			return nil, err
		}
		if err := checkBlobRow(size.Int64, compression, sealing); err != nil {
			return nil, err
		}
		v.Hash, v.Size, v.Sealed = hex.EncodeToString(hash), size.Int64, sealing.Valid
		v.hasText = comment != nil || createdBy != nil
		if v.Comment, _, err = c.openText(sealContext("versions.comment", id), comment); err != nil {
			return nil, err
		}
		if v.CreatedBy, _, err = c.openText(sealContext("versions.created_by", id), createdBy); err != nil {
			return nil, err
		}
		v.CreatedAt = millis(created)
		if deleted.Valid {
			v.DeletedAt = millis(deleted.Int64)
		}
		result = append(result, v)
	}
	return result, rows.Err()
}

// storedText fails with ErrCorrupt unless every text read from the file is
// valid UTF-8: stored text that is not is damage.
func storedText(texts ...string) error {
	for _, s := range texts {
		if !utf8.ValidString(s) {
			return fail(CodeCorrupt, "stored text is not valid UTF-8")
		}
	}
	return nil
}

// openName opens a node's name like openText; a sealed name, once opened,
// must be a valid name (SPECIFICATION 2.2), which the schema cannot check.
func (c *Container) openName(id []byte, stored any) (name string, sealed bool, err error) {
	return openNameWith(c.key, id, stored)
}

// openNameWith is openName with key (nil: locked).
func openNameWith(key *dataKey, id []byte, stored any) (name string, sealed bool, err error) {
	name, sealed, err = openTextWith(key, sealContext("nodes.name", id), stored)
	if err == nil && sealed && key != nil && !ValidName(name) {
		return "", true, fail(CodeCorrupt, "a sealed name is not a valid name")
	}
	return name, sealed, err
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

// lossyUTF8 decodes b as UTF-8 for people (SPECIFICATION R10): each maximal
// subpart of an invalid sequence becomes one U+FFFD, as the WHATWG decoder,
// Dart's utf8.decode with allowMalformed and Rust's from_utf8_lossy do
// (Go's own conversions give one per byte).
func lossyUTF8(b []byte) string {
	if utf8.Valid(b) {
		return string(b)
	}
	var out strings.Builder
	for i := 0; i < len(b); {
		c := b[i]
		if c < 0x80 {
			out.WriteByte(c)
			i++
			continue
		}
		// how many continuation bytes follow, and the range of the first
		need, lo, hi := 0, byte(0x80), byte(0xbf)
		switch {
		case c >= 0xc2 && c <= 0xdf:
			need = 1
		case c == 0xe0:
			need, lo = 2, 0xa0
		case c == 0xed:
			need, hi = 2, 0x9f
		case c >= 0xe1 && c <= 0xef:
			need = 2
		case c == 0xf0:
			need, lo = 3, 0x90
		case c == 0xf4:
			need, hi = 3, 0x8f
		case c >= 0xf1 && c <= 0xf3:
			need = 3
		}
		j := i + 1
		for k := 0; k < need && j < len(b) && b[j] >= lo && b[j] <= hi; k++ {
			j++
			lo, hi = 0x80, 0xbf
		}
		if need == 0 || j-i-1 < need {
			// the maximal subpart b[i:j], without the byte that ended it
			out.WriteRune(utf8.RuneError)
		} else {
			out.Write(b[i:j])
		}
		i = j
	}
	return out.String()
}
