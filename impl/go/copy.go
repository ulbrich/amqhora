package amqhora

import "context"

// Copy copies a file or a folder with everything in it into the folder into,
// under its own name, and returns the copy's ID.
//
// A copy is new: new IDs and no history. A file's copy has one version, "1",
// with the content and media type of the current version and no comment or
// author; a file without content stays without. Flags, KeepCopies, the
// node's role and app properties, sealed names and previews are copied; older
// versions, soft-deleted nodes and signatures are not. Sealed names and
// previews are sealed again for their copies, which needs the container
// unlocked.
func (c *Container) Copy(ctx context.Context, id, into ID) (ID, error) {
	return c.copy(ctx, id, into, nil)
}

// CopyAs is Copy under a new name.
func (c *Container) CopyAs(ctx context.Context, id, into ID, name string) (ID, error) {
	return c.copy(ctx, id, into, &name)
}

// copied is one node of a copy with its new ID and, for a file with content,
// its new version's ID.
type copied struct {
	node     Node
	id       ID
	version  *ID
	previews []Preview // with their images opened
}

func (c *Container) copy(ctx context.Context, id, into ID, name *string) (top ID, err error) {
	err = c.change(ctx, func(now int64) error {
		plan, err := c.checkCopy(ctx, id, into, name)
		if err != nil {
			return err
		}
		top = plan[0].id
		return c.applyCopy(ctx, plan, id, into, name, now)
	})
	if err != nil {
		return ID{}, err
	}
	return top, nil
}

// applyCopy writes the copies of a checked copy; the first is the copy of
// id, into into under name (nil: its own).
func (c *Container) applyCopy(ctx context.Context, plan []copied, id, into ID, name *string, now int64) error {
	newIDs := map[ID]ID{}
	for _, e := range plan {
		newIDs[e.node.ID] = e.id
	}
	for _, e := range plan {
		parent, newName := newIDs[*e.node.Parent], e.node.Name
		if e.node.ID == id {
			parent = into
			if name != nil {
				newName = *name
			}
		}
		if err := c.copyNode(ctx, e, parent, newName, now); err != nil {
			return err
		}
	}
	return nil
}

// checkCopy runs the checks of a copy of id into the folder into and
// returns its plan with the new IDs, drawn once the nodes it copies are
// known. Order: SPECIFICATION 3.3, copy.
func (c *Container) checkCopy(ctx context.Context, id, into ID, name *string) ([]copied, error) {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return nil, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root cannot be copied"); err != nil {
		return nil, err
	}
	p, err := c.existing(ctx, into) // NOT_FOUND
	if err != nil {
		return nil, err
	}
	if err := ensure(!p.IsFile(), CodeNotAFolder, "node %s is a file", into); err != nil {
		return nil, err
	}
	nodes, err := c.copyPlan(ctx, id)
	if err != nil {
		return nil, err
	}
	// the order of the specification: a node, then its new version's ID
	plan := make([]copied, len(nodes))
	var fresh []ID
	for i, m := range nodes {
		plan[i] = copied{node: m, id: c.ids.NextID()}
		fresh = append(fresh, plan[i].id)
		if m.Head != nil {
			vid := c.ids.NextID()
			plan[i].version = &vid
			fresh = append(fresh, vid)
		}
	}
	if err := c.checkFresh(ctx, fresh); err != nil { // ID_TAKEN, HARD_DELETED
		return nil, err
	}
	if name != nil {
		if err := checkName(*name); err != nil { // INVALID_NAME
			return nil, err
		}
	}
	for _, t := range []ID{id, into} {
		if err := refuse(CodeInTrash, "the node or the folder is in the trash")(c.inTrash(ctx, t)); err != nil {
			return nil, err
		}
	}
	top := plan[0].id
	if needKey, err := c.copyNeedsKey(ctx, plan); err != nil {
		return nil, err
	} else if needKey {
		if err := c.requireKey(ctx); err != nil { // NOT_ENCRYPTED, LOCKED
			return nil, err
		}
	}
	if err := c.keyForName(ctx, false, into, n.NameSealed, top); err != nil { // NOT_ENCRYPTED, LOCKED
		return nil, err
	}
	plain, nameMac := c.ownName(n)
	if name != nil {
		plain, nameMac = name, c.nameMac(*name)
	}
	if err := refuse(CodeNameTaken, "the name exists in %s", into)(c.nameTaken(ctx, into, plain, nameMac, top)); err != nil {
		return nil, err
	}
	d, err := c.depth(ctx, into)
	if err != nil {
		return nil, err
	}
	if err := ensure(d+1+planHeight(plan) <= maxDepth, CodeNestedTooDeep, "the copy would be more than %d levels deep", maxDepth); err != nil {
		return nil, err
	}
	// what the writes copy: the previews, opened (CORRUPT if one does not)
	for i := range plan {
		if plan[i].previews, err = c.previewRows(ctx, plan[i].node.ID); err != nil {
			return nil, err
		}
		for j := range plan[i].previews {
			q := &plan[i].previews[j]
			if q.Image, err = c.previewImage(*q); err != nil {
				return nil, err
			}
		}
	}
	return plan, nil
}

