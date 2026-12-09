package amqhora

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

// Merging two copies of a container (README section 6,
// spec/Amqhora/Merge.lean): a pure computation of the merged state from the
// rows of both copies, then one transaction that writes only what differs.

// ConflictKind is what a merge fixed; String gives the name every
// implementation uses, e.g. "too_deep".
type ConflictKind int

const (
	// ConflictBranch: a file was changed in both copies. The head is one
	// copy's version; the other's stays a branch tip.
	ConflictBranch ConflictKind = iota + 1
	// ConflictRenamed: a node got a suffix such as " (2)".
	ConflictRenamed
	// ConflictCycle: a node moved to the root, as it closed a cycle.
	ConflictCycle
	// ConflictTooDeep: a node moved to the root, as it was too deep.
	ConflictTooDeep
	// ConflictOrphaned: a node moved to the root, as its folder is gone.
	ConflictOrphaned
	// ConflictRenumbered: a version got a new version string.
	ConflictRenumbered
	// ConflictRestored: a head came back from the trash.
	ConflictRestored
	// ConflictUnsigned: a signature no longer matched and was removed.
	ConflictUnsigned
)

var conflictNames = map[ConflictKind]string{
	ConflictBranch: "branch", ConflictRenamed: "renamed", ConflictCycle: "cycle", ConflictTooDeep: "too_deep",
	ConflictOrphaned: "orphaned", ConflictRenumbered: "renumbered", ConflictRestored: "restored", ConflictUnsigned: "unsigned",
}

func (k ConflictKind) String() string {
	if s, ok := conflictNames[k]; ok {
		return s
	}
	return "ConflictKind(" + strconv.Itoa(int(k)) + ")"
}

// Conflict is a conflict that Merge fixed: what happened, and to which node,
// version or signature.
type Conflict struct {
	Kind ConflictKind
	ID   ID // the node, version or signature
}

func (c Conflict) String() string { return c.Kind.String() + " " + c.ID.String() }

// Merge merges other, another copy of this container, into this one, in one
// transaction, and returns the conflicts it fixed, sorted by kind and ID.
// other does not change. The result does not depend on which copy merges
// which: a.Merge(b) leaves a as b.Merge(a) leaves b, and merging again changes
// nothing. Only what differs is written.
//
// It returns ErrOtherContainer for a copy of another container, ErrWrongKey
// if the copies have different data keys, and ErrLocked if either has keys
// but neither is unlocked. Afterwards this container is unlocked if either
// was: it takes the other's key if needed.
func (c *Container) Merge(ctx context.Context, other *Container) ([]Conflict, error) {
	if other == c {
		return nil, nil
	}
	// a fixed order, so that a.Merge(b) and b.Merge(a) at once cannot deadlock
	first, second := c, other
	if other.serial < c.serial {
		first, second = other, c
	}
	first.mu.Lock()
	defer first.mu.Unlock()
	second.mu.Lock()
	defer second.mu.Unlock()

	before := c.key
	var conflicts []Conflict
	err := c.transaction(ctx, true, func() error {
		if c.info.ContainerID != other.info.ContainerID {
			return fail(CodeOtherContainer, "the copies belong to different containers")
		}
		mine, err := mergeKeyID(ctx, c)
		if err != nil {
			return err
		}
		theirs, err := mergeKeyID(ctx, other)
		if err != nil {
			return err
		}
		if mine != nil && theirs != nil && !bytes.Equal(mine, theirs) {
			return fail(CodeWrongKey, "the copies have different data keys")
		}
		key := c.key
		if key == nil {
			key = other.key
		}
		if (mine != nil || theirs != nil) && key == nil {
			return fail(CodeLocked, "both copies are locked")
		}
		if c.key == nil && key != nil {
			if c.key, err = newDataKey(key.id, bytes.Clone(key.key)); err != nil {
				return err
			}
		}
		a, err := loadMergeCopy(ctx, c)
		if err != nil {
			return err
		}
		own := other.key
		other.key = c.key // opens what is sealed in either copy
		var b *mergeCopy
		err = other.transaction(ctx, false, func() error {
			b, err = loadMergeCopy(ctx, other)
			return err
		})
		other.key = own
		if err != nil {
			return err
		}
		m := newMergeResult(a, b, c)
		m.run()
		conflicts = m.conflicts
		return c.applyMerge(ctx, m, a, b, other)
	})
	if err != nil {
		if c.key != before {
			if c.key != nil {
				c.key.wipe()
			}
			c.key = before
		}
		return nil, err
	}
	return conflicts, nil
}

func mergeKeyID(ctx context.Context, c *Container) ([]byte, error) {
	var id []byte
	err := c.conn.QueryRowContext(ctx, "SELECT key_id FROM encryption_keys LIMIT 1").Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return id, err
}

// ---------------------------------------------------------------------------
// One copy as a merge sees it

// mNode is one node, with what its stored row holds.
type mNode struct {
	id                  ID
	parent              *ID
	kind                string
	name                string // plain text, also where it is sealed
	sealed              bool
	head                *ID
	writable, deletable bool
	keep                *int64 // nil: keep every version
	changeCount         int64
	createdAt           int64
	updatedAt           int64
	changedAt           int64
	deletedAt           *int64

	storedName any // the stored row's name and name_mac
	storedMac  []byte
	role       any
}

// sameRow reports whether x, this node in the copy being merged into,
// already holds what n holds.
func (n *mNode) sameRow(x *mNode) bool {
	return sameID(x.parent, n.parent) && x.name == n.name && x.sealed == n.sealed && cmpValue(x.role, n.role) == 0 &&
		sameInt(x.keep, n.keep) && x.writable == n.writable && x.deletable == n.deletable &&
		x.changeCount == n.changeCount && x.createdAt == n.createdAt && x.updatedAt == n.updatedAt &&
		x.changedAt == n.changedAt && sameInt(x.deletedAt, n.deletedAt)
}

// mVersion is one version, with what its stored row holds.
type mVersion struct {
	id, node           ID
	parent             *ID
	version            string
	hash               string // hex
	size               int64
	mediaType          string
	comment, createdBy string // plain text
	rawComment         any    // as stored: text, sealed (BLOB) or NULL
	rawCreatedBy       any
	createdAt          int64
	deletedAt          *int64
	sealed             bool
}

func (v *mVersion) sameRow(x *mVersion) bool {
	return sameID(x.parent, v.parent) && x.version == v.version && x.hash == v.hash && sameInt(x.deletedAt, v.deletedAt) &&
		cmpValue(x.rawComment, v.rawComment) == 0 && cmpValue(x.rawCreatedBy, v.rawCreatedBy) == 0
}

func (v *mVersion) public() Version {
	p := Version{ID: v.id, File: v.node, Parent: v.parent, Label: v.version, Hash: v.hash, Size: v.size,
		MediaType: v.mediaType, Comment: v.comment, CreatedBy: v.createdBy, CreatedAt: millis(v.createdAt), Sealed: v.sealed}
	if v.deletedAt != nil {
		p.DeletedAt = millis(*v.deletedAt)
	}
	return p
}

// mTombstone is a hard-deleted node (node nil) or version.
type mTombstone struct {
	id      ID
	node    *ID
	version string
}

func (t mTombstone) same(u mTombstone) bool {
	return t.id == u.id && sameID(t.node, u.node) && t.version == u.version
}

type previewKey struct {
	node  ID
	maxPx int
}

type mPreview struct {
	node      ID
	maxPx     int
	mediaType string
	image     []byte // plain
	createdAt int64
	sealed    bool
	src       *mPreview // the stored row it came from
	rawData   []byte
	rawSealed bool
}

// mSignature is a signature; payload is nil if it is not UTF-8, so it matches
// nothing.
type mSignature struct {
	id         ID
	version    *ID
	payload    *string
	scope      string
	scheme     string
	signer     any
	publicKey  any
	rawPayload []byte
	signature  []byte
	createdAt  int64
}

type mKey struct {
	id, keyID, wrapped []byte
	kdf                string
	kdfParams, label   any
	createdAt          int64
}

type mBlob struct {
	size        int64
	compression any
	sealed      bool
}

type nodePropertyKey struct {
	node ID
	key  string
}

