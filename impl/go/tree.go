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
func (c *Container) Node(ctx context.Context, id ID) (n Node, err error) {
	// in a transaction: the check for a stale key and the opening of a
	// sealed name see the same wrappings
	err = c.view(ctx, func() error {
		n, err = c.existing(ctx, id)
		return err
	})
	return n, err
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
	return c.insertNew(ctx, func(id ID, now int64) error {
		p, err := c.checkCreate(ctx, id, kind, parent, name, o.sealed, now)
		if err != nil {
			return err
		}
		return c.applyCreate(ctx, p)
	})
}

// createPlan is a checked CreateFolder or CreateFile.
type createPlan struct {
	id, parent ID
	kind       Kind
	name       string
	sealed     bool
	now        int64
}

// checkCreate runs the checks of CreateFolder and CreateFile with the new
// node's ID. Order: SPECIFICATION 3.3, create_folder and create_file.
func (c *Container) checkCreate(ctx context.Context, id ID, kind Kind, parent ID, name string, sealed bool,
	now int64) (createPlan, error) {
	p := createPlan{id: id, parent: parent, kind: kind, name: name, sealed: sealed, now: now}
	if err := c.checkNewID(ctx, id); err != nil { // ID_TAKEN, HARD_DELETED
		return p, err
	}
	if err := checkName(name); err != nil { // INVALID_NAME
		return p, err
	}
	folder, err := c.existing(ctx, parent) // NOT_FOUND
	if err != nil {
		return p, err
	}
	if err := ensure(!folder.IsFile(), CodeNotAFolder, "node %s is a file", parent); err != nil {
		return p, err
	}
	if err := refuse(CodeInTrash, "the parent is in the trash")(c.inTrash(ctx, parent)); err != nil {
		return p, err
	}
	if err := c.keyForName(ctx, sealed, parent, sealed, id); err != nil { // NOT_ENCRYPTED, LOCKED
		return p, err
	}
	if err := refuse(CodeNameTaken, "the name exists in %s", parent)(c.nameTaken(ctx, parent, &name, c.nameMac(name), id)); err != nil {
		return p, err
	}
	if err := c.checkDepth(ctx, parent, nil); err != nil { // NESTED_TOO_DEEP
		return p, err
	}
	return p, nil
}

// applyCreate makes the node of a checked create.
func (c *Container) applyCreate(ctx context.Context, p createPlan) error {
	value, nameMac, err := c.storedName(p.id, p.name, p.sealed)
	if err != nil {
		return err
	}
	_, err = c.conn.ExecContext(ctx,
		"INSERT INTO nodes (id, parent_id, type, name, name_mac, created_at, updated_at, changed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
		p.id[:], p.parent[:], string(p.kind), value, nameMac, p.now, p.now, p.now)
	return err
}

// nodeChange is a checked change of one node's columns: assignments with
// their arguments; none if the operation changes nothing.
type nodeChange struct {
	id          ID
	assignments string
	args        []any
}

// applyNodeChange makes a checked change of one node, which counts it.
func (c *Container) applyNodeChange(ctx context.Context, p nodeChange) error {
	if p.assignments == "" {
		return nil
	}
	return c.modify(ctx, p.id, p.assignments, p.args...)
}

// renamePlan is a checked Rename, MoveAs or RestoreAs: the node, where it
// goes and its new name, sealed again if it is sealed.
type renamePlan struct {
	node    Node
	into    ID
	name    string
	columns string // the columns set besides the name and changed_at, e.g. "parent_id = ?, "
	args    []any  // their values
	now     int64
}

// applyRename stores a new name, sealed with a new nonce if the node's is
// sealed, with the other columns of the plan.
func (c *Container) applyRename(ctx context.Context, p renamePlan) error {
	value, nameMac, err := c.storedName(p.node.ID, p.name, p.node.NameSealed)
	if err != nil {
		return err
	}
	args := append(append([]any{}, p.args...), value, nameMac, p.now)
	return c.modify(ctx, p.node.ID, p.columns+"name = ?, name_mac = ?, changed_at = ?", args...)
}

// Rename renames a node. A soft-deleted node may take a name that is in use.
func (c *Container) Rename(ctx context.Context, id ID, name string) error {
	return c.change(ctx, func(now int64) error {
		p, same, err := c.checkRename(ctx, id, name, now)
		if err != nil || same {
			return err
		}
		return c.applyRename(ctx, p)
	})
}

