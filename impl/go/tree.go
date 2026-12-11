package amqhora

import (
	"bytes"
	"context"
	"sort"
	"strings"
)

// ---------------------------------------------------------------------------
// Reading the tree

// Root returns the root folder.
func (c *Container) Root(ctx context.Context) (Node, error) { return c.Node(ctx, RootID) }

// Node returns the node with this ID, also if it is in the trash. It returns
// ErrNotFound for an unknown ID.
func (c *Container) Node(ctx context.Context, id ID) (Node, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.existing(ctx, id)
}

// Role returns a node's role: what it means to the app, such as
// "main-document" (the column nodes.role, which the format copies but does
// not interpret); found is false if it has none. It returns ErrNotFound for an
// unknown ID and ErrCorrupt for a role that is not UTF-8. Node does not carry
// the role, so that a damaged role never stops the node from being read.
func (c *Container) Role(ctx context.Context, id ID) (role string, found bool, err error) {
	err = c.view(ctx, func() error {
		if _, err := c.existing(ctx, id); err != nil {
			return err
		}
		var value any
		if err := c.conn.QueryRowContext(ctx, "SELECT role FROM nodes WHERE id = ?", id[:]).Scan(&value); err != nil {
			return err
		}
		switch v := value.(type) {
		case nil:
			return nil
		case string:
			role, found = v, true
			return storedText(v)
		default:
			return fail(CodeCorrupt, "the role of %s is not text", id)
		}
	})
	if err != nil {
		return "", false, err
	}
	return role, found, nil
}

// Children returns the nodes directly inside parent that are not soft-deleted,
// sorted by name (byte order; sealed names read as empty while locked). It
// returns ErrNotFound for an unknown parent.
func (c *Container) Children(ctx context.Context, parent ID) ([]Node, error) {
	return c.children(ctx, parent, " AND deleted_at IS NULL")
}

// AllChildren is Children including soft-deleted nodes.
func (c *Container) AllChildren(ctx context.Context, parent ID) ([]Node, error) {
	return c.children(ctx, parent, "")
}

func (c *Container) children(ctx context.Context, parent ID, filter string) (found []Node, err error) {
	err = c.view(ctx, func() error {
		found, err = c.sortedChildren(ctx, parent, filter)
		return err
	})
	return found, err
}

// sortedChildren is children inside a transaction the caller runs.
func (c *Container) sortedChildren(ctx context.Context, parent ID, filter string) ([]Node, error) {
	if _, err := c.existing(ctx, parent); err != nil {
		return nil, err
	}
	found, err := c.nodes(ctx, nodeSelect+" WHERE parent_id = ?"+filter, parent[:])
	if err != nil {
		return nil, err
	}
	sort.Slice(found, func(i, j int) bool {
		if found[i].Name != found[j].Name {
			return found[i].Name < found[j].Name
		}
		return bytes.Compare(found[i].ID[:], found[j].ID[:]) < 0
	})
	return found, nil
}

// Contains reports whether a node is soft-deleted itself or inside a
// soft-deleted folder. It returns ErrNotFound for an unknown ID.
func (g Trash) Contains(ctx context.Context, id ID) (trash bool, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		if _, err := c.existing(ctx, id); err != nil {
			return err
		}
		trash, err = c.inTrash(ctx, id)
		return err
	})
	return trash, err
}

// NodeAt returns the node at a "/"-separated path from the root, e.g.
// "Docs/readme.md". Only nodes outside the trash are found; the empty path is
// the root. It returns ErrNotFound if there is no such node, and ErrLocked if
// it could be one with a sealed name.
//
// Empty parts are skipped, so "/Docs//readme.md" is "Docs/readme.md".
func (c *Container) NodeAt(ctx context.Context, path string) (Node, error) {
	var current Node
	err := c.view(ctx, func() error {
		var err error
		if current, err = c.existing(ctx, RootID); err != nil {
			return err
		}
		for _, name := range strings.Split(path, "/") {
			if name == "" {
				continue
			}
			found, err := c.nodes(ctx, nodeSelect+" WHERE parent_id = ? AND deleted_at IS NULL AND "+
				"((typeof(name) = 'text' AND name = ?) OR name_mac = ?)", current.ID[:], name, c.nameMac(name))
			if err != nil {
				return err
			}
			if len(found) == 0 {
				if c.key == nil {
					sealed, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL "+
						"AND typeof(name) = 'blob')", current.ID[:])
					if err != nil || sealed {
						return or(err, fail(CodeLocked, "the container is locked"))
					}
				}
				return fail(CodeNotFound, "no node of that name in %s", current.ID)
			}
			current = found[0]
		}
		return nil
	})
	if err != nil {
		return Node{}, err
	}
	return current, nil
}