// mergeCopy is everything of one copy a merge needs, plain text where it is
// sealed.
type mergeCopy struct {
	nodes             map[ID]*mNode
	versions          map[ID]*mVersion
	nodeTombstones    map[ID]bool
	versionTombstones map[ID]mTombstone
	blobs             map[string]mBlob
	previews          map[previewKey]*mPreview
	signatures        map[ID]*mSignature
	properties        map[string]string
	nodeProperties    map[nodePropertyKey]any
	keys              map[ID]mKey
}

// loadMergeCopy reads c with c.key, inside a transaction the caller runs.
func loadMergeCopy(ctx context.Context, c *Container) (*mergeCopy, error) {
	m := &mergeCopy{nodes: map[ID]*mNode{}, versions: map[ID]*mVersion{}, nodeTombstones: map[ID]bool{},
		versionTombstones: map[ID]mTombstone{}, blobs: map[string]mBlob{}, previews: map[previewKey]*mPreview{},
		signatures: map[ID]*mSignature{}, properties: map[string]string{}, nodeProperties: map[nodePropertyKey]any{},
		keys: map[ID]mKey{}}
	for _, load := range []func(context.Context, *Container) error{
		m.loadNodes, m.loadVersions, m.loadTombstones, m.loadBlobs, m.loadPreviews, m.loadSignatures,
		m.loadProperties, m.loadNodeProperties, m.loadKeys,
	} {
		if err := load(ctx, c); err != nil {
			return nil, err
		}
	}
	return m, nil
}

// loadNodes reads the nodes, names opened.
func (m *mergeCopy) loadNodes(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT id, parent_id, type, name, name_mac, role, head_version_id, is_writable, is_deletable, "+
		"keep_copies, change_count, created_at, updated_at, changed_at, deleted_at FROM nodes", nil, func(rows *sql.Rows) error {
		var n mNode
		var id, parent, head []byte
		var keep, deleted sql.NullInt64
		if err := rows.Scan(&id, &parent, &n.kind, &n.storedName, &n.storedMac, &n.role, &head, &n.writable, &n.deletable,
			&keep, &n.changeCount, &n.createdAt, &n.updatedAt, &n.changedAt, &deleted); err != nil {
			return err
		}
		var err error
		if n.id, err = idFromBytes(id); err != nil {
			return err
		}
		if n.parent, err = optionalID(parent); err != nil {
			return err
		}
		if n.head, err = optionalID(head); err != nil {
			return err
		}
		if n.name, n.sealed, err = c.openText(sealContext("nodes.name", id), n.storedName); err != nil {
			return err
		}
		n.keep, n.deletedAt = nullInt(keep), nullInt(deleted)
		m.nodes[n.id] = &n
		return nil
	})
}

// loadVersions reads the versions with the size of their content, texts opened.
func (m *mergeCopy) loadVersions(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, v.media_type, v.comment, v.created_by, "+
		"v.created_at, v.deleted_at, b.size, b.encryption IS NOT NULL FROM versions v JOIN blobs b ON b.hash = v.blob_hash",
		nil, func(rows *sql.Rows) error {
			var v mVersion
			var id, node, parent, hash []byte
			var deleted sql.NullInt64
			if err := rows.Scan(&id, &node, &parent, &v.version, &hash, &v.mediaType, &v.rawComment, &v.rawCreatedBy,
				&v.createdAt, &deleted, &v.size, &v.sealed); err != nil {
				return err
			}
			var err error
			if v.id, err = idFromBytes(id); err != nil {
				return err
			}
			if v.node, err = idFromBytes(node); err != nil {
				return err
			}
			if v.parent, err = optionalID(parent); err != nil {
				return err
			}
			if v.comment, _, err = c.openText(sealContext("versions.comment", id), v.rawComment); err != nil {
				return err
			}
			if v.createdBy, _, err = c.openText(sealContext("versions.created_by", id), v.rawCreatedBy); err != nil {
				return err
			}
			v.hash, v.deletedAt = hex.EncodeToString(hash), nullInt(deleted)
			m.versions[v.id] = &v
			return nil
		})
}

// loadTombstones reads the tombstones of nodes and versions.
func (m *mergeCopy) loadTombstones(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT id, kind, node_id, version FROM tombstones", nil, func(rows *sql.Rows) error {
		var id, node []byte
		var kind string
		var version sql.NullString
		if err := rows.Scan(&id, &kind, &node, &version); err != nil {
			return err
		}
		t := mTombstone{version: version.String}
		var err error
		if t.id, err = idFromBytes(id); err != nil {
			return err
		}
		if kind == "node" {
			m.nodeTombstones[t.id] = true
			return nil
		}
		if t.node, err = optionalID(node); err != nil {
			return err
		}
		m.versionTombstones[t.id] = t
		return nil
	})
}

// loadBlobs reads the blobs, without their chunks.
func (m *mergeCopy) loadBlobs(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT hash, size, compression, encryption IS NOT NULL FROM blobs", nil, func(rows *sql.Rows) error {
		var hash []byte
		var b mBlob
		if err := rows.Scan(&hash, &b.size, &b.compression, &b.sealed); err != nil {
			return err
		}
		m.blobs[hex.EncodeToString(hash)] = b
		return nil
	})
}

// loadPreviews reads the previews, images opened.
func (m *mergeCopy) loadPreviews(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT node_id, max_px, media_type, encryption IS NOT NULL, data, created_at FROM previews", nil,
		func(rows *sql.Rows) error {
			p := &mPreview{}
			var node []byte
			if err := rows.Scan(&node, &p.maxPx, &p.mediaType, &p.rawSealed, &p.rawData, &p.createdAt); err != nil {
				return err
			}
			var err error
			if p.node, err = idFromBytes(node); err != nil {
				return err
			}
			p.sealed, p.image, p.src = p.rawSealed, p.rawData, p
			if p.sealed {
				if p.image, err = c.open(sealContext("previews.data", node, be32(p.maxPx)), p.rawData); err != nil {
					return err
				}
			}
			m.previews[previewKey{p.node, p.maxPx}] = p
			return nil
		})
}

// loadSignatures reads the signatures.
func (m *mergeCopy) loadSignatures(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT id, scope, version_id, scheme, signer, public_key, payload, signature, created_at FROM signatures",
		nil, func(rows *sql.Rows) error {
			g := &mSignature{}
			var id, version []byte
			if err := rows.Scan(&id, &g.scope, &version, &g.scheme, &g.signer, &g.publicKey, &g.rawPayload, &g.signature,
				&g.createdAt); err != nil {
				return err
			}
			var err error
			if g.id, err = idFromBytes(id); err != nil {
				return err
			}
			if g.version, err = optionalID(version); err != nil {
				return err
			}
			if utf8.Valid(g.rawPayload) { // otherwise it matches no version: the merge removes it (unsigned)
				p := string(g.rawPayload)
				g.payload = &p
			}
			m.signatures[g.id] = g
			return nil
		})
}

// loadProperties reads the app properties of the container.
func (m *mergeCopy) loadProperties(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT key, value FROM container_properties", nil, func(rows *sql.Rows) error {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			return err
		}
		m.properties[k] = v
		return nil
	})
}

// loadNodeProperties reads the app properties of nodes.
func (m *mergeCopy) loadNodeProperties(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT node_id, key, value FROM node_properties", nil, func(rows *sql.Rows) error {
		var node []byte
		var k nodePropertyKey
		var v any
		if err := rows.Scan(&node, &k.key, &v); err != nil {
			return err
		}
		var err error
		if k.node, err = idFromBytes(node); err != nil {
			return err
		}
		m.nodeProperties[k] = v
		return nil
	})
}

// loadKeys reads the key wrappings.
func (m *mergeCopy) loadKeys(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT id, key_id, kdf, kdf_params, wrapped_key, label, created_at FROM encryption_keys", nil,
		func(rows *sql.Rows) error {
			var k mKey
			if err := rows.Scan(&k.id, &k.keyID, &k.kdf, &k.kdfParams, &k.wrapped, &k.label, &k.createdAt); err != nil {
				return err
			}
			id, err := idFromBytes(k.id)
			if err != nil {
				return err
			}
			m.keys[id] = k
			return nil
		})
}

// ---------------------------------------------------------------------------
// The merged state

