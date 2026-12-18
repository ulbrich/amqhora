package amqhora

import (
	"context"
	"database/sql"
)

// Trash is the container's trash: deleting nodes and versions, restoring and
// purging them, and emptying the trash. Get it with Container.Trash; it holds
// no state of its own.
type Trash struct{ c *Container }

// Trash returns the container's trash group.
func (c *Container) Trash() Trash { return Trash{c} }

// KeepAll as a file's KeepCopies keeps every version: nothing is pruned.
const KeepAll = -1

// DefaultKeepCopies is the KeepCopies of a new file: three previous versions
// per branch. Folders and the root keep 0. The schema's column default is 0,
// so a file inserted with plain SQL that leaves keep_copies out keeps none.
const DefaultKeepCopies = 3

// DeleteVersion moves one version of a file to the trash. It returns
// ErrInTrash if the version is there already or the file is in the trash,
// ErrNotWritable for a read-only file, and ErrIsHead for the current version.
func (g Trash) DeleteVersion(ctx context.Context, file, version ID) error {
	c := g.c
	return c.change(ctx, func(now int64) error {
		if err := c.checkDeleteVersion(ctx, file, version); err != nil {
			return err
		}
		_, err := c.conn.ExecContext(ctx, "UPDATE versions SET deleted_at = ? WHERE id = ?", now, version[:])
		return err
	})
}

// checkDeleteVersion runs the checks of Trash.DeleteVersion. Order:
// SPECIFICATION 3.3, soft_delete_version.
func (c *Container) checkDeleteVersion(ctx context.Context, file, version ID) error {
	n, err := c.file(ctx, file) // NOT_FOUND, NOT_A_FILE
	if err != nil {
		return err
	}
	v, err := c.versionOf(ctx, n, version) // NOT_FOUND
	if err != nil {
		return err
	}
	if err := ensure(!v.IsDeleted(), CodeInTrash, "version %s is in the trash already", version); err != nil {
		return err
	}
	if err := c.checkWritable(ctx, n); err != nil { // IN_TRASH, NOT_WRITABLE
		return err
	}
	return ensure(n.Head == nil || *n.Head != version, CodeIsHead, "version %s is the current one", version)
}

// RestoreVersion takes one version of a file out of the trash. It returns
// ErrNotInTrash unless the version is soft-deleted.
func (g Trash) RestoreVersion(ctx context.Context, file, version ID) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		if err := c.checkRestoreVersion(ctx, file, version); err != nil {
			return err
		}
		_, err := c.conn.ExecContext(ctx, "UPDATE versions SET deleted_at = NULL WHERE id = ?", version[:])
		return err
	})
}

// checkRestoreVersion runs the checks of Trash.RestoreVersion. Order:
// SPECIFICATION 3.3, restore_version.
func (c *Container) checkRestoreVersion(ctx context.Context, file, version ID) error {
	n, err := c.file(ctx, file) // NOT_FOUND, NOT_A_FILE
	if err != nil {
		return err
	}
	v, err := c.versionOf(ctx, n, version) // NOT_FOUND
	if err != nil {
		return err
	}
	if err := ensure(v.IsDeleted(), CodeNotInTrash, "version %s is not in the trash", version); err != nil {
		return err
	}
	return c.checkWritable(ctx, n) // IN_TRASH, NOT_WRITABLE
}

// SetKeepCopies sets how many previous versions per branch a file keeps
// (KeepAll: every version) and prunes the others at once. A new file keeps
// DefaultKeepCopies; 0 keeps only the current version and the tip of every
// branch. Every Write and Revert prunes too. The current version, the branch
// tips and versions in the trash are never pruned. Like a content change, it
// needs a writable file outside the trash. A negative number other than KeepAll returns ErrInvalidArgument.
func (c *Container) SetKeepCopies(ctx context.Context, file ID, copies int) error {
	if copies < 0 && copies != KeepAll {
		return invalidArgument("keep copies %d is negative", copies)
	}
	return c.change(ctx, func(now int64) error { return c.setKeepCopies(ctx, file, copies, now) })
}