// PathOf returns the "/"-separated path of a node from the root, e.g.
// "Docs/readme.md"; empty for the root. It returns ErrNotFound for an unknown
// ID, ErrLocked for a path with a sealed name while locked, and ErrCorrupt
// for a damaged file in which the node is more than 255 levels deep.
func (c *Container) PathOf(ctx context.Context, id ID) (path string, err error) {
	err = c.view(ctx, func() error {
		var names []string
		for n, err := c.existing(ctx, id); ; n, err = c.existing(ctx, *n.Parent) {
			if err != nil {
				return err
			}
			if n.IsRoot() {
				break
			}
			// a chain of parents longer than the deepest a node may be is
			// damage, also one that loops
			if len(names) >= maxDepth || n.Parent == nil {
				return fail(CodeCorrupt, "node %s is more than %d levels deep", id, maxDepth)
			}
			if n.NameSealed && c.key == nil {
				return fail(CodeLocked, "the path has a sealed name")
			}
			names = append(names, n.Name)
		}
		for i, j := 0, len(names)-1; i < j; i, j = i+1, j-1 {
			names[i], names[j] = names[j], names[i]
		}
		path = strings.Join(names, "/")
		return nil
	})
	return path, err
}

// ---------------------------------------------------------------------------
// Changing the tree

// NodeOption sets how a node is created.
type NodeOption func(*nodeOptions)

type nodeOptions struct{ sealed bool }

// SealedName seals the new node's name, and every later one: it needs the
// container unlocked (ErrNotEncrypted without any key, ErrLocked).
func SealedName() NodeOption { return func(o *nodeOptions) { o.sealed = true } }

// CreateFolder creates a folder in parent and returns its ID.
func (c *Container) CreateFolder(ctx context.Context, parent ID, name string, opts ...NodeOption) (ID, error) {
	return c.create(ctx, KindFolder, parent, name, opts)
}

// CreateFile creates a file without content in parent and returns its ID;
// Write adds content.
func (c *Container) CreateFile(ctx context.Context, parent ID, name string, opts ...NodeOption) (ID, error) {
	return c.create(ctx, KindFile, parent, name, opts)
}

func (c *Container) create(ctx context.Context, kind Kind, parent ID, name string, opts []NodeOption) (ID, error) {
	var o nodeOptions
	for _, opt := range opts {
		opt(&o)
	}
	return c.insertNew(ctx, c.createBody(ctx, kind, parent, name, o.sealed))
}

// createBody is what create does with the new node's ID; the caller holds c.mu
// and runs the transaction.
func (c *Container) createBody(ctx context.Context, kind Kind, parent ID, name string, sealed bool) func(ID, int64) error {
	return func(id ID, now int64) error {
		if err := checkName(name); err != nil {
			return err
		}
		p, err := c.existing(ctx, parent)
		if err != nil {
			return err
		}
		if p.IsFile() {
			return fail(CodeNotAFolder, "node %s is a file", parent)
		}
		if t, err := c.inTrash(ctx, parent); err != nil || t {
			return or(err, fail(CodeInTrash, "the parent is in the trash"))
		}
		if err := c.keyForName(ctx, sealed, parent, sealed, id); err != nil {
			return err
		}
		if t, err := c.nameTaken(ctx, parent, &name, c.nameMac(name), id); err != nil || t {
			return or(err, fail(CodeNameTaken, "the name exists in %s", parent))
		}
		if d, err := c.depth(ctx, parent); err != nil || d+1 > maxDepth {
			return or(err, fail(CodeNestedTooDeep, "more than %d levels deep", maxDepth))
		}
		value, nameMac, err := c.storedName(id, name, sealed)
		if err != nil {
			return err
		}
		_, err = c.conn.ExecContext(ctx,
			"INSERT INTO nodes (id, parent_id, type, name, name_mac, created_at, updated_at, changed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
			id[:], parent[:], string(kind), value, nameMac, now, now, now)
		return err
	}
}

