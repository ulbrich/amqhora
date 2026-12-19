package amqhora

import (
	"bytes"
	"cmp"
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

	"modernc.org/sqlite"
	sqlite3 "modernc.org/sqlite/lib"
)

// Merging two copies of a container (SPECIFICATION section 6,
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
	// ConflictTooLong: a version got a new version string, and maybe a new
	// parent, because the branch rule gave one longer than 255 bytes.
	ConflictTooLong
)

var conflictNames = map[ConflictKind]string{
	ConflictBranch: "branch", ConflictRenamed: "renamed", ConflictCycle: "cycle", ConflictTooDeep: "too_deep",
	ConflictOrphaned: "orphaned", ConflictRenumbered: "renumbered", ConflictRestored: "restored", ConflictUnsigned: "unsigned",
	ConflictTooLong: "too_long",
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
// transaction, and returns the conflicts it fixed that changed this copy,
// sorted by kind and ID. other does not change. The result does not depend on
// which copy merges which: a.Merge(b) leaves a as b.Merge(a) leaves b, and
// merging again changes nothing and reports nothing. Only what differs is
// written.
//
// It returns, in this order, ErrOtherContainer for a copy of another
// container, ErrCorrupt if in either copy the node with the root's ID is
// missing, has a tombstone, is not the root or has a parent, ErrWrongKey if
// the copies have different data keys, and ErrLocked if either has keys but
// neither is unlocked. Afterwards this container is unlocked if either
// was: it takes the other's key if needed. Before all of these it returns
// ErrClosed if either is closed, and ErrInvalidArgument if other is nil.
//
// other is read in one read transaction that lasts the whole merge: with
// SQLite's rollback journal, another connection that writes to other's file
// waits for it, up to its busy timeout.
func (c *Container) Merge(ctx context.Context, other *Container) ([]Conflict, error) {
	if other == nil || other == c {
		// ErrClosed first, as from every other call
		unlock, err := c.lock(ctx)
		if err != nil {
			return nil, err
		}
		unlock()
		if other == nil {
			return nil, invalidArgument("the other copy is nil")
		}
		return nil, nil
	}
	// a fixed order, so that a.Merge(b) and b.Merge(a) at once cannot deadlock
	first, second := c, other
	if other.serial < c.serial {
		first, second = other, c
	}
	unlockFirst, err := first.lock(ctx)
	if err != nil {
		return nil, err
	}
	defer unlockFirst()
	unlockSecond, err := second.lock(ctx)
	if err != nil {
		return nil, err
	}
	defer unlockSecond()

	// checkMerge may give c other's key; it goes again on failure or panic.
	// before is c's key once the transaction has dropped a stale one.
	var before *dataKey
	armed, done := false, false
	defer func() {
		if armed && !done && c.key != before {
			if c.key != nil {
				c.key.wipe()
			}
			c.key = before
		}
	}()
	var conflicts []Conflict
	err = c.transaction(ctx, true, func() error {
		before, armed = c.key, true
		// one snapshot of other for the checks and the writes, so that
		// another connection cannot purge or rekey it in between; it ends
		// before c commits, so other may even be c's own file
		return other.transaction(ctx, false, func() error {
			p, err := c.checkMerge(ctx, other)
			if err != nil {
				return err
			}
			conflicts = p.m.conflicts
			return c.applyMerge(ctx, p, other)
		})
	})
	// The rows are checked as they are loaded; a CHECK constraint that
	// still fails while they are written can only be other's damage, as c
	// passed its checks when it was opened to write.
	if se := (*sqlite.Error)(nil); errors.As(err, &se) && se.Code() == sqlite3.SQLITE_CONSTRAINT_CHECK {
		err = failWith(CodeCorrupt, err, "the other copy holds a value outside the schema's domain")
	}
	if err != nil {
		return nil, err
	}
	done = true
	return conflicts, nil
}

// mergePlan is a checked Merge: both copies as loaded and the merged
// result, with its conflicts.
type mergePlan struct {
	a, b   *mergeCopy
	m      *mergeResult
	guards []string // the SQL of mergeGuards, to put them back
}

// mergeHook, if set, runs in checkMerge once both copies are loaded; for
// tests.
var mergeHook func()

// checkMerge runs the checks of Merge, loads both copies and merges them in
// memory; the caller holds both locks, runs the write transaction of c and
// a read transaction of other that lasts until applyMerge is done.
// If c is locked and other is not, c takes other's data key; Merge gives it
// back on failure. Order: SPECIFICATION 3.3, merge.
func (c *Container) checkMerge(ctx context.Context, other *Container) (mergePlan, error) {
	if err := ensure(c.info.ContainerID == other.info.ContainerID, CodeOtherContainer,
		"the copies belong to different containers"); err != nil {
		return mergePlan{}, err
	}
	for _, x := range []*Container{c, other} {
		if err := checkMergeRoot(ctx, x); err != nil { // CORRUPT
			return mergePlan{}, err
		}
	}
	mine, err := mergeKeyID(ctx, c)
	if err != nil {
		return mergePlan{}, err
	}
	theirs, err := mergeKeyID(ctx, other)
	if err != nil {
		return mergePlan{}, err
	}
	if err := ensure(mine == nil || theirs == nil || bytes.Equal(mine, theirs), CodeWrongKey,
		"the copies have different data keys"); err != nil {
		return mergePlan{}, err
	}
	key := c.key
	if key == nil {
		key = other.key
	}
	if err := ensure((mine == nil && theirs == nil) || key != nil, CodeLocked, "both copies are locked"); err != nil {
		return mergePlan{}, err
	}
	if c.key == nil && key != nil {
		taken, err := newDataKey(key.id, bytes.Clone(key.key)) // wipes the clone on failure
		if err != nil {
			return mergePlan{}, err
		}
		c.key = taken
	}
	a, err := loadMergeCopy(ctx, c, c.key) // CORRUPT, UNSUPPORTED_VERSION
	if err != nil {
		return mergePlan{}, err
	}
	b, err := loadMergeCopy(ctx, other, c.key) // c's key opens what is sealed in either copy
	if err != nil {
		return mergePlan{}, err
	}
	if mergeHook != nil {
		mergeHook()
	}
	m := newMergeResult(a, b, c)
	m.run()
	if m.err != nil {
		return mergePlan{}, m.err
	}
	if err := checkMergeChunks(ctx, m, a, b, other); err != nil { // CORRUPT
		return mergePlan{}, err
	}
	guards, err := mergeGuardSQL(ctx, c) // CORRUPT
	if err != nil {
		return mergePlan{}, err
	}
	return mergePlan{a: a, b: b, m: m, guards: guards}, nil
}

// checkMergeChunks returns ErrCorrupt unless every blob the merge copies
// from other has all its chunks, intact as far as can be told without
// opening them: seq 0, 1, 2, … without gaps, whose sizes add up to the
// blob's, and, for a blob stored without compression, each chunk's data as
// long as its size (plus the sealing's overhead if sealed). A damaged copy
// cannot give a blob without content, and applyMerge copies the chunks as
// they are.
func checkMergeChunks(ctx context.Context, m *mergeResult, a, b *mergeCopy, other *Container) error {
	for hash, blob := range b.blobs {
		if _, ok := a.blobs[hash]; ok || m.droppedBlobs[hash] {
			continue
		}
		// -1: the length of compressed data says nothing
		overhead := int64(-1)
		if blob.compression == nil {
			overhead = 0
			if blob.sealed {
				overhead = sealedOverhead
			}
		}
		var n, total, last, wrongLength int64
		err := other.conn.QueryRowContext(ctx, "SELECT count(*), coalesce(sum(size), 0), coalesce(max(seq), -1), "+
			"coalesce(sum(?1 >= 0 AND length(data) != size + ?1), 0) FROM blob_chunks WHERE blob_hash = ?2",
			overhead, hashBytes(hash)).Scan(&n, &total, &last, &wrongLength)
		if err != nil {
			return err
		}
		if total != blob.size || last != n-1 || wrongLength != 0 {
			return fail(CodeCorrupt, "the chunks of %s are incomplete or damaged in the other copy", hash)
		}
	}
	return nil
}

// mergeGuardSQL returns the SQL of mergeGuards, or ErrCorrupt if one is
// missing (the schema check on open makes sure every guard is there).
func mergeGuardSQL(ctx context.Context, c *Container) ([]string, error) {
	names := make([]any, len(mergeGuards))
	for i, g := range mergeGuards {
		names[i] = g
	}
	var saved []string
	placeholders := strings.TrimSuffix(strings.Repeat("?, ", len(mergeGuards)), ", ")
	err := c.eachRow(ctx, "SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND name IN ("+placeholders+")",
		names, func(rows *sql.Rows) error {
			var s string
			err := rows.Scan(&s)
			saved = append(saved, s)
			return err
		})
	if err != nil {
		return nil, err
	}
	if len(saved) != len(mergeGuards) {
		return nil, fail(CodeCorrupt, "%d of the %d triggers a merge suspends are missing",
			len(mergeGuards)-len(saved), len(mergeGuards))
	}
	return saved, nil
}

// checkMergeRoot returns ErrCorrupt unless the node with the root's ID is
// there, has no tombstone, is of type root and has no parent
// (State.rootSound). Operations keep this; a damaged file may not.
func checkMergeRoot(ctx context.Context, c *Container) error {
	var sound bool
	err := c.conn.QueryRowContext(ctx, "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1 AND type = 'root' "+
		"AND parent_id IS NULL) AND NOT EXISTS (SELECT 1 FROM tombstones WHERE id = ?1 AND kind = 'node')",
		RootID[:]).Scan(&sound)
	if err != nil {
		return err
	}
	if !sound {
		return fail(CodeCorrupt, "the root of a copy is damaged")
	}
	return nil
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

// mExtension is one entry of the register of extension tables.
type mExtension struct {
	purpose   string
	owner     *string
	changedAt int64
}

// laterExtension reports whether x wins over y: the later change, then the
// larger purpose, then the larger owner (none first).
func laterExtension(x, y mExtension) bool {
	if x.changedAt != y.changedAt {
		return x.changedAt > y.changedAt
	}
	if x.purpose != y.purpose {
		return x.purpose > y.purpose
	}
	if (x.owner == nil) != (y.owner == nil) {
		return y.owner == nil
	}
	return x.owner != nil && *x.owner > *y.owner
}

func sameExtension(x, y mExtension) bool {
	return !laterExtension(x, y) && !laterExtension(y, x)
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
	extensions        map[string]mExtension
	keys              map[ID]mKey

	key *dataKey // opens what is sealed, while loading
}

// loadMergeCopy reads c, opening what is sealed with key (nil: as locked),
// inside a transaction the caller runs.
func loadMergeCopy(ctx context.Context, c *Container, key *dataKey) (*mergeCopy, error) {
	m := &mergeCopy{nodes: map[ID]*mNode{}, versions: map[ID]*mVersion{}, nodeTombstones: map[ID]bool{},
		versionTombstones: map[ID]mTombstone{}, blobs: map[string]mBlob{}, previews: map[previewKey]*mPreview{},
		signatures: map[ID]*mSignature{}, properties: map[string]string{}, nodeProperties: map[nodePropertyKey]any{},
		extensions: map[string]mExtension{}, keys: map[ID]mKey{}, key: key}
	defer func() { m.key = nil }()
	for _, load := range []func(context.Context, *Container) error{
		m.loadNodes, m.loadVersions, m.loadTombstones, m.loadBlobs, m.loadPreviews, m.loadSignatures,
		m.loadProperties, m.loadNodeProperties, m.loadExtensions, m.loadKeys,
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
		var writable, deletable int64
		if err := rows.Scan(&id, &parent, &n.kind, &n.storedName, &n.storedMac, &n.role, &head, &writable, &deletable,
			&keep, &n.changeCount, &n.createdAt, &n.updatedAt, &n.changedAt, &deleted); err != nil {
			return err
		}
		err := checkNodeRow(n.kind, parent, head, n.storedName, n.storedMac, writable, deletable, keep, deleted)
		if err != nil {
			return err
		}
		n.writable, n.deletable = writable == 1, deletable == 1
		if n.id, err = idFromBytes(id); err != nil {
			return err
		}
		if n.parent, err = optionalID(parent); err != nil {
			return err
		}
		if n.head, err = optionalID(head); err != nil {
			return err
		}
		if n.name, n.sealed, err = openNameWith(m.key, id, n.storedName); err != nil {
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
		"v.created_at, v.deleted_at, b.size, b.compression, b.encryption FROM versions v JOIN blobs b ON b.hash = v.blob_hash",
		nil, func(rows *sql.Rows) error {
			var v mVersion
			var id, node, parent, hash []byte
			var deleted sql.NullInt64
			var compression, encryption sql.NullString
			if err := rows.Scan(&id, &node, &parent, &v.version, &hash, &v.mediaType, &v.rawComment, &v.rawCreatedBy,
				&v.createdAt, &deleted, &v.size, &compression, &encryption); err != nil {
				return err
			}
			if err := checkVersionRow(v.version, v.mediaType, v.rawComment, v.rawCreatedBy); err != nil {
				return err
			}
			if err := checkBlobRow(v.size, compression, encryption); err != nil {
				return err
			}
			v.sealed = encryption.Valid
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
			if v.comment, _, err = openTextWith(m.key, sealContext("versions.comment", id), v.rawComment); err != nil {
				return err
			}
			if v.createdBy, _, err = openTextWith(m.key, sealContext("versions.created_by", id), v.rawCreatedBy); err != nil {
				return err
			}
			if err := storedText(v.version, v.mediaType); err != nil {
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
		if err := checkTombstoneRow(kind, node, version); err != nil {
			return err
		}
		t := mTombstone{version: version.String}
		if err := storedText(version.String); err != nil {
			return err
		}
		var err error
		if t.id, err = idFromBytes(id); err != nil {
			return err
		}
		if t.node, err = optionalID(node); err != nil {
			return err
		}
		if kind == "node" {
			m.nodeTombstones[t.id] = true
			return nil
		}
		m.versionTombstones[t.id] = t
		return nil
	})
}

// loadBlobs reads the blobs, without their chunks.
func (m *mergeCopy) loadBlobs(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT hash, size, compression, encryption FROM blobs", nil, func(rows *sql.Rows) error {
		var hash []byte
		var b mBlob
		var encryption sql.NullString
		if err := rows.Scan(&hash, &b.size, &b.compression, &encryption); err != nil {
			return err
		}
		if len(hash) != 32 {
			return corruptRow("blobs")
		}
		if err := checkBlobRow(b.size, nullText(b.compression), encryption); err != nil {
			return err
		}
		b.sealed = encryption.Valid
		m.blobs[hex.EncodeToString(hash)] = b
		return nil
	})
}

// loadPreviews reads the previews, images opened.
func (m *mergeCopy) loadPreviews(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT node_id, max_px, media_type, encryption, data, created_at FROM previews", nil,
		func(rows *sql.Rows) error {
			p := &mPreview{}
			var node []byte
			var encryption sql.NullString
			if err := rows.Scan(&node, &p.maxPx, &p.mediaType, &encryption, &p.rawData, &p.createdAt); err != nil {
				return err
			}
			if err := checkPreviewRow(int64(p.maxPx), p.mediaType, encryption); err != nil {
				return err
			}
			p.rawSealed = encryption.Valid
			if err := storedText(p.mediaType); err != nil {
				return err
			}
			var err error
			if p.node, err = idFromBytes(node); err != nil {
				return err
			}
			p.sealed, p.image, p.src = p.rawSealed, p.rawData, p
			if p.sealed {
				if p.image, err = openWithKey(m.key, sealContext("previews.data", node, be32(p.maxPx)), p.rawData); err != nil {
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
			publicKey, _ := g.publicKey.([]byte)
			if err := checkSignatureRow(g.scope, g.scheme, version, nullText(g.signer), publicKey, g.signature); err != nil {
				return err
			}
			// the signer is compared and copied as stored, byte for byte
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
		if err := storedText(k, v); err != nil {
			return err
		}
		if err := checkPropertyRow("container_properties", k, v); err != nil {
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
		if err := storedText(k.key); err != nil {
			return err
		}
		if err := checkPropertyRow("node_properties", k.key, v); err != nil {
			return err
		}
		// the value is compared and copied as stored, byte for byte
		var err error
		if k.node, err = idFromBytes(node); err != nil {
			return err
		}
		m.nodeProperties[k] = v
		return nil
	})
}

// loadExtensions reads the register of extension tables.
func (m *mergeCopy) loadExtensions(ctx context.Context, c *Container) error {
	return c.eachRow(ctx, "SELECT name, purpose, owner, changed_at FROM extension_tables", nil, func(rows *sql.Rows) error {
		var name string
		var e mExtension
		var owner sql.NullString
		if err := rows.Scan(&name, &e.purpose, &owner, &e.changedAt); err != nil {
			return err
		}
		if owner.Valid {
			e.owner = &owner.String
		}
		if err := storedText(name, e.purpose, owner.String); err != nil {
			return err
		}
		if err := checkExtensionRow(name, e.purpose, owner); err != nil {
			return err
		}
		m.extensions[name] = e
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
			if err := checkKeyRow(k.id, k.keyID, k.kdf, nullText(k.kdfParams), nullText(k.label)); err != nil {
				return err
			}
			// the label and kdf_params are copied as stored, byte for byte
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
// spec/Amqhora/Merge.lean does, in the steps of SPECIFICATION section 6.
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
	extensions     map[string]mExtension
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

	err error // the first error of a step, see payload
}

func newMergeResult(a, b *mergeCopy, c *Container) *mergeResult {
	return &mergeResult{a: a, b: b, c: c, nodes: map[ID]*mNode{}, versions: map[ID]*mVersion{},
		signatures: map[ID]*mSignature{}, properties: map[string]string{}, nodeProperties: map[nodePropertyKey]any{},
		extensions: map[string]mExtension{}, droppedBlobs: map[string]bool{}, byFile: map[ID][]*mVersion{}, deadNodes: map[ID]bool{},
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
	m.conflicts = slices.DeleteFunc(m.conflicts, func(x Conflict) bool { return !m.isNew(x) })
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

// isNew reports whether x, which the fix-ups of steps 4 to 7 found, is new to
// a, the copy merged into (Merge.isNew): a merge reports only what it changed
// in a, so merging again reports nothing. Called after step 7, before pruning.
func (m *mergeResult) isNew(x Conflict) bool {
	switch x.Kind {
	case ConflictRenamed, ConflictCycle, ConflictTooDeep, ConflictOrphaned:
		old := m.a.nodes[x.ID]
		if old == nil {
			return true
		}
		n := m.nodes[x.ID]
		if x.Kind == ConflictRenamed {
			return n != nil && n.name != old.name
		}
		return n != nil && !sameID(n.parent, old.parent)
	case ConflictRenumbered, ConflictTooLong:
		old := m.a.versions[x.ID]
		if old == nil {
			return true
		}
		v := m.versions[x.ID]
		return v != nil && (v.version != old.version || !sameID(v.parent, old.parent))
	case ConflictRestored:
		old := m.a.versions[x.ID]
		return old == nil || old.deletedAt != nil
	case ConflictBranch:
		var mine, theirs, head *ID
		if r := m.a.nodes[x.ID]; r != nil {
			mine = r.head
		}
		if r := m.b.nodes[x.ID]; r != nil {
			theirs = r.head
		}
		if n := m.nodes[x.ID]; n != nil {
			head = n.head
		}
		// the merge added the second tip, or made a's head one
		return !sameID(mine, head) || theirs != nil && m.a.versions[*theirs] == nil
	}
	return true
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
	// Merge refuses a copy whose root has a parent (CORRUPT), so a node
	// moved to the root is at depth 1 and on no cycle.
	m.fixCycles()
	m.fixDepth()
	m.fixNames()
}

// fixCycles moves the node of each cycle changed last to the root, the
// cycles in the order of their first node. Cycles share no node, and moving
// one node breaks only its own, so they are found in one walk.
func (m *mergeResult) fixCycles() {
	root := RootID
	walkOf := make(map[ID]int, len(m.nodes)) // the walk that reached a node first
	onCycle := map[ID]bool{}
	for walk, x := range m.nodeOrder {
		for {
			n := m.nodes[x]
			if n == nil {
				break
			}
			if w, seen := walkOf[x]; seen {
				// back at a node of this walk: a cycle through it
				for y := x; w == walk && !onCycle[y]; y = *m.nodes[y].parent {
					onCycle[y] = true
				}
				break
			}
			walkOf[x] = walk
			if n.parent == nil {
				break
			}
			x = *n.parent
		}
	}
	for _, id := range m.nodeOrder {
		var cycle []ID
		for y := id; onCycle[y]; y = *m.nodes[y].parent {
			cycle = append(cycle, y)
			delete(onCycle, y)
		}
		if len(cycle) > 0 {
			mover := m.changedLast(cycle)
			m.modify(m.nodes[mover]).parent = &root
			m.conflict(ConflictCycle, mover)
		}
	}
}

// fixDepth moves, of a path deeper than maxDepth, the node changed last that
// is not in the root to the root, until no path is deeper: the nodes in
// order, the first one too deep first.
//
// Moves only make paths shorter, so a node that is not too deep stays so and
// the nodes are checked once each, in order. A move takes a node to the root
// and keeps its subtree, so a node's path is its path in the tree before the
// first move, up to the nearest node above it (or itself) that moved. The
// node to move is the one changed last on that path below the moved one, a
// path maximum, which binary lifting finds in logarithmic time; the nearest
// moved node is the deepest one whose subtree, a range of the nodes in
// depth-first order, holds the node.
func (m *mergeResult) fixDepth() {
	t := newDepthIndex(len(m.nodeOrder))
	index := make(map[ID]int32, len(m.nodeOrder))
	for i, id := range m.nodeOrder {
		index[id] = int32(i)
	}
	for i, id := range m.nodeOrder {
		t.parent[i] = -1
		if p := m.nodes[id].parent; p != nil {
			if j, ok := index[*p]; ok {
				t.parent[i] = j
			}
		}
		t.changedAt[i] = m.nodes[id].changedAt
	}
	root := RootID
	t.fix(func(i int32) {
		id := m.nodeOrder[i]
		m.modify(m.nodes[id]).parent = &root
		m.conflict(ConflictTooDeep, id)
	})
}

// depthIndex holds the tree before fixDepth moves anything: nodes are
// indexes into the nodes in ID order, which is also the order of their IDs.
type depthIndex struct {
	parent    []int32 // -1: none
	changedAt []int64
	depth     []int32
	enter     []int32 // position in depth-first order
	leave     []int32 // one past the last position of the subtree
	rank      []int32 // position in the order of change, then of ID
	up        [][]int32
	best      [][]int32 // up[k][i]: 2^k nodes up; best[k][i]: the one changed last of i and the 2^k-1 above it
	moved     []int32   // a segment tree over positions: the deepest moved node whose subtree holds them
	size      int
}

func newDepthIndex(n int) *depthIndex {
	return &depthIndex{parent: make([]int32, n), changedAt: make([]int64, n)}
}

// fix moves nodes too deep as fixDepth describes, calling move for each.
func (t *depthIndex) fix(move func(int32)) {
	n := len(t.parent)
	// depth-first order, from every node without a parent
	t.depth, t.enter, t.leave = make([]int32, n), make([]int32, n), make([]int32, n)
	first, next := make([]int32, n), make([]int32, n)
	for i := range first {
		first[i] = -1
	}
	for i := n - 1; i >= 0; i-- {
		if p := t.parent[i]; p >= 0 {
			next[i], first[p] = first[p], int32(i)
		}
	}
	maxDepthSeen, pos := int32(0), int32(0)
	var stack []int32
	for r := range n {
		if t.parent[r] >= 0 {
			continue
		}
		stack = append(stack[:0], int32(r))
		t.enter[r] = pos
		pos++
		for len(stack) > 0 {
			x := stack[len(stack)-1]
			c := first[x]
			if c < 0 {
				t.leave[x] = pos
				stack = stack[:len(stack)-1]
				continue
			}
			first[x] = next[c]
			t.depth[c] = t.depth[x] + 1
			maxDepthSeen = max(maxDepthSeen, t.depth[c])
			t.enter[c] = pos
			pos++
			stack = append(stack, c)
		}
	}
	if maxDepthSeen <= maxDepth {
		return
	}
	// the order of change: by time, then by ID, which is the index
	order := make([]int32, n)
	for i := range order {
		order[i] = int32(i)
	}
	slices.SortStableFunc(order, func(x, y int32) int { return cmp.Compare(t.changedAt[x], t.changedAt[y]) })
	t.rank = make([]int32, n)
	for r, i := range order {
		t.rank[i] = int32(r)
	}
	self := make([]int32, n)
	for i := range self {
		self[i] = int32(i)
	}
	t.up, t.best = [][]int32{t.parent}, [][]int32{self}
	for k := 1; 1<<k <= maxDepthSeen; k++ {
		pu, pb := t.up[k-1], t.best[k-1]
		u, b := make([]int32, n), make([]int32, n)
		for i := range n {
			u[i], b[i] = -1, pb[i]
			if mid := pu[i]; mid >= 0 {
				u[i] = pu[mid]
				b[i] = t.later(pb[i], pb[mid])
			}
		}
		t.up, t.best = append(t.up, u), append(t.best, b)
	}
	t.size = 1
	for t.size < n {
		t.size *= 2
	}
	t.moved = make([]int32, 2*t.size)
	for i := range t.moved {
		t.moved[i] = -1
	}
	for i := range n {
		x := int32(i)
		// the path of x: x and the nodes above it at depth top or deeper
		depth, top := t.depth[x], int32(2)
		if c := t.nearestMoved(x); c >= 0 {
			depth, top = t.depth[x]-t.depth[c]+1, t.depth[c]+1
		}
		for depth > maxDepth {
			y := t.pathBest(x, t.depth[x]-top+1)
			move(y)
			t.markMoved(y)
			depth, top = t.depth[x]-t.depth[y]+1, t.depth[y]+1
		}
	}
}

// later returns, of two nodes, the one changed last.
func (t *depthIndex) later(x, y int32) int32 {
	if t.rank[y] > t.rank[x] {
		return y
	}
	return x
}

// pathBest returns the node changed last of x and the count-1 nodes above it.
func (t *depthIndex) pathBest(x, count int32) int32 {
	best := x
	for k := 0; count > 0; k++ {
		if count&1 == 1 {
			best = t.later(best, t.best[k][x])
			x = t.up[k][x]
		}
		count >>= 1
	}
	return best
}

func (t *depthIndex) markMoved(y int32) {
	for l, r := int(t.enter[y])+t.size, int(t.leave[y])+t.size; l < r; l, r = l>>1, r>>1 {
		if l&1 == 1 {
			t.deeper(l, y)
			l++
		}
		if r&1 == 1 {
			r--
			t.deeper(r, y)
		}
	}
}

func (t *depthIndex) deeper(slot int, y int32) {
	if c := t.moved[slot]; c < 0 || t.depth[y] > t.depth[c] {
		t.moved[slot] = y
	}
}

// nearestMoved returns the deepest moved node of x and those above it, or -1.
func (t *depthIndex) nearestMoved(x int32) int32 {
	best := int32(-1)
	for slot := int(t.enter[x]) + t.size; slot > 0; slot >>= 1 {
		if c := t.moved[slot]; c >= 0 && (best < 0 || t.depth[c] > t.depth[best]) {
			best = c
		}
	}
	return best
}

// fixNames gives clashing names suffixes; the node changed first keeps its
// name.
func (m *mergeResult) fixNames() {
	var byChange []ID
	named := map[nameKey]map[ID]bool{}
	first := map[nameKey]ID{} // of the nodes under a name, the one changed first
	add := func(k nameKey, id ID) {
		if named[k] == nil {
			named[k] = map[ID]bool{}
		}
		named[k][id] = true
		if f, ok := first[k]; !ok || later(m.nodes[f].changedAt, f, m.nodes[id].changedAt, id) {
			first[k] = id
		}
	}
	for _, id := range m.nodeOrder {
		n := m.nodes[id]
		if n.deletedAt != nil {
			continue
		}
		if n.kind != string(KindRoot) {
			byChange = append(byChange, id)
		}
		add(nameKeyOf(n.parent, n.name), id)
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
	// Only a node changed after another under its name moves away, so the
	// first stays and a name once used stays used. So the suffixes found
	// taken for a name stay taken, and tried[k] holds the suffix to try
	// first.
	tried := map[nameKey]int{}
	for _, id := range byChange {
		n := m.nodes[id]
		k := nameKeyOf(n.parent, n.name)
		if first[k] == id {
			continue
		}
		s := max(2, tried[k])
		for s < len(m.nodes)+4 && taken(nameKeyOf(n.parent, suffixed(n.name, s)), id) {
			s++
		}
		tried[k] = s
		delete(named[k], id)
		m.modify(n).name = suffixed(n.name, s)
		add(nameKeyOf(n.parent, n.name), id)
		m.conflict(ConflictRenamed, id)
	}
}

// payload is what a signature of v covers. The first error (ErrLocked) is
// kept in m.err, which fails the merge once it has run.
func (m *mergeResult) payload(v *mVersion) string {
	p, err := m.c.versionPayload(v.public())
	if err != nil && m.err == nil {
		m.err = err
	}
	return string(p)
}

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
	// the strings of each file, and the children of each version within its file
	files := map[ID]*fileStrings{}
	children := map[[2]ID]int{}
	for node, own := range m.byFile {
		f := newFileStrings(m.versions)
		files[node] = f
		for _, v := range own {
			f.hold(v.version, v.id)
			if v.parent != nil {
				children[[2]ID{node, *v.parent}]++
			}
		}
		for s := range m.buried[node] {
			f.bury(s)
		}
		f.sortHolders()
	}
	for _, id := range order {
		v := m.versions[id]
		f := files[v.node]
		// an earlier version holds the string, or a tombstone does
		taken := f.buried[v.version] || f.earliest(v.version) != v.id
		var parentString *string
		if v.parent != nil {
			if p := m.versions[*v.parent]; p != nil {
				parentString = &p.version
			}
		}
		if !taken && descendsFrom(parentString, v.version) {
			continue
		}
		parent, renumbered, long := m.renumber(v, f, children)
		if !sameID(parent, v.parent) {
			if v.parent != nil {
				children[[2]ID{v.node, *v.parent}]--
			}
			if parent != nil {
				children[[2]ID{v.node, *parent}]++
			}
			v.parent = parent
		}
		f.release(v.version)
		v.version = renumbered
		f.hold(renumbered, v.id)
		if long {
			m.conflict(ConflictTooLong, id)
		} else {
			m.conflict(ConflictRenumbered, id)
		}
	}
}

// renumber returns v's new parent and string, and whether the branch rule
// gave a string longer than 255 bytes (Merge.renumber). The branch rule: the
// parent's string incremented if free and the parent has no other child,
// else the first free branch. If that is too long: the smallest free string
// with the parent's numbers and a larger last one; if even that is too long,
// the same at the parent's parent and further up, and the first ancestor
// where one fits becomes v's parent. If none fits, or v has no parent, v
// takes the smallest free number and loses its parent. f holds the strings of
// v's file, children how many children each version has in its file.
func (m *mergeResult) renumber(v *mVersion, f *fileStrings, children map[[2]ID]int) (*ID, string, bool) {
	// The first free number; one of the first len(used) + 1 is free, so
	// looking on until one is gives what a search bounded by the count of
	// the strings in use gives.
	top := func() string {
		for n := 1; ; n++ {
			if s := strconv.Itoa(n); !f.isUsed(s, v) {
				return s
			}
		}
	}
	var p *mVersion
	if v.parent != nil {
		p = m.versions[*v.parent]
	}
	if p == nil || p.id == v.id {
		return nil, top(), false
	}
	if s := m.branchRule(v, p, f, children); len(s) <= maxVersionBytes {
		return &p.id, s, false
	}
	// Larger numbers are never shorter, so only the smallest free one needs
	// to fit. The numbers are digit strings: they can have 255 digits.
	q := p
	for fuel := len(m.versions); fuel > 0 && q != nil && q.id != v.id; fuel-- {
		s := incrementLabel(q.version)
		for f.isUsed(s, v) {
			s = incrementLabel(s)
		}
		if len(s) <= maxVersionBytes {
			return &q.id, s, true
		}
		if q.parent == nil {
			break
		}
		q = m.versions[*q.parent]
	}
	return nil, top(), true
}

// branchRule returns the string nextVersion gives a child v of p: p's
// string incremented if free and p has no other child, else the first free
// branch p.b.1.
func (m *mergeResult) branchRule(v, p *mVersion, f *fileStrings, children map[[2]ID]int) string {
	// v is a child of p in the same file; another one makes it a branch
	hasChild := children[[2]ID{v.node, p.id}] >= 2
	if inc := incrementLabel(p.version); !hasChild && !f.isUsed(inc, v) {
		return inc
	}
	b := 1
	for f.hasBranch(p.version, strconv.Itoa(b), v) {
		b++
	}
	return p.version + "." + strconv.Itoa(b) + ".1"
}

// fileStrings holds the version strings of one file during step 6: the
// merged versions holding each, and those of the file's tombstones.
type fileStrings struct {
	versions map[ID]*mVersion
	// each string's holders, earliest (created_at, ID) first; a holder whose
	// string has changed since stays in the list until it is skipped
	held map[string][]ID
	// how many versions hold each string
	holders map[string]int
	buried  map[string]bool
	sorted  bool // the lists of holders are sorted, see sortHolders
	// for each prefix p and number b, how many held strings (one per holder)
	// and tombstone strings start with p.b.
	branches map[branchKey]int
}

type branchKey struct{ prefix, number string }

func newFileStrings(versions map[ID]*mVersion) *fileStrings {
	return &fileStrings{versions: versions, held: map[string][]ID{}, holders: map[string]int{}, buried: map[string]bool{},
		branches: map[branchKey]int{}}
}

// eachBranch calls f with every prefix p and number b that s starts with as
// p.b. (the number without dots, followed by one).
func eachBranch(s string, f func(branchKey)) {
	for i := 0; i < len(s); i++ {
		if s[i] != '.' {
			continue
		}
		if j := strings.IndexByte(s[i+1:], '.'); j >= 0 {
			f(branchKey{s[:i], s[i+1 : i+1+j]})
		}
	}
}

func (f *fileStrings) hold(s string, id ID) {
	h := f.held[s]
	if f.holders[s] == 0 {
		// whoever the list still names holds another string now
		h = h[:0]
	}
	if f.sorted {
		at, _ := slices.BinarySearchFunc(h, id, f.compare)
		f.held[s] = slices.Insert(h, at, id)
	} else {
		f.held[s] = append(h, id)
	}
	f.holders[s]++
	eachBranch(s, func(k branchKey) { f.branches[k]++ })
}

// sortHolders sorts every list of holders, earliest first, and keeps them so
// from then on.
func (f *fileStrings) sortHolders() {
	for _, h := range f.held {
		slices.SortFunc(h, f.compare)
	}
	f.sorted = true
}

// compare orders versions by (created_at, ID).
func (f *fileStrings) compare(x, y ID) int {
	return compareKeys(f.versions[x].createdAt, x, f.versions[y].createdAt, y)
}

func (f *fileStrings) release(s string) {
	f.holders[s]--
	if f.holders[s] == 0 {
		delete(f.holders, s)
		delete(f.held, s)
	}
	eachBranch(s, func(k branchKey) {
		if f.branches[k]--; f.branches[k] == 0 {
			delete(f.branches, k)
		}
	})
}

func (f *fileStrings) bury(s string) {
	if !f.buried[s] {
		f.buried[s] = true
		eachBranch(s, func(k branchKey) { f.branches[k]++ })
	}
}

// earliest returns the earliest version that holds s, the zero ID for none.
func (f *fileStrings) earliest(s string) ID {
	h := f.held[s]
	for len(h) > 0 && f.versions[h[0]].version != s {
		h = h[1:]
	}
	f.held[s] = h
	if len(h) == 0 {
		return ID{}
	}
	return h[0]
}

// isUsed reports whether a tombstone or a version but v holds s.
func (f *fileStrings) isUsed(s string, v *mVersion) bool {
	others := f.holders[s]
	if v.version == s {
		others--
	}
	return f.buried[s] || others > 0
}

// hasBranch reports whether a string a tombstone or a version but v holds
// starts with prefix.number.
func (f *fileStrings) hasBranch(prefix, number string, v *mVersion) bool {
	n := f.branches[branchKey{prefix, number}]
	if strings.HasPrefix(v.version, prefix+"."+number+".") {
		n--
	}
	return n > 0
}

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

// pruned returns the versions of n that pruning removes (State.pruned);
// signed versions stay.
//
// The model walks the live versions above every live version; here the next
// live version above each one is found once, and the walks that keep
// versions stop where an earlier one kept more.
func (m *mergeResult) pruned(n *mNode, signed map[ID]bool) []ID {
	if n.keep == nil {
		return nil
	}
	k := int(max(*n.keep, 0))
	var live []*mVersion
	for _, v := range m.byFile[n.id] {
		if v.deletedAt == nil {
			live = append(live, v)
		}
	}
	parent := func(id ID) *ID {
		if v := m.versions[id]; v != nil {
			return v.parent
		}
		return nil
	}
	// the next live version from p up (a parent may be in another file)
	skipDeleted := newSkipWalk(parent, func(id ID) bool {
		v := m.versions[id]
		return v != nil && v.deletedAt != nil
	}, len(m.versions))
	memo := map[ID]*ID{}
	up := func(x ID) *ID {
		above, ok := memo[x]
		if !ok {
			// a missing version, or a cycle in the trash, ends the walk
			above = skipDeleted.end(parent(x))
			if above != nil {
				if v := m.versions[*above]; v == nil || v.deletedAt != nil {
					above = nil
				}
			}
			memo[x] = above
		}
		return above
	}
	// every live version above a live one of the file
	below := map[ID]bool{}
	for _, w := range live {
		for x := up(w.id); x != nil && !below[*x]; x = up(*x) {
			below[*x] = true
		}
	}
	kept := map[ID]bool{}
	b := budgets{}
	for _, anchor := range live {
		if below[anchor.id] && (n.head == nil || *n.head != anchor.id) {
			continue
		}
		kept[anchor.id] = true
		b.walk(up(anchor.id), k, up, func(x ID) { kept[x] = true })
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
	surviving := newSkipWalk(func(id ID) *ID { return before[id] }, func(id ID) bool { return out[id] }, len(before))
	own = slices.DeleteFunc(own, func(v *mVersion) bool { return out[v.id] })
	parents := make([]*ID, len(own))
	for i, v := range own {
		parents[i] = surviving.end(v.parent)
	}
	for _, id := range gone {
		v := m.versions[id]
		delete(m.versions, id)
		node := v.node
		m.bury(mTombstone{id: id, node: &node, version: v.version})
	}
	m.byFile[file] = own
	for i, v := range own {
		v.parent = parents[i]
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
			if m.a.signatures[id] != nil { // only what this merge changed in a (isNew)
				m.conflict(ConflictUnsigned, id)
			}
		}
	}
}

// mergeProperties is step 9, app properties of the container and of every
// node that stays: the union; of two values, the larger. The register of
// extension tables: the union; of two entries of a name, the later
// (laterExtension).
func (m *mergeResult) mergeProperties() {
	for k, x := range m.a.properties {
		m.properties[k] = x
	}
	for k, y := range m.b.properties {
		if x, ok := m.properties[k]; !ok || x < y { // byte order is code point order
			m.properties[k] = y
		}
	}
	// the register: per name, the later entry; a removal is not merged
	for name, x := range m.a.extensions {
		m.extensions[name] = x
	}
	for name, y := range m.b.extensions {
		if x, ok := m.extensions[name]; !ok || laterExtension(y, x) {
			m.extensions[name] = y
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
func (c *Container) applyMerge(ctx context.Context, p mergePlan, other *Container) error {
	m, a, b, saved := p.m, p.a, p.b, p.guards
	// SQLite would prepare the cached statements again after the schema
	// change; dropping them makes that explicit, before and after.
	c.conn.forget()
	defer c.conn.forget()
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
			for name, e := range m.extensions {
				if x, ok := a.extensions[name]; ok && sameExtension(x, e) {
					continue
				}
				var owner any
				if e.owner != nil {
					owner = *e.owner
				}
				if _, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) "+
					"VALUES (?, ?, ?, ?)", name, e.purpose, owner, e.changedAt); err != nil {
					return err
				}
			}
			return nil
		},
		func() error {
			for id, k := range b.keys {
				if mine, ok := a.keys[id]; ok {
					// the same wrapping: the larger label by bytes wins, so the
					// result is the same in both directions
					if labelOrder(k.label, mine.label) > 0 {
						if _, err := c.conn.ExecContext(ctx, "UPDATE encryption_keys SET label = ? WHERE id = ?",
							k.label, k.id); err != nil {
							return err
						}
					}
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

// labelOrder orders two key labels: no label first, then by bytes.
func labelOrder(x, y any) int {
	bytesOrNil := func(v any) []byte {
		switch v := v.(type) {
		case string:
			return []byte(v)
		case []byte:
			return v
		}
		return nil
	}
	bx, by := bytesOrNil(x), bytesOrNil(y)
	if (bx == nil) != (by == nil) {
		if bx == nil {
			return -1
		}
		return 1
	}
	return bytes.Compare(bx, by)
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
// did not change, else sealed anew or plain; LOCKED if it must be sealed anew
// without the data key.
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
	if n.sealed && c.key == nil {
		// a damaged copy: sealed names in a container without keys
		return nil, nil, fail(CodeLocked, "the container is locked")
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
				if data, err = c.seal(c.random, sealContext("previews.data", p.node[:], be32(p.maxPx)), p.image); err != nil {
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