// checkRename runs the checks of Rename; same is true if the name stays.
// Order: SPECIFICATION 3.3, rename.
func (c *Container) checkRename(ctx context.Context, id ID, name string, now int64) (p renamePlan, same bool, err error) {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return p, false, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root has no name"); err != nil {
		return p, false, err
	}
	if err := checkName(name); err != nil { // INVALID_NAME
		return p, false, err
	}
	// a sealed name is sealed again
	if n.NameSealed || !n.IsDeleted() {
		if err := c.keyForName(ctx, n.NameSealed, *n.Parent, n.NameSealed, id); err != nil { // NOT_ENCRYPTED, LOCKED
			return p, false, err
		}
	}
	if !n.IsDeleted() {
		if err := refuse(CodeNameTaken, "the name exists in %s", *n.Parent)(c.nameTaken(ctx, *n.Parent, &name, c.nameMac(name), id)); err != nil {
			return p, false, err
		}
	}
	return renamePlan{node: n, into: *n.Parent, name: name, now: now}, n.Name == name, nil
}

// Move moves a node into the folder into, which must not be in the trash.
func (c *Container) Move(ctx context.Context, id, into ID) error {
	return c.change(ctx, func(now int64) error {
		p, err := c.checkMove(ctx, id, into, now)
		if err != nil {
			return err
		}
		return c.applyNodeChange(ctx, p)
	})
}

// checkMove runs the checks of Move. Order: SPECIFICATION 3.3, move.
func (c *Container) checkMove(ctx context.Context, id, into ID, now int64) (nodeChange, error) {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return nodeChange{}, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root cannot be moved"); err != nil {
		return nodeChange{}, err
	}
	folder, err := c.existing(ctx, into) // NOT_FOUND
	if err != nil {
		return nodeChange{}, err
	}
	if err := ensure(!folder.IsFile(), CodeNotAFolder, "node %s is a file", into); err != nil {
		return nodeChange{}, err
	}
	if err := refuse(CodeCycle, "a folder cannot move into itself")(c.isAncestorOrSelf(ctx, id, into)); err != nil {
		return nodeChange{}, err
	}
	if err := refuse(CodeInTrash, "the target folder is in the trash")(c.inTrash(ctx, into)); err != nil {
		return nodeChange{}, err
	}
	if !n.IsDeleted() {
		if err := c.keyForName(ctx, false, into, n.NameSealed, id); err != nil { // NOT_ENCRYPTED, LOCKED
			return nodeChange{}, err
		}
		plain, mac := c.ownName(n)
		if err := refuse(CodeNameTaken, "the name of %s exists in %s", id, into)(c.nameTaken(ctx, into, plain, mac, id)); err != nil {
			return nodeChange{}, err
		}
	}
	if err := c.checkDepth(ctx, into, &id); err != nil { // NESTED_TOO_DEEP
		return nodeChange{}, err
	}
	if *n.Parent == into {
		return nodeChange{}, nil
	}
	return nodeChange{id: id, assignments: "parent_id = ?, changed_at = ?", args: []any{into[:], now}}, nil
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
		p, err := c.checkMoveAs(ctx, id, into, name, now)
		if err != nil {
			return err
		}
		return c.applyMoveAs(ctx, p)
	})
}