// Rename renames a node. A soft-deleted node may take a name that is in use.
func (c *Container) Rename(ctx context.Context, id ID, name string) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root has no name")
		}
		if err := checkName(name); err != nil {
			return err
		}
		// a sealed name is sealed again
		if n.NameSealed || !n.IsDeleted() {
			if err := c.keyForName(ctx, n.NameSealed, *n.Parent, n.NameSealed, id); err != nil {
				return err
			}
		}
		if !n.IsDeleted() {
			if t, err := c.nameTaken(ctx, *n.Parent, &name, c.nameMac(name), id); err != nil || t {
				return or(err, fail(CodeNameTaken, "the name exists in %s", *n.Parent))
			}
		}
		if n.Name == name {
			return nil
		}
		value, nameMac, err := c.storedName(id, name, n.NameSealed)
		if err != nil {
			return err
		}
		return c.modify(ctx, id, "name = ?, name_mac = ?, changed_at = ?", value, nameMac, now)
	})
}

// Move moves a node into the folder into, which must not be in the trash.
func (c *Container) Move(ctx context.Context, id, into ID) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root cannot be moved")
		}
		p, err := c.existing(ctx, into)
		if err != nil {
			return err
		}
		if p.IsFile() {
			return fail(CodeNotAFolder, "node %s is a file", into)
		}
		if t, err := c.isAncestorOrSelf(ctx, id, into); err != nil || t {
			return or(err, fail(CodeCycle, "a folder cannot move into itself"))
		}
		if t, err := c.inTrash(ctx, into); err != nil || t {
			return or(err, fail(CodeInTrash, "the target folder is in the trash"))
		}
		if !n.IsDeleted() {
			if err := c.keyForName(ctx, false, into, n.NameSealed, id); err != nil {
				return err
			}
			plain, mac := c.ownName(n)
			if t, err := c.nameTaken(ctx, into, plain, mac, id); err != nil || t {
				return or(err, fail(CodeNameTaken, "the name of %s exists in %s", id, into))
			}
		}
		d, err := c.depth(ctx, into)
		if err != nil {
			return err
		}
		if h, err := c.height(ctx, id); err != nil || d+1+h > maxDepth {
			return or(err, fail(CodeNestedTooDeep, "the moved nodes would be more than %d levels deep", maxDepth))
		}
		if *n.Parent == into {
			return nil
		}
		return c.modify(ctx, id, "parent_id = ?, changed_at = ?", into[:], now)
	})
}

// MoveAs moves a node into the folder into under a new name, in one change:
// one ChangedAt and one ChangeCount. It checks what Move checks, with the
// name checks of Rename after the folder's lookup; ErrNameTaken is about the
// new name in into. Staying in the same folder is a Rename, which a folder in
// the trash allows; keeping the name is a Move, except that a sealed name
// needs the container unlocked (its new name is sealed again). Moving to the
// same folder under the same name changes nothing.
func (c *Container) MoveAs(ctx context.Context, id, into ID, name string) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root cannot be moved")
		}
		p, err := c.existing(ctx, into)
		if err != nil {
			return err
		}
		if p.IsFile() {
			return fail(CodeNotAFolder, "node %s is a file", into)
		}
		if err := checkName(name); err != nil {
			return err
		}
		if t, err := c.isAncestorOrSelf(ctx, id, into); err != nil || t {
			return or(err, fail(CodeCycle, "a folder cannot move into itself"))
		}
		stays := *n.Parent == into
		if !stays {
			if t, err := c.inTrash(ctx, into); err != nil || t {
				return or(err, fail(CodeInTrash, "the target folder is in the trash"))
			}
		}
		// a sealed name is sealed again
		if n.NameSealed || !n.IsDeleted() {
			if err := c.keyForName(ctx, n.NameSealed, into, n.NameSealed, id); err != nil {
				return err
			}
		}
		if !n.IsDeleted() {
			if t, err := c.nameTaken(ctx, into, &name, c.nameMac(name), id); err != nil || t {
				return or(err, fail(CodeNameTaken, "the name exists in %s", into))
			}
		}
		d, err := c.depth(ctx, into)
		if err != nil {
			return err
		}
		if h, err := c.height(ctx, id); err != nil || d+1+h > maxDepth {
			return or(err, fail(CodeNestedTooDeep, "the moved nodes would be more than %d levels deep", maxDepth))
		}
		if stays && n.Name == name {
			return nil
		}
		// the same name keeps its stored form: a sealed one is not sealed anew
		if n.Name == name {
			return c.modify(ctx, id, "parent_id = ?, changed_at = ?", into[:], now)
		}
		value, nameMac, err := c.storedName(id, name, n.NameSealed)
		if err != nil {
			return err
		}
		// the trigger nodes_parent_update runs whenever parent_id is set, also
		// to the same folder, and refuses one in the trash
		if stays {
			return c.modify(ctx, id, "name = ?, name_mac = ?, changed_at = ?", value, nameMac, now)
		}
		return c.modify(ctx, id, "parent_id = ?, name = ?, name_mac = ?, changed_at = ?", into[:], value, nameMac, now)
	})
}