// setKeepCopies is SetKeepCopies in the caller's write transaction.
func (c *Container) setKeepCopies(ctx context.Context, file ID, copies int, now int64) error {
	if copies < 0 && copies != KeepAll {
		return invalidArgument("keep copies %d is negative", copies)
	}
	p, err := c.checkSetKeepCopies(ctx, file, copies, now)
	if err != nil || p.assignments == "" {
		return err
	}
	if err := c.applyNodeChange(ctx, p); err != nil {
		return err
	}
	return c.prune(ctx, file)
}

// checkSetKeepCopies runs the checks of SetKeepCopies. Order:
// SPECIFICATION 3.3, set_keep_copies.
func (c *Container) checkSetKeepCopies(ctx context.Context, file ID, copies int, now int64) (nodeChange, error) {
	n, err := c.existing(ctx, file) // NOT_FOUND
	if err != nil {
		return nodeChange{}, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root has no versions"); err != nil {
		return nodeChange{}, err
	}
	if err := ensure(n.IsFile(), CodeNotAFile, "node %s is not a file", n.ID); err != nil {
		return nodeChange{}, err
	}
	if err := c.checkWritable(ctx, n); err != nil { // IN_TRASH, NOT_WRITABLE
		return nodeChange{}, err
	}
	if n.KeepCopies == copies {
		return nodeChange{}, nil
	}
	var value any
	if copies != KeepAll {
		value = copies
	}
	return nodeChange{id: file, assignments: "keep_copies = ?, changed_at = ?", args: []any{value, now}}, nil
}

// Empty deletes for good everything in the trash that can be: every
// soft-deleted node with everything inside it (unless something inside was
// made non-deletable), then every soft-deleted version of a writable file
// outside the trash. Their IDs are kept as tombstones. Content stays until
// CollectGarbage.
func (g Trash) Empty(ctx context.Context) error {
	c := g.c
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

// CollectGarbage deletes the content that no version uses any more, also no version
// in the trash.
func (g Maintenance) CollectGarbage(ctx context.Context) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		_, err := c.conn.ExecContext(ctx,
			"DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)")
		return err
	})
}

// ---------------------------------------------------------------------------
// Helpers; the caller holds the lock.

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

// keptVersions returns the versions pruning keeps, but the signed ones: the
// current version and the branch tips, each with up to keep versions above it
// that are not in the trash. The next such version above each one is found
// once, and the walks stop where an earlier one kept more.
func keptVersions(links map[ID]versionLink, keep int64, head *ID) map[ID]bool {
	// the next version from p up that is not in the trash, each version
	// walked once
	skipDeleted := newSkipWalk(func(id ID) *ID { return links[id].parent }, func(id ID) bool {
		l, ok := links[id]
		return ok && l.deleted
	}, len(links))
	liveAbove := func(p *ID) *ID {
		// a missing version, or a cycle in the trash, ends the walk
		end := skipDeleted.end(p)
		if end == nil {
			return nil
		}
		if l, ok := links[*end]; !ok || l.deleted {
			return nil
		}
		return end
	}
	up := make(map[ID]*ID, len(links))
	// a version is a tip unless it is the next live version above another
	// live one
	notTip := map[ID]bool{}
	for id, l := range links {
		if !l.deleted {
			up[id] = liveAbove(l.parent)
			if up[id] != nil {
				notTip[*up[id]] = true
			}
		}
	}
	kept := map[ID]bool{}
	b := budgets{}
	// no walk is longer than the versions there are, whatever keep says
	steps := int(min(keep, int64(len(links))))
	for id, l := range links {
		if l.deleted || (notTip[id] && (head == nil || *head != id)) {
			continue
		}
		kept[id] = true
		b.walk(up[id], steps, func(x ID) *ID { return up[x] }, func(x ID) { kept[x] = true })
	}
	return kept
}

// newParents returns the new parent of each version that stays and whose
// parent goes: the nearest version above that stays.
func newParents(links map[ID]versionLink, removed map[ID]bool) map[ID]*ID {
	surviving := newSkipWalk(func(id ID) *ID { return links[id].parent }, func(id ID) bool { return removed[id] },
		len(links))
	out := map[ID]*ID{}
	for id, l := range links {
		if !removed[id] && l.parent != nil && removed[*l.parent] {
			out[id] = surviving.end(l.parent)
		}
	}
	return out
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
	var k int64
	if keep.Int64 > 0 {
		k = keep.Int64
	}
	kept := keptVersions(links, k, head)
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
	for id, p := range newParents(links, removed) {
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
	rows, done, err := c.conn.query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer done()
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