// checkMoveAs runs the checks of MoveAs. Order: SPECIFICATION 3.3, move_as.
func (c *Container) checkMoveAs(ctx context.Context, id, into ID, name string, now int64) (renamePlan, error) {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return renamePlan{}, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root cannot be moved"); err != nil {
		return renamePlan{}, err
	}
	folder, err := c.existing(ctx, into) // NOT_FOUND
	if err != nil {
		return renamePlan{}, err
	}
	if err := ensure(!folder.IsFile(), CodeNotAFolder, "node %s is a file", into); err != nil {
		return renamePlan{}, err
	}
	if err := checkName(name); err != nil { // INVALID_NAME
		return renamePlan{}, err
	}
	if err := refuse(CodeCycle, "a folder cannot move into itself")(c.isAncestorOrSelf(ctx, id, into)); err != nil {
		return renamePlan{}, err
	}
	stays := *n.Parent == into
	if !stays {
		if err := refuse(CodeInTrash, "the target folder is in the trash")(c.inTrash(ctx, into)); err != nil {
			return renamePlan{}, err
		}
	}
	// a sealed name is sealed again
	if n.NameSealed || !n.IsDeleted() {
		if err := c.keyForName(ctx, n.NameSealed, into, n.NameSealed, id); err != nil { // NOT_ENCRYPTED, LOCKED
			return renamePlan{}, err
		}
	}
	if !n.IsDeleted() {
		if err := refuse(CodeNameTaken, "the name exists in %s", into)(c.nameTaken(ctx, into, &name, c.nameMac(name), id)); err != nil {
			return renamePlan{}, err
		}
	}
	if err := c.checkDepth(ctx, into, &id); err != nil { // NESTED_TOO_DEEP
		return renamePlan{}, err
	}
	return renamePlan{node: n, into: into, name: name, now: now}, nil
}

// applyMoveAs makes a checked MoveAs.
func (c *Container) applyMoveAs(ctx context.Context, p renamePlan) error {
	stays := *p.node.Parent == p.into
	switch {
	case p.node.Name == p.name && stays:
		return nil
	case p.node.Name == p.name:
		// the same name keeps its stored form: a sealed one is not sealed anew
		return c.modify(ctx, p.node.ID, "parent_id = ?, changed_at = ?", p.into[:], p.now)
	case !stays:
		// the trigger nodes_parent_update runs whenever parent_id is set, also
		// to the same folder, and refuses one in the trash: only when it moves
		p.columns, p.args = "parent_id = ?, ", []any{p.into[:]}
	}
	return c.applyRename(ctx, p)
}

// Delete moves a node to the trash; everything inside it goes with it. It
// returns ErrInTrash only if the node itself is soft-deleted already.
func (g Trash) Delete(ctx context.Context, id ID) error {
	c := g.c
	return c.change(ctx, func(now int64) error {
		p, err := c.checkDelete(ctx, id, now)
		if err != nil {
			return err
		}
		return c.applyNodeChange(ctx, p)
	})
}

// checkDelete runs the checks of Trash.Delete. Order: SPECIFICATION 3.3,
// soft_delete.
func (c *Container) checkDelete(ctx context.Context, id ID, now int64) (nodeChange, error) {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return nodeChange{}, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root cannot be deleted"); err != nil {
		return nodeChange{}, err
	}
	if err := ensure(!n.IsDeleted(), CodeInTrash, "already in the trash"); err != nil {
		return nodeChange{}, err
	}
	if err := refuse(CodeNotDeletable, "the node or something inside it is not deletable")(c.subtreeHasNonDeletable(ctx, id)); err != nil {
		return nodeChange{}, err
	}
	return nodeChange{id: id, assignments: "deleted_at = ?, changed_at = ?", args: []any{now, now}}, nil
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
		p, err := c.checkRestore(ctx, id, newName, now)
		if err != nil {
			return err
		}
		return c.applyRestore(ctx, p)
	})
}

// applyRestore takes a checked node out of the trash, under its new name if
// the plan has one (RestoreAs).
func (c *Container) applyRestore(ctx context.Context, p restorePlan) error {
	if !p.renamed {
		return c.modify(ctx, p.node.ID, "deleted_at = NULL, changed_at = ?", p.now)
	}
	return c.applyRename(ctx, p.renamePlan)
}

// restorePlan is a checked Restore, or RestoreAs (renamed).
type restorePlan struct {
	renamePlan
	renamed bool
}