// mergeResult is the merged state and its conflicts, computed as merge in
// spec/Amqhora/Merge.lean does, in the steps of README section 6.
type mergeResult struct {
	a, b *mergeCopy
	c    *Container

	// sorted by ID, like every list the model builds
	nodes          map[ID]*mNode
	nodeOrder      []ID
	versions       map[ID]*mVersion
	versionOrder   []ID // may hold IDs pruning removed from versions
	tombstones     []mTombstone
	previews       []*mPreview
	signatures     map[ID]*mSignature
	signatureOrder []ID
	properties     map[string]string
	nodeProperties map[nodePropertyKey]any
	conflicts      []Conflict

	droppedBlobs map[string]bool // content no merged version uses

	byFile map[ID][]*mVersion // the versions of each file, from step 6 on

	// step 2: hard-deleted nodes, and versions with their strings
	deadNodes    map[ID]bool
	deadVersions map[ID]mTombstone

	// the version tombstones of the merged copy, from step 5 on, and their
	// version strings by file
	versionTombstones []mTombstone
	buried            map[ID]map[string]bool

	// every signature of either copy (step 5), sorted, and by version
	allSignatures     map[ID]*mSignature
	allSignatureOrder []ID
	signaturesOf      map[ID][]*mSignature
}

func newMergeResult(a, b *mergeCopy, c *Container) *mergeResult {
	return &mergeResult{a: a, b: b, c: c, nodes: map[ID]*mNode{}, versions: map[ID]*mVersion{},
		signatures: map[ID]*mSignature{}, properties: map[string]string{}, nodeProperties: map[nodePropertyKey]any{},
		droppedBlobs: map[string]bool{}, byFile: map[ID][]*mVersion{}, deadNodes: map[ID]bool{},
		deadVersions: map[ID]mTombstone{}, buried: map[ID]map[string]bool{}, allSignatures: map[ID]*mSignature{},
		signaturesOf: map[ID][]*mSignature{}}
}

func (m *mergeResult) run() {
	m.mergeTombstones()
	m.mergeNodes()
	m.fixTree()
	m.mergeVersions()
	m.fixVersionStrings()
	m.chooseHeads()
	m.prune()
	m.mergePreviews()
	m.mergeSignatures()
	m.mergeProperties()
	m.dropUnusedContent()
	for _, id := range sortedIDs(m.deadNodes) {
		m.tombstones = append(m.tombstones, mTombstone{id: id})
	}
	m.tombstones = append(m.tombstones, m.versionTombstones...)
	slices.SortStableFunc(m.conflicts, func(x, y Conflict) int {
		if x.Kind != y.Kind {
			return strings.Compare(x.Kind.String(), y.Kind.String())
		}
		return cmpID(x.ID, y.ID)
	})
}

func (m *mergeResult) conflict(kind ConflictKind, id ID) {
	m.conflicts = append(m.conflicts, Conflict{kind, id})
}

func (m *mergeResult) bury(t mTombstone) {
	m.versionTombstones = append(m.versionTombstones, t)
	set := m.buried[*t.node]
	if set == nil {
		set = map[string]bool{}
		m.buried[*t.node] = set
	}
	set[t.version] = true
}

// mergeTombstones is step 2: the union of the tombstones; of two strings for
// one version, the later.
func (m *mergeResult) mergeTombstones() {
	for id := range m.a.nodeTombstones {
		m.deadNodes[id] = true
	}
	for id := range m.b.nodeTombstones {
		m.deadNodes[id] = true
	}
	for _, id := range sortedIDs(m.a.versionTombstones, m.b.versionTombstones) {
		x, inA := m.a.versionTombstones[id]
		y, inB := m.b.versionTombstones[id]
		switch {
		case !inA:
			m.deadVersions[id] = y
		case !inB:
			m.deadVersions[id] = x
		case laterString(x.version, y.version) == x.version:
			m.deadVersions[id] = x
		default:
			m.deadVersions[id] = y
		}
	}
}

// mergeNodes is step 3: the union of the nodes; of two rows, the one changed
// later.
func (m *mergeResult) mergeNodes() {
	for _, id := range sortedIDs(m.a.nodes, m.b.nodes) {
		if m.deadNodes[id] {
			continue
		}
		x, y := m.a.nodes[id], m.b.nodes[id]
		var n *mNode
		switch {
		case x == nil:
			n = clone(y)
		case y == nil:
			n = clone(x)
		default:
			n = pickNode(x, y)
		}
		n.head = nil
		m.nodes[id] = n
		m.nodeOrder = append(m.nodeOrder, id)
	}
}

// modify counts a change a merge makes to a node as one.
func (m *mergeResult) modify(n *mNode) *mNode {
	n.changeCount++
	return n
}

func (m *mergeResult) ancestors(id ID) []ID {
	var out []ID
	p := m.nodes[id].parent
	for fuel := len(m.nodes); fuel > 0 && p != nil; fuel-- {
		out = append(out, *p)
		n := m.nodes[*p]
		if n == nil {
			break
		}
		p = n.parent
	}
	return out
}

func (m *mergeResult) changedLast(ids []ID) ID {
	best := ids[0]
	for _, y := range ids[1:] {
		if later(m.nodes[y].changedAt, y, m.nodes[best].changedAt, best) {
			best = y
		}
	}
	return best
}

type nameKey struct {
	parent    ID
	hasParent bool
	name      string
}

func nameKeyOf(parent *ID, name string) nameKey {
	if parent == nil {
		return nameKey{name: name}
	}
	return nameKey{*parent, true, name}
}

// fixTree is step 4: orphans, cycles and nodes too deep go to the root;
// clashing names get suffixes.
func (m *mergeResult) fixTree() {
	root := RootID
	for _, id := range m.nodeOrder {
		n := m.nodes[id]
		if n.kind != string(KindRoot) && n.parent != nil && m.nodes[*n.parent] == nil {
			m.modify(n).parent = &root
			m.conflict(ConflictOrphaned, id)
		}
	}
	for fuel := len(m.nodes) + 1; fuel > 0; fuel-- {
		var found *ID
		var up []ID
		for _, id := range m.nodeOrder {
			if a := m.ancestors(id); slices.Contains(a, id) {
				found, up = &id, a
				break
			}
		}
		if found == nil {
			break
		}
		cycle := []ID{*found}
		for _, i := range up {
			if i == *found {
				break
			}
			cycle = append(cycle, i)
		}
		mover := m.changedLast(cycle)
		m.modify(m.nodes[mover]).parent = &root
		m.conflict(ConflictCycle, mover)
	}
	for fuel := len(m.nodes) + 1; fuel > 0; fuel-- {
		var path []ID
		found := false
		for _, id := range m.nodeOrder {
			if a := m.ancestors(id); len(a) > maxDepth {
				found = true
				for _, i := range append([]ID{id}, a...) {
					if len(m.ancestors(i)) >= 2 {
						path = append(path, i)
					}
				}
				break
			}
		}
		if !found || len(path) == 0 {
			break
		}
		mover := m.changedLast(path)
		m.modify(m.nodes[mover]).parent = &root
		m.conflict(ConflictTooDeep, mover)
	}
	var byChange []ID
	named := map[nameKey]map[ID]bool{}
	for _, id := range m.nodeOrder {
		n := m.nodes[id]
		if n.deletedAt != nil {
			continue
		}
		if n.kind != string(KindRoot) {
			byChange = append(byChange, id)
		}
		k := nameKeyOf(n.parent, n.name)
		if named[k] == nil {
			named[k] = map[ID]bool{}
		}
		named[k][id] = true
	}
	slices.SortStableFunc(byChange, func(x, y ID) int {
		return compareKeys(m.nodes[x].changedAt, x, m.nodes[y].changedAt, y)
	})
	taken := func(k nameKey, except ID) bool {
		for i := range named[k] {
			if i != except {
				return true
			}
		}
		return false
	}
	for _, id := range byChange {
		n := m.nodes[id]
		k := nameKeyOf(n.parent, n.name)
		clash := false
		for i := range named[k] {
			if i != id && later(n.changedAt, id, m.nodes[i].changedAt, i) {
				clash = true
				break
			}
		}
		if !clash {
			continue
		}
		s := 2
		for s < len(m.nodes)+4 && taken(nameKeyOf(n.parent, suffixed(n.name, s)), id) {
			s++
		}
		delete(named[k], id)
		m.modify(n).name = suffixed(n.name, s)
		k = nameKeyOf(n.parent, n.name)
		if named[k] == nil {
			named[k] = map[ID]bool{}
		}
		named[k][id] = true
		m.conflict(ConflictRenamed, id)
	}
}