// copyNeedsKey reports whether a copy plan holds a sealed name or a sealed
// preview, which are sealed again for their copies.
func (c *Container) copyNeedsKey(ctx context.Context, plan []copied) (bool, error) {
	for _, e := range plan {
		if e.node.NameSealed {
			return true, nil
		}
		sealed, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NOT NULL)",
			e.node.ID[:])
		if err != nil || sealed {
			return sealed, err
		}
	}
	return false, nil
}

// copyNode writes the copy of one node of a plan into parent as name: its
// row, its new version, its flags, app properties and previews.
func (c *Container) copyNode(ctx context.Context, e copied, parent ID, name string, now int64) error {
	m := e.node
	value, mac, err := c.storedName(e.id, name, m.NameSealed)
	if err != nil {
		return err
	}
	if _, err := c.conn.ExecContext(ctx,
		"INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, created_at, updated_at, changed_at) "+
			"SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? FROM nodes WHERE id = ?",
		e.id[:], parent[:], value, mac, now, now, now, m.ID[:]); err != nil {
		return err
	}
	if e.version != nil {
		if _, err := c.conn.ExecContext(ctx,
			"INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) "+
				"SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
			e.version[:], e.id[:], now, m.Head[:]); err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET head_version_id = ? WHERE id = ?",
			e.version[:], e.id[:]); err != nil {
			return err
		}
	}
	// after the version: a read-only file takes none
	if !m.IsWritable {
		if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET is_writable = 0 WHERE id = ?", e.id[:]); err != nil {
			return err
		}
	}
	if _, err := c.conn.ExecContext(ctx,
		"INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties WHERE node_id = ?",
		e.id[:], m.ID[:]); err != nil {
		return err
	}
	for _, q := range e.previews {
		if err := c.insertPreview(ctx, e.id, q.MaxPx, q.MediaType, q.Image, q.Sealed, now); err != nil {
			return err
		}
	}
	return nil
}

// planHeight is how many levels a copy plan has below its first node: only
// what is copied counts, soft-deleted nodes below stay behind.
func planHeight(plan []copied) int {
	level := map[ID]int{plan[0].node.ID: 0}
	h := 0
	for _, e := range plan[1:] {
		l := level[*e.node.Parent] + 1
		level[e.node.ID] = l
		h = max(h, l)
	}
	return h
}

// copyPlan returns what a copy of id copies: the node and everything below it
// that is not soft-deleted, a folder before what is inside it, children by ID.
// It walks without recursion, so a tree of any depth fits, and a node it
// reaches twice is a cycle in a damaged file: ErrCorrupt.
func (c *Container) copyPlan(ctx context.Context, id ID) ([]Node, error) {
	var plan []Node
	seen := map[ID]bool{}
	todo := []ID{id}
	for len(todo) > 0 {
		next := todo[len(todo)-1]
		todo = todo[:len(todo)-1]
		if seen[next] {
			return nil, fail(CodeCorrupt, "node %s is inside itself", next)
		}
		seen[next] = true
		n, err := c.existing(ctx, next)
		if err != nil {
			return nil, err
		}
		plan = append(plan, n)
		children, err := c.selectIDs(ctx, "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id",
			next[:])
		if err != nil {
			return nil, err
		}
		// the first child on top: the plan lists children by ID
		for i := len(children) - 1; i >= 0; i-- {
			todo = append(todo, children[i])
		}
	}
	return plan, nil
}

// checkFresh checks new IDs: ErrIDTaken if one is in use or two are the same,
// ErrHardDeleted if one belonged to a purged node or version.
func (c *Container) checkFresh(ctx context.Context, fresh []ID) error {
	seen := map[ID]bool{}
	for _, id := range fresh {
		if seen[id] {
			return fail(CodeIDTaken, "ID %s is used twice", id)
		}
		seen[id] = true
	}
	for _, id := range fresh {
		used, err := c.idUsed(ctx, id)
		if err != nil || used {
			return or(err, fail(CodeIDTaken, "ID %s is in use", id))
		}
	}
	for _, id := range fresh {
		buried, err := c.idBuried(ctx, id)
		if err != nil || buried {
			return or(err, fail(CodeHardDeleted, "ID %s belonged to a purged node or version", id))
		}
	}
	return nil
}