// checkRestore runs the checks of Restore and RestoreAs (newName set).
// Order: SPECIFICATION 3.3, restore.
func (c *Container) checkRestore(ctx context.Context, id ID, newName *string, now int64) (restorePlan, error) {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return restorePlan{}, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root is never in the trash"); err != nil {
		return restorePlan{}, err
	}
	if err := ensure(n.IsDeleted(), CodeNotInTrash, "not soft-deleted"); err != nil {
		return restorePlan{}, err
	}
	// the stored name is valid; a sealed one reads as empty while locked
	if newName != nil {
		if err := checkName(*newName); err != nil { // INVALID_NAME
			return restorePlan{}, err
		}
	}
	// a new name of a sealed node is sealed
	if err := c.keyForName(ctx, newName != nil && n.NameSealed, *n.Parent, n.NameSealed, id); err != nil { // NOT_ENCRYPTED, LOCKED
		return restorePlan{}, err
	}
	plain, mac := c.ownName(n)
	if newName != nil {
		plain, mac = newName, c.nameMac(*newName)
	}
	if err := refuse(CodeNameTaken, "the name exists in %s", *n.Parent)(c.nameTaken(ctx, *n.Parent, plain, mac, id)); err != nil {
		return restorePlan{}, err
	}
	p := restorePlan{renamePlan{node: n, into: *n.Parent, columns: "deleted_at = NULL, ", now: now}, newName != nil}
	if newName != nil {
		p.name = *newName
	}
	return p, nil
}

// Purge deletes a node, everything inside it and all their versions for good.
// Their IDs are kept as tombstones and can never be used again.
func (g Trash) Purge(ctx context.Context, id ID) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		if err := c.checkPurge(ctx, id); err != nil {
			return err
		}
		_, err := c.conn.ExecContext(ctx, "DELETE FROM nodes WHERE id = ?", id[:])
		return err
	})
}

// checkPurge runs the checks of Trash.Purge. Order: SPECIFICATION 3.3,
// purge.
func (c *Container) checkPurge(ctx context.Context, id ID) error {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root cannot be deleted"); err != nil {
		return err
	}
	return refuse(CodeNotDeletable, "the node or something inside it is not deletable")(c.subtreeHasNonDeletable(ctx, id))
}

// SetDeletable protects a node against deletion, also through a folder above
// it, or lifts the protection.
func (c *Container) SetDeletable(ctx context.Context, id ID, deletable bool) error {
	return c.change(ctx, func(now int64) error {
		p, err := c.checkSetFlag(ctx, id, false, func(n Node) bool { return n.IsDeletable == deletable },
			"is_deletable = ?, changed_at = ?", deletable, now)
		if err != nil {
			return err
		}
		return c.applyNodeChange(ctx, p)
	})
}

// SetWritable makes a file's content read-only or writable again. Renaming
// and moving stay possible. Folders have no content: ErrNotAFile.
func (c *Container) SetWritable(ctx context.Context, id ID, writable bool) error {
	return c.change(ctx, func(now int64) error {
		p, err := c.checkSetFlag(ctx, id, true, func(n Node) bool { return n.IsWritable == writable },
			"is_writable = ?, changed_at = ?", writable, now)
		if err != nil {
			return err
		}
		return c.applyNodeChange(ctx, p)
	})
}

// checkSetFlag runs the checks of SetDeletable and SetWritable (fileOnly);
// the change sets assignments to args, unless unchanged says the flag has
// its value. Order: SPECIFICATION 3.3, set_deletable and set_writable.
func (c *Container) checkSetFlag(ctx context.Context, id ID, fileOnly bool, unchanged func(Node) bool,
	assignments string, args ...any) (nodeChange, error) {
	n, err := c.existing(ctx, id) // NOT_FOUND
	if err != nil {
		return nodeChange{}, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root has no flags"); err != nil {
		return nodeChange{}, err
	}
	if fileOnly {
		if err := ensure(n.IsFile(), CodeNotAFile, "node %s is not a file", n.ID); err != nil {
			return nodeChange{}, err
		}
	}
	if unchanged(n) {
		return nodeChange{}, nil
	}
	return nodeChange{id: id, assignments: assignments, args: args}, nil
}

// checkDepth is the check NESTED_TOO_DEEP: the node moved (nil for a new
// one) with everything below it would be at most maxDepth levels below the
// root inside into.
func (c *Container) checkDepth(ctx context.Context, into ID, moved *ID) error {
	d, err := c.depth(ctx, into)
	if err != nil {
		return err
	}
	h := 0
	if moved != nil {
		if h, err = c.height(ctx, *moved); err != nil {
			return err
		}
	}
	return ensure(d+1+h <= maxDepth, CodeNestedTooDeep, "more than %d levels deep", maxDepth)
}

// ---------------------------------------------------------------------------
// Helpers; the caller holds the lock.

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
	value, err = c.seal(c.random, sealContext("nodes.name", id[:]), []byte(name))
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