func (m *mergeResult) payload(v *mVersion) string { return string(m.c.versionPayload(v.public())) }

// mergeVersions is step 5: the union of the versions, without those of
// hard-deleted files; parents follow what either copy pruned.
func (m *mergeResult) mergeVersions() {
	// Every row counts here, also both of a signature in both copies: which
	// one stays depends on the merged version.
	signatureIDs := sortedIDs(m.a.signatures, m.b.signatures)
	for _, id := range signatureIDs {
		for _, g := range []*mSignature{m.a.signatures[id], m.b.signatures[id]} {
			if g != nil && g.version != nil {
				m.signaturesOf[*g.version] = append(m.signaturesOf[*g.version], g)
			}
		}
	}
	covered := func(v *mVersion) bool {
		for _, g := range m.signaturesOf[v.id] {
			if g.payload != nil && *g.payload == m.payload(v) {
				return true
			}
		}
		return false
	}
	var rows []*mVersion
	for _, id := range sortedIDs(m.a.versions, m.b.versions) {
		x, y := m.a.versions[id], m.b.versions[id]
		var v *mVersion
		switch {
		case x == nil:
			v = clone(y)
		case y == nil:
			v = clone(x)
		default:
			v = pickVersion(x, y, covered)
		}
		if _, dead := m.deadVersions[id]; !dead {
			rows = append(rows, v)
		}
	}
	merged := map[ID]*mVersion{}
	for _, v := range rows {
		merged[v.id] = v
	}
	for _, id := range signatureIDs {
		g := m.a.signatures[id]
		if y := m.b.signatures[id]; g == nil {
			g = y
		} else if y != nil {
			g = m.pickSignature(g, y, merged)
		}
		m.allSignatures[id] = g
		m.allSignatureOrder = append(m.allSignatureOrder, id)
	}
	live := map[ID]int64{} // the kept versions with their creation times
	var kept []*mVersion
	for _, v := range rows {
		if m.nodes[v.node] != nil {
			kept = append(kept, v)
			live[v.id] = v.createdAt
		}
	}
	fuel := len(m.a.versions) + len(m.b.versions) + 1
	memo := map[ID]*ID{}
	for _, v := range kept {
		var best *ID
		for _, r := range []*mVersion{m.a.versions[v.id], m.b.versions[v.id]} {
			if r == nil {
				continue
			}
			if p := m.resolveParent(live, memo, fuel, r.parent); p != nil &&
				(best == nil || later(live[*p], *p, live[*best], *best)) {
				best = p
			}
		}
		v.parent = best
		m.versions[v.id] = v
		m.versionOrder = append(m.versionOrder, v.id)
	}
	for _, id := range sortedIDs(m.deadVersions) {
		m.bury(m.deadVersions[id])
	}
	for _, v := range rows {
		if m.nodes[v.node] == nil {
			node := v.node
			m.bury(mTombstone{id: v.id, node: &node, version: v.version})
		}
	}
}

// resolveParent returns the nearest of p and its ancestors in either copy
// that live has; of two, the later one.
func (m *mergeResult) resolveParent(live map[ID]int64, memo map[ID]*ID, fuel int, p *ID) *ID {
	if fuel == 0 || p == nil {
		return nil
	}
	if _, ok := live[*p]; ok {
		return p
	}
	if r, ok := memo[*p]; ok {
		return r
	}
	createdOf := func(i ID) int64 {
		if v := m.a.versions[i]; v != nil {
			return v.createdAt
		}
		if v := m.b.versions[i]; v != nil {
			return v.createdAt
		}
		return 0
	}
	var best *ID
	for _, r := range []*mVersion{m.a.versions[*p], m.b.versions[*p]} {
		if r == nil {
			continue
		}
		if q := m.resolveParent(live, memo, fuel-1, r.parent); q != nil &&
			(best == nil || later(createdOf(*q), *q, createdOf(*best), *best)) {
			best = q
		}
	}
	memo[*p] = best
	return best
}

// versionAncestors returns every version above p.
func (m *mergeResult) versionAncestors(p *ID) []ID {
	var out []ID
	for fuel := len(m.versions); fuel > 0 && p != nil; fuel-- {
		out = append(out, *p)
		v := m.versions[*p]
		if v == nil {
			break
		}
		p = v.parent
	}
	return out
}

// fixVersionStrings is step 6: a version whose string is taken, or that no
// longer descends from its parent's, gets a new one.
func (m *mergeResult) fixVersionStrings() {
	for _, id := range m.versionOrder {
		v := m.versions[id]
		m.byFile[v.node] = append(m.byFile[v.node], v)
	}
	// parents before their children (device clocks may disagree), then the earliest
	depth := map[ID]int{}
	var depthOf func(id ID, fuel int) int
	depthOf = func(id ID, fuel int) int {
		if d, ok := depth[id]; ok {
			return d
		}
		v := m.versions[id]
		d := 0
		if v.parent != nil {
			if m.versions[*v.parent] == nil || fuel == 0 {
				d = 1
			} else {
				d = depthOf(*v.parent, fuel-1) + 1
			}
		}
		d = min(d, len(m.versions))
		depth[id] = d
		return d
	}
	order := slices.Clone(m.versionOrder)
	for _, id := range order {
		depthOf(id, len(m.versions))
	}
	slices.SortStableFunc(order, func(x, y ID) int {
		if depth[x] != depth[y] {
			return depth[x] - depth[y]
		}
		return compareKeys(m.versions[x].createdAt, x, m.versions[y].createdAt, y)
	})
	for _, id := range order {
		v := m.versions[id]
		taken := m.buried[v.node][v.version]
		for _, w := range m.byFile[v.node] {
			if !taken && w.id != v.id && w.version == v.version && later(v.createdAt, v.id, w.createdAt, w.id) {
				taken = true
			}
		}
		var parentString *string
		if v.parent != nil {
			if p := m.versions[*v.parent]; p != nil {
				parentString = &p.version
			}
		}
		if !taken && descendsFrom(parentString, v.version) {
			continue
		}
		v.version = m.renumber(v)
		m.conflict(ConflictRenumbered, id)
	}
}

// renumber returns a new string for v by the branch rule: the parent's
// incremented if free and the parent has no other child, else the first free
// branch.
func (m *mergeResult) renumber(v *mVersion) string {
	used := map[string]bool{}
	hasChild := false
	var p *mVersion
	if v.parent != nil {
		p = m.versions[*v.parent]
	}
	for _, w := range m.byFile[v.node] {
		if w.id == v.id {
			continue
		}
		used[w.version] = true
		if p != nil && w.parent != nil && *w.parent == p.id {
			hasChild = true
		}
	}
	for s := range m.buried[v.node] {
		used[s] = true
	}
	if p == nil {
		for n := 1; n <= len(used)+1; n++ {
			if s := strconv.Itoa(n); !used[s] {
				return s
			}
		}
		return "1"
	}
	if inc := incrementLabel(p.version); !hasChild && !used[inc] {
		return inc
	}
	b := 1
	for b <= len(used) {
		prefix := p.version + "." + strconv.Itoa(b) + "."
		taken := false
		for u := range used {
			if strings.HasPrefix(u, prefix) {
				taken = true
				break
			}
		}
		if !taken {
			break
		}
		b++
	}
	return p.version + "." + strconv.Itoa(b) + ".1"
}