// Delete moves a node to the trash; everything inside it goes with it. It
// returns ErrInTrash only if the node itself is soft-deleted already.
func (g Trash) Delete(ctx context.Context, id ID) error {
	c := g.c
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root cannot be deleted")
		}
		if n.IsDeleted() {
			return fail(CodeInTrash, "already in the trash")
		}
		if t, err := c.subtreeHasNonDeletable(ctx, id); err != nil || t {
			return or(err, fail(CodeNotDeletable, "the node or something inside it is not deletable"))
		}
		return c.modify(ctx, id, "deleted_at = ?, changed_at = ?", now, now)
	})
}

// Restore undoes a soft delete under the node's old name. It returns
// ErrNotInTrash unless the node itself is soft-deleted.
func (g Trash) Restore(ctx context.Context, id ID) error {
	c := g.c
	return c.restore(ctx, id, nil)
}

// RestoreAs is Restore under a new name.
func (g Trash) RestoreAs(ctx context.Context, id ID, name string) error {
	c := g.c
	return c.restore(ctx, id, &name)
}

func (c *Container) restore(ctx context.Context, id ID, newName *string) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root is never in the trash")
		}
		if !n.IsDeleted() {
			return fail(CodeNotInTrash, "not soft-deleted")
		}
		// the stored name is valid; a sealed one reads as empty while locked
		if newName != nil {
			if err := checkName(*newName); err != nil {
				return err
			}
		}
		// a new name of a sealed node is sealed
		if err := c.keyForName(ctx, newName != nil && n.NameSealed, *n.Parent, n.NameSealed, id); err != nil {
			return err
		}
		plain, mac := c.ownName(n)
		if newName != nil {
			plain, mac = newName, c.nameMac(*newName)
		}
		if t, err := c.nameTaken(ctx, *n.Parent, plain, mac, id); err != nil || t {
			return or(err, fail(CodeNameTaken, "the name exists in %s", *n.Parent))
		}
		if newName == nil {
			return c.modify(ctx, id, "deleted_at = NULL, changed_at = ?", now)
		}
		value, nameMac, err := c.storedName(id, *newName, n.NameSealed)
		if err != nil {
			return err
		}
		return c.modify(ctx, id, "name = ?, name_mac = ?, deleted_at = NULL, changed_at = ?", value, nameMac, now)
	})
}

// Purge deletes a node, everything inside it and all their versions for good.
// Their IDs are kept as tombstones and can never be used again.
func (g Trash) Purge(ctx context.Context, id ID) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root cannot be deleted")
		}
		if t, err := c.subtreeHasNonDeletable(ctx, id); err != nil || t {
			return or(err, fail(CodeNotDeletable, "the node or something inside it is not deletable"))
		}
		_, err = c.conn.ExecContext(ctx, "DELETE FROM nodes WHERE id = ?", id[:])
		return err
	})
}

// SetDeletable protects a node against deletion, also through a folder above
// it, or lifts the protection.
func (c *Container) SetDeletable(ctx context.Context, id ID, deletable bool) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root has no flags")
		}
		if n.IsDeletable == deletable {
			return nil
		}
		return c.modify(ctx, id, "is_deletable = ?, changed_at = ?", deletable, now)
	})
}

// SetWritable makes a file's content read-only or writable again. Renaming
// and moving stay possible. Folders have no content: ErrNotAFile.
func (c *Container) SetWritable(ctx context.Context, id ID, writable bool) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.existing(ctx, id)
		if err != nil {
			return err
		}
		if n.IsRoot() {
			return fail(CodeIsRoot, "the root has no flags")
		}
		if !n.IsFile() {
			return fail(CodeNotAFile, "node %s is not a file", n.ID)
		}
		if n.IsWritable == writable {
			return nil
		}
		return c.modify(ctx, id, "is_writable = ?, changed_at = ?", writable, now)
	})
}

// ---------------------------------------------------------------------------
// Helpers; the caller holds c.mu.

