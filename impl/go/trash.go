package amqhora

import (
	"context"
	"database/sql"
	"fmt"
)

// KeepAll as a file's KeepCopies keeps every version: nothing is pruned.
const KeepAll = -1

// SoftDeleteVersion moves one version of a file to the trash. It returns
// ErrInTrash if the version is there already or the file is in the trash,
// ErrNotWritable for a read-only file, and ErrIsHead for the current version.
func (c *Container) SoftDeleteVersion(ctx context.Context, file, version ID) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.file(ctx, file)
		if err != nil {
			return err
		}
		v, err := c.versionOf(ctx, n, version)
		if err != nil {
			return err
		}
		if v.IsDeleted() {
			return fail(CodeInTrash, "version %s is in the trash already", version)
		}
		if err := c.checkWritable(ctx, n); err != nil {
			return err
		}
		if n.Head != nil && *n.Head == version {
			return fail(CodeIsHead, "version %s is the current one", version)
		}
		_, err = c.conn.ExecContext(ctx, "UPDATE versions SET deleted_at = ? WHERE id = ?", now, version[:])
		return err
	})
}

// RestoreVersion takes one version of a file out of the trash. It returns
// ErrNotInTrash unless the version is soft-deleted.
func (c *Container) RestoreVersion(ctx context.Context, file, version ID) error {
	return c.change(ctx, func(int64) error {
		n, err := c.file(ctx, file)
		if err != nil {
			return err
		}
		v, err := c.versionOf(ctx, n, version)
		if err != nil {
			return err
		}
		if !v.IsDeleted() {
			return fail(CodeNotInTrash, "version %s is not in the trash", version)
		}
		if err := c.checkWritable(ctx, n); err != nil {
			return err
		}
		_, err = c.conn.ExecContext(ctx, "UPDATE versions SET deleted_at = NULL WHERE id = ?", version[:])
		return err
	})
}

// SetKeepCopies sets how many previous versions per branch a file keeps
// (KeepAll: every version) and prunes the others at once. A new file keeps 0:
// only the current version and the tip of every branch. Every Write and Revert
// prunes too. The current version, the branch tips and versions in the trash
// are never pruned. Like a content change, it needs a writable file outside
// the trash.
func (c *Container) SetKeepCopies(ctx context.Context, file ID, copies int) error {
	if copies < 0 && copies != KeepAll {
		return fmt.Errorf("amqhora: keep copies %d is negative", copies)
	}
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, file)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root has no versions")
		}
		if !n.IsFile() {
			return fail(CodeNotAFile, "node %s is not a file", n.ID)
		}
		if err := c.checkWritable(ctx, n); err != nil {
			return err
		}
		if n.KeepCopies == copies {
			return nil
		}
		var value any
		if copies != KeepAll {
			value = copies
		}
		if err := c.modify(ctx, file, "keep_copies = ?, changed_at = ?", value, now); err != nil {
			return err
		}
		return c.prune(ctx, file)
	})
}

// EmptyTrash deletes for good everything in the trash that can be: every
// soft-deleted node with everything inside it (unless something inside was
// made non-deletable), then every soft-deleted version of a writable file
// outside the trash. Their IDs are kept as tombstones. Content stays until
// GCBlobs.
func (c *Container) EmptyTrash(ctx context.Context) error {
	return c.change(ctx, func(int64) error {
		deleted, err := c.selectIDs(ctx, "SELECT id FROM nodes WHERE deleted_at IS NOT NULL")
		if err != nil {
			return err
		}
		for _, id := range deleted {
			if t, err := c.subtreeHasNonDeletable(ctx, id); err != nil || t {
				if err != nil {
					return err
				}
				continue
			}
			// ON DELETE CASCADE removes the subtree; a node inside that was
			// deleted already is gone, which is fine
			if _, err := c.conn.ExecContext(ctx, "DELETE FROM nodes WHERE id = ?", id[:]); err != nil {
				return err
			}
		}
		files, err := c.selectIDs(ctx, "SELECT DISTINCT v.node_id FROM versions v JOIN nodes n ON n.id = v.node_id "+
			"WHERE v.deleted_at IS NOT NULL AND n.is_writable = 1")
		if err != nil {
			return err
		}
		for _, file := range files {
			if t, err := c.inTrash(ctx, file); err != nil || t {
				if err != nil {
					return err
				}
				continue
			}
			gone, err := c.selectIDs(ctx, "SELECT id FROM versions WHERE node_id = ? AND deleted_at IS NOT NULL", file[:])
			if err != nil {
				return err
			}
			if err := c.removeVersions(ctx, file, gone); err != nil {
				return err
			}
		}
		return nil
	})
}

// GCBlobs deletes the content that no version uses any more, also no version
// in the trash.
func (c *Container) GCBlobs(ctx context.Context) error {
	return c.change(ctx, func(int64) error {
		_, err := c.conn.ExecContext(ctx,
			"DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)")
		return err
	})
}