// chooseHeads is step 7: the head of the copy that changed the file later, if
// it is still there and not in the trash.
func (m *mergeResult) chooseHeads() {
	for _, id := range m.nodeOrder {
		n := m.nodes[id]
		if n.kind != string(KindFile) {
			continue
		}
		own := m.byFile[id]
		find := func(i ID) *mVersion {
			for _, v := range own {
				if v.id == i {
					return v
				}
			}
			return nil
		}
		alive := func(i ID) bool {
			v := find(i)
			return v != nil && v.deletedAt == nil
		}
		type candidate struct {
			updated, created int64
			head             ID
		}
		var heads []candidate
		for _, r := range []*mNode{m.a.nodes[id], m.b.nodes[id]} {
			if r != nil && r.head != nil && find(*r.head) != nil {
				heads = append(heads, candidate{r.updatedAt, m.versions[*r.head].createdAt, *r.head})
			}
		}
		slices.SortStableFunc(heads, func(x, y candidate) int {
			if x.updated != y.updated {
				return cmpInt(y.updated, x.updated)
			}
			return compareKeys(y.created, y.head, x.created, x.head)
		})
		latestOf := func(alive bool) *ID {
			var best *mVersion
			for _, v := range own {
				if alive && v.deletedAt != nil {
					continue
				}
				if best == nil || !later(best.createdAt, best.id, v.createdAt, v.id) {
					best = v
				}
			}
			if best == nil {
				return nil
			}
			return &best.id
		}
		var choice *ID
		for _, h := range heads {
			if alive(h.head) {
				choice = &h.head
				break
			}
		}
		if choice == nil {
			choice = latestOf(true)
		}
		if choice == nil && len(heads) > 0 {
			choice = &heads[0].head
		}
		if choice == nil {
			choice = latestOf(false)
		}
		if len(heads) == 2 && heads[0].head != heads[1].head {
			x, y := heads[0].head, heads[1].head
			if !slices.Contains(m.versionAncestors(m.versions[x].parent), y) &&
				!slices.Contains(m.versionAncestors(m.versions[y].parent), x) {
				m.conflict(ConflictBranch, id)
			}
		}
		n.head = choice
		if choice != nil && !alive(*choice) {
			m.versions[*choice].deletedAt = nil
			m.conflict(ConflictRestored, *choice)
		}
	}
}

// prune is step 8: pruning again, for every writable file.
func (m *mergeResult) prune() {
	signed := map[ID]bool{}
	for _, id := range m.allSignatureOrder {
		g := m.allSignatures[id]
		m.signatures[id] = g
		if g.version != nil {
			signed[*g.version] = true
		}
	}
	m.signatureOrder = slices.Clone(m.allSignatureOrder)
	for _, id := range m.nodeOrder {
		n := m.nodes[id]
		if n.kind == string(KindFile) && n.writable {
			m.removeVersions(id, m.pruned(n, signed), signed)
		}
	}
}

func (m *mergeResult) liveAncestors(p *ID) []ID {
	var out []ID
	for fuel := len(m.versions); fuel > 0 && p != nil; fuel-- {
		v := m.versions[*p]
		if v == nil {
			break
		}
		if v.deletedAt == nil {
			out = append(out, v.id)
		}
		p = v.parent
	}
	return out
}

// pruned returns the versions of n that pruning removes (State.pruned);
// signed versions stay.
func (m *mergeResult) pruned(n *mNode, signed map[ID]bool) []ID {
	if n.keep == nil {
		return nil
	}
	k := int(*n.keep)
	var live []*mVersion
	for _, v := range m.byFile[n.id] {
		if v.deletedAt == nil {
			live = append(live, v)
		}
	}
	below := map[ID]bool{}
	for _, w := range live {
		for _, i := range m.liveAncestors(w.parent) {
			below[i] = true
		}
	}
	kept := map[ID]bool{}
	for _, anchor := range live {
		if below[anchor.id] && (n.head == nil || *n.head != anchor.id) {
			continue
		}
		kept[anchor.id] = true
		up := m.liveAncestors(anchor.parent)
		for _, i := range up[:min(k, len(up))] {
			kept[i] = true
		}
	}
	var gone []ID
	for _, v := range live {
		if !kept[v.id] && !signed[v.id] {
			gone = append(gone, v.id)
		}
	}
	return gone
}

// removeVersions is State.removeVersions: tombstones, parents move up,
// signatures go.
func (m *mergeResult) removeVersions(file ID, gone []ID, signed map[ID]bool) {
	if len(gone) == 0 {
		return
	}
	own := m.byFile[file]
	out := map[ID]bool{}
	for _, id := range gone {
		out[id] = true
	}
	before := map[ID]*ID{}
	for _, v := range own {
		before[v.id] = v.parent
	}
	surviving := func(p *ID) *ID {
		for fuel := len(before); fuel > 0 && p != nil && out[*p]; fuel-- {
			p = before[*p]
		}
		return p
	}
	for _, id := range gone {
		v := m.versions[id]
		delete(m.versions, id)
		node := v.node
		m.bury(mTombstone{id: id, node: &node, version: v.version})
	}
	own = slices.DeleteFunc(own, func(v *mVersion) bool { return out[v.id] })
	m.byFile[file] = own
	for _, v := range own {
		v.parent = surviving(v.parent)
	}
	anySigned := false
	for _, id := range gone {
		anySigned = anySigned || signed[id]
	}
	if anySigned {
		for id, g := range m.signatures {
			if g.version != nil && out[*g.version] {
				delete(m.signatures, id)
			}
		}
	}
}

// mergePreviews is step 9, previews: of two, the newer, then the sealed one,
// then the larger image; previews of sealed content are sealed.
func (m *mergeResult) mergePreviews() {
	keys := map[previewKey]bool{}
	for k := range m.a.previews {
		keys[k] = true
	}
	for k := range m.b.previews {
		keys[k] = true
	}
	sorted := make([]previewKey, 0, len(keys))
	for k := range keys {
		sorted = append(sorted, k)
	}
	slices.SortFunc(sorted, func(x, y previewKey) int {
		if x.node != y.node {
			return cmpID(x.node, y.node)
		}
		return x.maxPx - y.maxPx
	})
	sealedNodes := map[ID]bool{}
	for _, v := range m.versions {
		if v.sealed {
			sealedNodes[v.node] = true
		}
	}
	for _, k := range sorted {
		x, y := m.a.previews[k], m.b.previews[k]
		var p *mPreview
		switch {
		case x == nil:
			p = y
		case y == nil:
			p = x
		default:
			p = pickPreview(x, y)
		}
		if m.nodes[p.node] == nil {
			continue
		}
		if sealedNodes[p.node] && !p.sealed {
			p = clone(p)
			p.sealed = true
		}
		m.previews = append(m.previews, p)
	}
}

// mergeSignatures is step 9, signatures: those of versions that are gone go
// too; those whose payload no longer matches are removed (unsigned).
func (m *mergeResult) mergeSignatures() {
	for _, id := range m.signatureOrder {
		g := m.signatures[id]
		if g == nil || g.version == nil {
			continue
		}
		v := m.versions[*g.version]
		if v == nil {
			delete(m.signatures, id)
		} else if g.payload == nil || m.payload(v) != *g.payload {
			delete(m.signatures, id)
			m.conflict(ConflictUnsigned, id)
		}
	}
}

// mergeProperties is step 9, app properties of the container and of every
// node that stays: the union; of two values, the larger.
func (m *mergeResult) mergeProperties() {
	for k, x := range m.a.properties {
		m.properties[k] = x
	}
	for k, y := range m.b.properties {
		if x, ok := m.properties[k]; !ok || x < y { // byte order is code point order
			m.properties[k] = y
		}
	}
	for k, x := range m.a.nodeProperties {
		if m.nodes[k.node] != nil {
			m.nodeProperties[k] = x
		}
	}
	for k, y := range m.b.nodeProperties {
		if m.nodes[k.node] == nil {
			continue
		}
		if x, ok := m.nodeProperties[k]; !ok || cmpValue(x, y) < 0 {
			m.nodeProperties[k] = y
		}
	}
}