// modify changes columns of one node and counts the change.
func (c *Container) modify(ctx context.Context, id ID, assignments string, args ...any) error {
	_, err := c.conn.ExecContext(ctx,
		"UPDATE nodes SET "+assignments+", "+countChange+" WHERE id = ?", append(args, id[:])...)
	return err
}

func (c *Container) existing(ctx context.Context, id ID) (Node, error) {
	found, err := c.nodes(ctx, nodeSelect+" WHERE id = ?", id[:])
	if err != nil {
		return Node{}, err
	}
	if len(found) == 0 {
		return Node{}, fail(CodeNotFound, "no node %s", id)
	}
	return found[0], nil
}

// nameTaken reports whether a node in parent that is not soft-deleted, other
// than except, has the plain name or, sealed, the MAC. Either may be nil:
// while locked only sealed names compare, by their MACs.
func (c *Container) nameTaken(ctx context.Context, parent ID, plain *string, mac []byte, except ID) (bool, error) {
	var name any
	if plain != nil {
		name = *plain
	}
	return c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? "+
		"AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?))", parent[:], except[:], name, mac)
}

// ownName is what nameTaken compares for a node's current name.
func (c *Container) ownName(n Node) (*string, []byte) {
	if !n.NameSealed {
		return &n.Name, c.nameMac(n.Name)
	}
	if c.key == nil {
		return nil, n.nameMac
	}
	return &n.Name, n.nameMac
}

// keyForName requires the key to seal a name (seal), or to compare a name
// that is sealed (or not, sealed) with the names in parent: when one there,
// other than except and not soft-deleted, is of the other kind.
func (c *Container) keyForName(ctx context.Context, seal bool, parent ID, sealed bool, except ID) error {
	if !seal {
		mixed, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? "+
			"AND (typeof(name) = 'blob') <> ?)", parent[:], except[:], sealed)
		if err != nil || !mixed {
			return err
		}
	}
	return c.requireKey(ctx)
}

// storedName is the name and name_mac columns of a node's name.
func (c *Container) storedName(id ID, name string, sealed bool) (value, nameMac any, err error) {
	if !sealed {
		return name, nil, nil
	}
	value, err = c.seal(sealContext("nodes.name", id[:]), []byte(name))
	return value, c.nameMac(name), err
}

// isAncestorOrSelf reports whether id is target or one of its ancestors.
func (c *Container) isAncestorOrSelf(ctx context.Context, id, target ID) (bool, error) {
	return c.flag(ctx, `WITH RECURSIVE up(id) AS (
		  SELECT ?1
		  UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
		) SELECT EXISTS (SELECT 1 FROM up WHERE id = ?2)`, target[:], id[:])
}

// depth returns how many ancestors id has; it stops counting past maxDepth.
func (c *Container) depth(ctx context.Context, id ID) (int, error) {
	var d int
	err := c.conn.QueryRowContext(ctx, `WITH RECURSIVE up(id, depth) AS (
		  SELECT ?, 0
		  UNION ALL SELECT n.parent_id, up.depth + 1 FROM nodes n JOIN up ON n.id = up.id
		  WHERE n.parent_id IS NOT NULL AND up.depth <= ?
		) SELECT max(depth) FROM up`, id[:], maxDepth).Scan(&d)
	return d, err
}

// height returns how many levels the subtree of id reaches below it; it stops
// counting past maxDepth.
func (c *Container) height(ctx context.Context, id ID) (int, error) {
	var h int
	err := c.conn.QueryRowContext(ctx, `WITH RECURSIVE down(id, depth) AS (
		  SELECT ?, 0
		  UNION ALL SELECT n.id, down.depth + 1 FROM nodes n JOIN down ON n.parent_id = down.id
		  WHERE down.depth <= ?
		) SELECT max(depth) FROM down`, id[:], maxDepth).Scan(&h)
	return h, err
}

func (c *Container) inTrash(ctx context.Context, id ID) (bool, error) {
	return c.flag(ctx, `WITH RECURSIVE up(id) AS (
		  SELECT ?
		  UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
		) SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL)`, id[:])
}

func (c *Container) subtreeHasNonDeletable(ctx context.Context, id ID) (bool, error) {
	return c.flag(ctx, `WITH RECURSIVE down(id) AS (
		  SELECT ?`+childStep+`
		) SELECT EXISTS (SELECT 1 FROM down JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0)`, id[:])
}