// ---------------------------------------------------------------------------
// Helpers; the caller holds c.mu.

// versionLink is what pruning needs to know about a version.
type versionLink struct {
	parent  *ID
	deleted bool
}

// links returns the parent and trash state of every version of file.
func (c *Container) links(ctx context.Context, file ID) (map[ID]versionLink, error) {
	rows, err := c.conn.QueryContext(ctx, "SELECT id, parent_id, deleted_at IS NOT NULL FROM versions WHERE node_id = ?", file[:])
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	links := map[ID]versionLink{}
	for rows.Next() {
		var raw, parent []byte
		var l versionLink
		if err := rows.Scan(&raw, &parent, &l.deleted); err != nil {
			return nil, err
		}
		id, err := idFromBytes(raw)
		if err != nil {
			return nil, err
		}
		if l.parent, err = optionalID(parent); err != nil {
			return nil, err
		}
		links[id] = l
	}
	return links, rows.Err()
}

// prune removes the versions of file that its KeepCopies no longer keeps: all
// but the current version, the branch tips and the signed versions, the
// current version and the tips each with up to KeepCopies versions above it.
// Versions in the trash neither count nor go.
func (c *Container) prune(ctx context.Context, file ID) error {
	var keep sql.NullInt64
	var rawHead []byte
	if err := c.conn.QueryRowContext(ctx, "SELECT keep_copies, head_version_id FROM nodes WHERE id = ?", file[:]).
		Scan(&keep, &rawHead); err != nil {
		return err
	}
	if !keep.Valid {
		return nil
	}
	head, err := optionalID(rawHead)
	if err != nil {
		return err
	}
	links, err := c.links(ctx, file)
	if err != nil {
		return err
	}
	// liveAbove returns the next version above p that is not in the trash.
	liveAbove := func(p *ID) *ID {
		for fuel := len(links); p != nil && fuel > 0; fuel-- {
			l, ok := links[*p]
			if !ok {
				return nil
			}
			if !l.deleted {
				return p
			}
			p = l.parent
		}
		return nil
	}
	// a version is a tip unless it is the next live version above another
	// live one
	notTip := map[ID]bool{}
	for _, l := range links {
		if !l.deleted {
			if above := liveAbove(l.parent); above != nil {
				notTip[*above] = true
			}
		}
	}
	kept := map[ID]bool{}
	for id, l := range links {
		if l.deleted || (notTip[id] && (head == nil || *head != id)) {
			continue
		}
		kept[id] = true
		p := l.parent
		for i := int64(0); i < keep.Int64; i++ {
			above := liveAbove(p)
			if above == nil {
				break
			}
			kept[*above] = true
			p = links[*above].parent
		}
	}
	signed, err := c.selectIDs(ctx, "SELECT DISTINCT s.version_id FROM signatures s JOIN versions v ON v.id = s.version_id "+
		"WHERE v.node_id = ?", file[:])
	if err != nil {
		return err
	}
	for _, id := range signed {
		kept[id] = true
	}
	var gone []ID
	for id, l := range links {
		if !l.deleted && !kept[id] {
			gone = append(gone, id)
		}
	}
	return c.removeVersions(ctx, file, gone)
}

// removeVersions deletes versions of file for good. Their children move up to
// the nearest version above that stays; the tombstones record the IDs and
// version strings.
func (c *Container) removeVersions(ctx context.Context, file ID, gone []ID) error {
	if len(gone) == 0 {
		return nil
	}
	links, err := c.links(ctx, file)
	if err != nil {
		return err
	}
	removed := map[ID]bool{}
	for _, id := range gone {
		removed[id] = true
	}
	for id, l := range links {
		if removed[id] || l.parent == nil || !removed[*l.parent] {
			continue
		}
		p := l.parent
		for fuel := len(links); p != nil && removed[*p] && fuel > 0; fuel-- {
			p = links[*p].parent
		}
		var parent any
		if p != nil {
			parent = p[:]
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET parent_id = ? WHERE id = ?", parent, id[:]); err != nil {
			return err
		}
	}
	// detach first: a removed version may be the parent of another
	for _, id := range gone {
		if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET parent_id = NULL WHERE id = ?", id[:]); err != nil {
			return err
		}
	}
	for _, id := range gone {
		if _, err := c.conn.ExecContext(ctx, "DELETE FROM versions WHERE id = ?", id[:]); err != nil {
			return err
		}
	}
	return nil
}

// selectIDs returns the IDs a query selects.
func (c *Container) selectIDs(ctx context.Context, query string, args ...any) ([]ID, error) {
	rows, err := c.conn.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var found []ID
	for rows.Next() {
		var raw []byte
		if err := rows.Scan(&raw); err != nil {
			return nil, err
		}
		id, err := idFromBytes(raw)
		if err != nil {
			return nil, err
		}
		found = append(found, id)
	}
	return found, rows.Err()
}