// dropUnusedContent is step 9, content: only content a merged version uses
// stays, so plain content that one copy sealed goes, and merging again brings
// back nothing.
func (m *mergeResult) dropUnusedContent() {
	used := map[string]bool{}
	for _, v := range m.versions {
		used[v.hash] = true
	}
	for _, side := range []*mergeCopy{m.a, m.b} {
		for hash := range side.blobs {
			if !used[hash] {
				m.droppedBlobs[hash] = true
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Writing the merged state

// mergeGuards are the triggers that do not hold halfway through a merge (a
// new file in a folder in the trash, a version for a read-only file); they
// come back, unchanged, before the transaction ends.
var mergeGuards = []string{
	"nodes_parent_insert", "nodes_parent_update", "versions_insert_check", "versions_immutable",
	"versions_soft_delete", "nodes_head_check", "nodes_soft_delete", "nodes_hard_delete",
}

// applyMerge writes m over this copy (a), only what differs; new content
// comes from other (b).
func (c *Container) applyMerge(ctx context.Context, m *mergeResult, a, b *mergeCopy, other *Container) error {
	var saved []string
	names := make([]any, len(mergeGuards))
	for i, g := range mergeGuards {
		names[i] = g
	}
	placeholders := strings.TrimSuffix(strings.Repeat("?, ", len(mergeGuards)), ", ")
	err := c.eachRow(ctx, "SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND name IN ("+placeholders+")",
		names, func(rows *sql.Rows) error {
			var s string
			err := rows.Scan(&s)
			saved = append(saved, s)
			return err
		})
	if err != nil {
		return err
	}
	// the schema check on open makes sure every guard is there
	if len(saved) != len(mergeGuards) {
		return fail(CodeCorrupt, "%d of the %d triggers a merge suspends are missing", len(mergeGuards)-len(saved), len(mergeGuards))
	}
	for _, g := range mergeGuards {
		if _, err := c.conn.ExecContext(ctx, "DROP TRIGGER IF EXISTS "+g); err != nil {
			return err
		}
	}
	steps := []func() error{
		func() error { return c.mergeContent(ctx, m, a, b, other) }, // first: versions refer to it
		func() error { return c.mergeNodeRows(ctx, m, a) },
		func() error { return c.mergeNodeProperties(ctx, m, a) },
		func() error { return c.mergeVersionRows(ctx, m, a) },
		func() error {
			for hash := range m.droppedBlobs {
				if _, mine := a.blobs[hash]; !mine {
					continue
				}
				if _, err := c.conn.ExecContext(ctx, "DELETE FROM blobs WHERE hash = ?", hashBytes(hash)); err != nil {
					return err
				}
			}
			return nil
		},
		func() error { return c.mergePreviewRows(ctx, m, a) },
		func() error { return c.mergeSignatureRows(ctx, m, a) },
		func() error {
			for k, v := range m.properties {
				if x, ok := a.properties[k]; ok && x == v {
					continue
				}
				if _, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)",
					k, v); err != nil {
					return err
				}
			}
			return nil
		},
		func() error {
			for id, k := range b.keys {
				if _, ok := a.keys[id]; ok {
					continue
				}
				if _, err := c.conn.ExecContext(ctx, "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, "+
					"label, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
					k.id, k.keyID, k.kdf, k.kdfParams, k.wrapped, k.label, k.createdAt); err != nil {
					return err
				}
			}
			return nil
		},
		func() error { return c.mergeTombstoneRows(ctx, m, a) },
	}
	for _, step := range steps {
		if err := step(); err != nil {
			return err
		}
	}
	for _, s := range saved {
		if _, err := c.conn.ExecContext(ctx, s); err != nil {
			return err
		}
	}
	return nil
}

// mergeContent is step 9, content: what only b has, copied one chunk at a
// time and as stored (sealed, and with its compression).
func (c *Container) mergeContent(ctx context.Context, m *mergeResult, a, b *mergeCopy, other *Container) error {
	var insert *sql.Stmt
	defer func() {
		if insert != nil {
			insert.Close()
		}
	}()
	for hash, blob := range b.blobs {
		if _, ok := a.blobs[hash]; ok || m.droppedBlobs[hash] {
			continue
		}
		h := hashBytes(hash)
		var encryption any
		if blob.sealed {
			encryption = "xchacha20poly1305"
		}
		if _, err := c.conn.ExecContext(ctx, "INSERT INTO blobs (hash, size, compression, encryption) VALUES (?, ?, ?, ?)",
			h, blob.size, blob.compression, encryption); err != nil {
			return err
		}
		if insert == nil {
			var err error
			if insert, err = c.conn.PrepareContext(ctx,
				"INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)"); err != nil {
				return err
			}
		}
		err := other.eachRow(ctx, "SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", []any{h},
			func(rows *sql.Rows) error {
				var seq, size int64
				var data []byte
				if err := rows.Scan(&seq, &size, &data); err != nil {
					return err
				}
				if data == nil {
					return fail(CodeCorrupt, "chunk %d of %s is missing in the other copy", seq, hash)
				}
				_, err := insert.ExecContext(ctx, h, seq, size, data)
				return err
			})
		if err != nil {
			return err
		}
	}
	return nil
}

// mergeNodeRows writes steps 3 and 4: nodes. What moves, is renamed, changes
// its trash state or goes is first taken out of the unique names (deleted_at
// -1, with the guards off), so no step trips over them.
func (c *Container) mergeNodeRows(ctx context.Context, m *mergeResult, a *mergeCopy) error {
	for _, n := range a.nodes {
		if n.kind == string(KindRoot) {
			continue
		}
		f := m.nodes[n.id]
		if f == nil || !sameID(f.parent, n.parent) || f.name != n.name || !sameInt(f.deletedAt, n.deletedAt) ||
			f.sealed != n.sealed {
			// out of the unique names until its final row is written
			if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET deleted_at = -1 WHERE id = ?", n.id[:]); err != nil {
				return err
			}
		}
	}
	depth := map[ID]int{}
	var depthOf func(id ID) int
	depthOf = func(id ID) int {
		if d, ok := depth[id]; ok {
			return d
		}
		d := 0
		if p := m.nodes[id].parent; p != nil {
			d = depthOf(*p) + 1
		}
		depth[id] = d
		return d
	}
	var added []*mNode
	for _, id := range m.nodeOrder {
		if a.nodes[id] == nil {
			added = append(added, m.nodes[id])
		}
	}
	slices.SortStableFunc(added, func(x, y *mNode) int { return depthOf(x.id) - depthOf(y.id) })
	for _, n := range added {
		if _, err := c.conn.ExecContext(ctx, "INSERT INTO nodes (id, parent_id, type, name, role, created_at, updated_at, "+
			"changed_at, deleted_at) VALUES (?, ?, ?, 'merge', ?, ?, ?, ?, -1)",
			n.id[:], idArg(n.parent), n.kind, n.role, n.createdAt, n.updatedAt, n.changedAt); err != nil {
			return err
		}
	}
	for _, id := range m.nodeOrder {
		n := m.nodes[id]
		if x := a.nodes[id]; x != nil && n.sameRow(x) {
			continue
		}
		name, mac, err := n.stored(c)
		if err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET parent_id = ?, name = ?, name_mac = ?, role = ?, keep_copies = ?, "+
			"is_writable = ?, is_deletable = ?, change_count = ?, created_at = ?, updated_at = ?, changed_at = ?, deleted_at = ? "+
			"WHERE id = ?", idArg(n.parent), name, mac, n.role, intArg(n.keep), n.writable, n.deletable, n.changeCount,
			n.createdAt, n.updatedAt, n.changedAt, intArg(n.deletedAt), id[:]); err != nil {
			return err
		}
	}
	for id := range a.nodes {
		if m.nodes[id] == nil {
			if _, err := c.conn.ExecContext(ctx, "DELETE FROM nodes WHERE id = ?", id[:]); err != nil {
				return err
			}
		}
	}
	return nil
}

// stored returns the name and name_mac to store: the row's own if the name
// did not change, else sealed anew or plain.
func (n *mNode) stored(c *Container) (name, mac any, err error) {
	same := false
	switch s := n.storedName.(type) {
	case string:
		same = !n.sealed && s == n.name
	case []byte:
		if n.sealed {
			plain, err := c.open(sealContext("nodes.name", n.id[:]), s)
			same = err == nil && string(plain) == n.name
		}
	}
	if same {
		return n.storedName, blobArg(n.storedMac), nil
	}
	return c.storedName(n.id, n.name, n.sealed)
}

// mergeNodeProperties writes step 9, node properties: what differs from this
// copy's. Those of removed nodes went with them.
func (c *Container) mergeNodeProperties(ctx context.Context, m *mergeResult, a *mergeCopy) error {
	for k, v := range m.nodeProperties {
		if x, ok := a.nodeProperties[k]; ok && cmpValue(x, v) == 0 {
			continue
		}
		if _, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)",
			k.node[:], k.key, v); err != nil {
			return err
		}
	}
	return nil
}

// mergeVersionRows writes steps 5 to 8: versions and heads. A version string
// that changes or goes first becomes one no final string can be (two
// numbers), so the unique strings hold; then new versions, parents first;
// then the changes; then what goes.
func (c *Container) mergeVersionRows(ctx context.Context, m *mergeResult, a *mergeCopy) error {
	// two-part strings are never generated, but a damaged copy may hold some
	stored := map[string]bool{}
	for _, v := range a.versions {
		stored[v.version] = true
	}
	for _, v := range m.versions {
		stored[v.version] = true
	}
	temporary := 0
	for _, v := range a.versions {
		if f := m.versions[v.id]; f == nil || f.version != v.version {
			temporary++
			for stored["1."+strconv.Itoa(temporary)] {
				temporary++
			}
			if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET version = ? WHERE id = ?",
				"1."+strconv.Itoa(temporary), v.id[:]); err != nil {
				return err
			}
		}
	}
	var added []*mVersion
	for _, id := range m.versionOrder {
		if v := m.versions[id]; v != nil && a.versions[id] == nil {
			added = append(added, v)
		}
	}
	slices.SortStableFunc(added, func(x, y *mVersion) int { return compareKeys(x.createdAt, x.id, y.createdAt, y.id) })
	for _, v := range added {
		if _, err := c.conn.ExecContext(ctx, "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, "+
			"comment, created_by, created_at, deleted_at) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
			v.id[:], v.node[:], v.version, hashBytes(v.hash), v.mediaType, v.rawComment, v.rawCreatedBy, v.createdAt,
			intArg(v.deletedAt)); err != nil {
			return err
		}
	}
	for _, id := range m.versionOrder {
		v := m.versions[id]
		if v == nil {
			continue
		}
		if x := a.versions[id]; x != nil && v.sameRow(x) {
			continue
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET parent_id = ?, version = ?, blob_hash = ?, comment = ?, "+
			"created_by = ?, deleted_at = ? WHERE id = ?", idArg(v.parent), v.version, hashBytes(v.hash), v.rawComment,
			v.rawCreatedBy, intArg(v.deletedAt), id[:]); err != nil {
			return err
		}
	}
	for _, id := range m.nodeOrder {
		n := m.nodes[id]
		var old *ID
		if x := a.nodes[id]; x != nil {
			old = x.head
		}
		if n.kind == string(KindFile) && !sameID(n.head, old) {
			if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET head_version_id = ? WHERE id = ?",
				idArg(n.head), id[:]); err != nil {
				return err
			}
		}
	}
	var gone []ID
	for id := range a.versions {
		if m.versions[id] == nil {
			gone = append(gone, id)
		}
	}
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

// mergePreviewRows writes step 9, previews: what differs from this copy's;
// previews of sealed content are sealed.
func (c *Container) mergePreviewRows(ctx context.Context, m *mergeResult, a *mergeCopy) error {
	keep := map[previewKey]bool{}
	for _, p := range m.previews {
		k := previewKey{p.node, p.maxPx}
		keep[k] = true
		if x := a.previews[k]; x != nil && x.src == p.src && p.sealed == p.src.rawSealed {
			continue
		}
		data := p.src.rawData
		var encryption any
		if p.sealed {
			encryption = "xchacha20poly1305"
			if !p.src.rawSealed {
				var err error
				if data, err = c.seal(sealContext("previews.data", p.node[:], be32(p.maxPx)), p.image); err != nil {
					return err
				}
			}
		}
		if _, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, "+
			"created_at) VALUES (?, ?, ?, ?, ?, ?)", p.node[:], p.maxPx, p.mediaType, encryption, data, p.createdAt); err != nil {
			return err
		}
	}
	for k := range a.previews {
		if !keep[k] {
			if _, err := c.conn.ExecContext(ctx, "DELETE FROM previews WHERE node_id = ? AND max_px = ?",
				k.node[:], k.maxPx); err != nil {
				return err
			}
		}
	}
	return nil
}

func (c *Container) mergeSignatureRows(ctx context.Context, m *mergeResult, a *mergeCopy) error {
	for id := range a.signatures {
		if m.signatures[id] == nil {
			if _, err := c.conn.ExecContext(ctx, "DELETE FROM signatures WHERE id = ?", id[:]); err != nil {
				return err
			}
		}
	}
	for id, g := range m.signatures {
		switch a.signatures[id] {
		case g:
			continue
		case nil:
		default: // the other copy's row of the same signature
			if _, err := c.conn.ExecContext(ctx, "DELETE FROM signatures WHERE id = ?", id[:]); err != nil {
				return err
			}
		}
		if _, err := c.conn.ExecContext(ctx, "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, "+
			"payload, signature, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", id[:], g.scope, idArg(g.version), g.scheme,
			g.signer, g.publicKey, g.rawPayload, g.signature, g.createdAt); err != nil {
			return err
		}
	}
	return nil
}

// mergeTombstoneRows writes step 2, tombstones: those this copy does not have
// as they are. Removing nodes and versions above wrote tombstones too (a
// trigger), possibly with a temporary version string; those are written
// again here.
func (c *Container) mergeTombstoneRows(ctx context.Context, m *mergeResult, a *mergeCopy) error {
	for _, t := range m.tombstones {
		if t.node == nil && a.nodeTombstones[t.id] {
			continue
		}
		if x, ok := a.versionTombstones[t.id]; t.node != nil && ok && x.same(t) {
			continue
		}
		kind, version := "node", any(nil)
		if t.node != nil {
			kind, version = "version", t.version
		}
		if _, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO tombstones (id, kind, node_id, version) VALUES (?, ?, ?, ?)",
			t.id[:], kind, idArg(t.node), version); err != nil {
			return err
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// Orders and helpers

func clone[T any](x *T) *T {
	y := *x
	return &y
}

func cmpID(x, y ID) int { return bytes.Compare(x[:], y[:]) }

func cmpInt(x, y int64) int {
	switch {
	case x < y:
		return -1
	case x > y:
		return 1
	}
	return 0
}

// sortedIDs returns the keys of the maps, sorted.
func sortedIDs[V any](maps ...map[ID]V) []ID {
	seen := map[ID]bool{}
	var out []ID
	for _, m := range maps {
		for id := range m {
			if !seen[id] {
				seen[id] = true
				out = append(out, id)
			}
		}
	}
	slices.SortFunc(out, cmpID)
	return out
}

// later: the later time, then the larger ID (Merge.later).
func later(t1 int64, id1 ID, t2 int64, id2 ID) bool {
	return t1 > t2 || (t1 == t2 && cmpID(id1, id2) > 0)
}

// compareKeys orders by time, then ID.
func compareKeys(t1 int64, id1 ID, t2 int64, id2 ID) int {
	if t1 != t2 {
		return cmpInt(t1, t2)
	}
	return cmpID(id1, id2)
}

func sameID(x, y *ID) bool { return (x == nil) == (y == nil) && (x == nil || *x == *y) }

func sameInt(x, y *int64) bool { return (x == nil) == (y == nil) && (x == nil || *x == *y) }

func cmpOptInt(x, y *int64) int {
	switch {
	case x == nil && y == nil:
		return 0
	case x == nil:
		return -1
	case y == nil:
		return 1
	}
	return cmpInt(*x, *y)
}

func cmpOptID(x, y *ID) int {
	switch {
	case x == nil && y == nil:
		return 0
	case x == nil:
		return -1
	case y == nil:
		return 1
	}
	return cmpID(*x, *y)
}

func cmpBool(x, y bool) int {
	switch {
	case x == y:
		return 0
	case y:
		return -1
	}
	return 1
}

// cmpValue orders values of any SQLite type as SQLite does: NULL, then
// numbers (an integer before an equal real), then text (by code point, which
// is byte order), then BLOBs byte by byte.
func cmpValue(x, y any) int {
	rank := func(v any) int {
		switch v.(type) {
		case nil:
			return 0
		case int64, float64:
			return 1
		case string:
			return 2
		}
		return 3
	}
	if rx, ry := rank(x), rank(y); rx != ry {
		return rx - ry
	}
	switch p := x.(type) {
	case int64:
		switch q := y.(type) {
		case int64:
			return cmpInt(p, q)
		case float64:
			if r := cmpIntFloat(p, q); r != 0 {
				return r
			}
			return -1 // 1 and 1.0 are equal to SQLite: the integer first
		}
	case float64:
		switch q := y.(type) {
		case int64:
			if r := cmpIntFloat(q, p); r != 0 {
				return -r
			}
			return 1
		case float64:
			return cmpFloat(p, q)
		}
	case string:
		return strings.Compare(p, y.(string))
	case []byte:
		q, _ := y.([]byte)
		return bytes.Compare(p, q)
	}
	return 0
}

// cmpIntFloat compares an integer with a real exactly, also beyond 2^53.
func cmpIntFloat(i int64, f float64) int {
	switch {
	case math.IsNaN(f):
		return 1
	case f >= 1<<63:
		return -1
	case f < -(1 << 63):
		return 1
	}
	t := math.Trunc(f)
	if r := cmpInt(i, int64(t)); r != 0 {
		return r
	}
	return cmpFloat(0, f-t) // i equals the integer part
}

func cmpFloat(x, y float64) int {
	switch {
	case x < y:
		return -1
	case x > y:
		return 1
	}
	return 0
}

// nodeOrder is Merge.nodeOrder, then the role.
func nodeOrder(x, y *mNode) int {
	for _, c := range []func() int{
		func() int { return cmpInt(x.changedAt, y.changedAt) },
		func() int { return cmpInt(x.changeCount, y.changeCount) },
		func() int { return strings.Compare(x.name, y.name) },
		func() int { return cmpOptInt(x.deletedAt, y.deletedAt) },
		func() int { return cmpOptID(x.parent, y.parent) },
		func() int { return cmpBool(x.deletable, y.deletable) },
		func() int { return cmpBool(x.writable, y.writable) },
		func() int { return cmpOptInt(x.keep, y.keep) },
		func() int { return cmpBool(x.sealed, y.sealed) },
		func() int { return cmpValue(x.role, y.role) }, // outside the model
	} {
		if r := c(); r != 0 {
			return r
		}
	}
	return 0
}

func pickNode(x, y *mNode) *mNode {
	w := x
	if nodeOrder(x, y) < 0 {
		w = y
	}
	w = clone(w)
	w.changeCount = max(x.changeCount, y.changeCount)
	w.updatedAt = max(x.updatedAt, y.updatedAt)
	w.createdAt = min(x.createdAt, y.createdAt)
	w.sealed = x.sealed || y.sealed // a sealed name stays sealed, as sealed content does
	return w
}

// laterString returns, of two strings for one version, the longer, then the
// larger.
func laterString(x, y string) string {
	if len(x) != len(y) {
		if len(x) > len(y) {
			return x
		}
		return y
	}
	if x < y {
		return y
	}
	return x
}

func pickVersion(x, y *mVersion, covered func(*mVersion) bool) *mVersion {
	content := x
	if x.hash != y.hash {
		sealedRow, plainRow := y, x
		if x.sealed {
			sealedRow, plainRow = x, y
		}
		content = sealedRow
		if covered(plainRow) && !covered(sealedRow) {
			content = plainRow
		}
	}
	v := clone(content)
	v.deletedAt = x.deletedAt
	if cmpOptInt(x.deletedAt, y.deletedAt) < 0 {
		v.deletedAt = y.deletedAt
	}
	v.version = laterString(x.version, y.version)
	return v
}

// pickSignature chooses between the rows of a signature in both copies, by
// data, not by side: the one whose payload matches the merged version, if
// exactly one does; otherwise the larger by payload, signature, public key,
// signer (none first) and creation time. Of two equal rows, x.
func (m *mergeResult) pickSignature(x, y *mSignature, merged map[ID]*mVersion) *mSignature {
	matches := func(g *mSignature) bool {
		if g.version == nil || g.payload == nil {
			return false
		}
		v := merged[*g.version]
		return v != nil && m.payload(v) == *g.payload
	}
	if mx, my := matches(x), matches(y); mx != my {
		if mx {
			return x
		}
		return y
	}
	o := bytes.Compare(x.rawPayload, y.rawPayload)
	if o == 0 {
		o = bytes.Compare(x.signature, y.signature)
	}
	if o == 0 {
		o = bytes.Compare(bytesOf(x.publicKey), bytesOf(y.publicKey))
	}
	if o == 0 {
		o = cmpBool(x.signer != nil, y.signer != nil)
	}
	if o == 0 {
		o = bytes.Compare(bytesOf(x.signer), bytesOf(y.signer))
	}
	if o == 0 {
		o = cmpInt(x.createdAt, y.createdAt)
	}
	if o < 0 {
		return y
	}
	return x
}

// bytesOf returns the bytes of a TEXT or BLOB value, nil for anything else.
func bytesOf(v any) []byte {
	switch b := v.(type) {
	case string:
		return []byte(b)
	case []byte:
		return b
	}
	return nil
}

func pickPreview(x, y *mPreview) *mPreview {
	o := cmpInt(x.createdAt, y.createdAt)
	if o == 0 {
		o = cmpBool(x.sealed, y.sealed)
	}
	if o == 0 {
		o = bytes.Compare(x.image, y.image)
	}
	if o < 0 {
		return y
	}
	return x
}

// compareNumbers compares two numbers written as digit strings without
// leading zeros, of any length.
func compareNumbers(a, b string) int {
	if len(a) != len(b) {
		return len(a) - len(b)
	}
	return strings.Compare(a, b)
}

// incrementLabel adds one to the last number of a version string, as digits.
func incrementLabel(label string) string {
	dot := strings.LastIndexByte(label, '.')
	digits := []byte(label[dot+1:])
	i := len(digits) - 1
	for ; i >= 0 && digits[i] == '9'; i-- {
		digits[i] = '0'
	}
	if i < 0 {
		digits = append([]byte{'1'}, digits...)
	} else {
		digits[i]++
	}
	return label[:dot+1] + string(digits)
}

// descendsFrom is State.descendsFrom: whether version string v can be a
// child of parent.
func descendsFrom(parent *string, v string) bool {
	if parent == nil {
		return true
	}
	ps, vs := strings.Split(*parent, "."), strings.Split(v, ".")
	k := len(ps) - 1
	for i := 0; i < k; i++ {
		if i >= len(vs) || vs[i] != ps[i] {
			return false
		}
	}
	if len(ps) > len(vs) {
		return false
	}
	order := compareNumbers(ps[k], vs[k])
	if len(ps) == len(vs) {
		return order < 0
	}
	return order <= 0
}

// suffixed is Merge.suffixed: notes.md with suffix 2 is "notes (2).md". Too
// long a name loses characters at the end of the part before the extension,
// or, if that is not enough, of the whole name.
func suffixed(name string, k int) string {
	cs := []rune(name)
	base, ext := cs, []rune(nil)
	for i := len(cs) - 1; i >= 0; i-- {
		if cs[i] == '.' {
			if i > 0 {
				base, ext = cs[:i], cs[i:]
			}
			break
		}
	}
	tag := []rune(fmt.Sprintf(" (%d)", k))
	size := func(parts ...[]rune) int {
		n := 0
		for _, p := range parts {
			for _, r := range p {
				n += utf8.RuneLen(r)
			}
		}
		return n
	}
	fit := func(b, tail []rune) []rune {
		for j := len(b); j >= 0; j-- {
			if size(b[:j], tail) <= maxNameBytes {
				return b[:j]
			}
		}
		return nil
	}
	if size(tag, ext) <= maxNameBytes {
		tail := append(slices.Clone(tag), ext...)
		return string(fit(base, tail)) + string(tail)
	}
	return string(fit(cs, tag)) + string(tag)
}

func nullInt(v sql.NullInt64) *int64 {
	if !v.Valid {
		return nil
	}
	return &v.Int64
}

func idArg(id *ID) any {
	if id == nil {
		return nil
	}
	return id[:]
}

func intArg(v *int64) any {
	if v == nil {
		return nil
	}
	return *v
}

func blobArg(b []byte) any {
	if b == nil {
		return nil
	}
	return b
}

func hashBytes(s string) []byte {
	b, _ := hex.DecodeString(s)
	return b
}
