package amqhora

import (
	"context"
	"crypto/ed25519"
	"database/sql"
	"encoding/binary"
	"errors"
	"fmt"
	"math/rand/v2"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	idump "github.com/ulbrich/amqhora/impl/go/internal/dump"
)

// Merging beyond the conformance tests: what the model does not cover
// (node_properties, compression, damaged payloads), writing nothing when
// nothing differs, and speed.

func mergeFixture(t *testing.T) (ctx context.Context, at func(string) string) {
	t.Helper()
	dir := t.TempDir()
	return context.Background(), func(name string) string { return filepath.Join(dir, name) }
}

func ok(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func get[T any](t *testing.T) func(T, error) T {
	return func(v T, err error) T {
		t.Helper()
		ok(t, err)
		return v
	}
}

// copyOf writes a copy of c to path and opens it.
func copyOf(t *testing.T, ctx context.Context, c *Container, path string, opts ...OpenOption) *Container {
	t.Helper()
	ok(t, c.VacuumInto(ctx, path))
	copy := get[*Container](t)(Open(ctx, path, opts...))
	t.Cleanup(func() { copy.Close() })
	return copy
}

func totalChanges(t *testing.T, ctx context.Context, c *Container) int64 {
	t.Helper()
	var n int64
	ok(t, c.conn.QueryRowContext(ctx, "SELECT total_changes()").Scan(&n))
	return n
}

func TestMergeWithItselfOrAnIdenticalCopyWritesNothing(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	png := []byte("\x89PNG\r\n\x1a\n0123456789")
	for i := range 5 {
		f := get[ID](t)(c.CreateFile(ctx, RootID, fmt.Sprintf("f%d", i)))
		for w := range 4 {
			get[ID](t)(c.Write(ctx, f, Bytes(fmt.Appendf(nil, "%d %d", i, w)), WithMediaType("text/plain")))
		}
		ok(t, c.Previews().Set(ctx, f, png, 16))
	}
	ok(t, c.Trash().Purge(ctx, get[ID](t)(c.CreateFile(ctx, RootID, "gone"))))
	ok(t, c.Properties().Set(ctx, "k", "v"))
	ok(t, c.Maintenance().CollectGarbage(ctx)) // a merge keeps only content a version uses
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	before := totalChanges(t, ctx, a)
	dump := get[idump.Dump](t)(a.dumpView(ctx))
	if conflicts := get[[]Conflict](t)(a.Merge(ctx, a)); len(conflicts) != 0 {
		t.Fatalf("merging with itself: %v", conflicts)
	}
	if conflicts := get[[]Conflict](t)(a.Merge(ctx, b)); len(conflicts) != 0 {
		t.Fatalf("merging an identical copy: %v", conflicts)
	}
	if after := totalChanges(t, ctx, a); after != before {
		t.Fatalf("%d rows written", after-before)
	}
	if after := get[idump.Dump](t)(a.dumpView(ctx)); !reflect.DeepEqual(after, dump) {
		t.Fatal("the dump changed")
	}
}

func TestMergeEditedCopiesAndReopen(t *testing.T) {
	ctx, at := mergeFixture(t)
	argon := withArgon2(8, 1)
	c := get[*Container](t)(Create(ctx, at("base.amqhora"), argon))
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	f := get[ID](t)(c.CreateFile(ctx, RootID, "notes.md", WithSealedName()))
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("base")), WithMediaType("text/markdown"), WithSealing(SealingSealed)))
	folder := get[ID](t)(c.CreateFolder(ctx, RootID, "Plain"))
	x := copyOf(t, ctx, c, at("x.amqhora"), argon)
	y := copyOf(t, ctx, c, at("y.amqhora"), argon) // stays locked
	ok(t, c.Close())
	ok(t, x.Encryption().Unlock(ctx, "pw"))
	get[ID](t)(x.Write(ctx, f, Bytes([]byte("from X")), WithMediaType("text/markdown"), WithSealing(SealingSealed)))
	get[ID](t)(x.CreateFile(ctx, folder, "a.txt"))
	get[ID](t)(y.CreateFile(ctx, folder, "a.txt"))

	conflicts := get[[]Conflict](t)(y.Merge(ctx, x))
	if len(conflicts) != 1 || conflicts[0].Kind != ConflictRenamed || conflicts[0].Kind.String() != "renamed" {
		t.Fatalf("conflicts: %v", conflicts)
	}
	if !y.Encryption().IsUnlocked() {
		t.Fatal("y did not take the key of x")
	}
	if got := string(get[[]byte](t)(y.Read(ctx, f))); got != "from X" {
		t.Fatalf("read %q", got)
	}
	names := map[string]bool{}
	for _, n := range get[[]Node](t)(y.Children(ctx, folder)) {
		names[n.Name] = true
	}
	if !reflect.DeepEqual(names, map[string]bool{"a.txt": true, "a (2).txt": true}) {
		t.Fatalf("names: %v", names)
	}
	if again := get[[]Conflict](t)(y.Merge(ctx, x)); len(again) != 0 {
		t.Fatalf("merging again: %v", again)
	}

	other := get[*Container](t)(Create(ctx, Memory))
	defer other.Close()
	if _, err := y.Merge(ctx, other); !errors.Is(err, ErrOtherContainer) {
		t.Fatalf("another container: %v", err)
	}
	ok(t, y.Close())
	// the guards the merge set aside are back: the schema check on open passes
	z := get[*Container](t)(Open(ctx, at("y.amqhora"), argon))
	defer z.Close()
	ok(t, z.Encryption().Unlock(ctx, "pw"))
	if problems := get[[]Problem](t)(z.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems)
	}
}

func TestMergeKeyErrors(t *testing.T) {
	ctx, at := mergeFixture(t)
	argon := withArgon2(8, 1)
	c := get[*Container](t)(Create(ctx, Memory, argon))
	defer c.Close()
	a := copyOf(t, ctx, c, at("a.amqhora"), argon)
	b := copyOf(t, ctx, c, at("b.amqhora"), argon)
	get[ID](t)(a.Encryption().AddPassword(ctx, "pw", ""))
	a.Encryption().Lock()
	if _, err := b.Merge(ctx, a); !errors.Is(err, ErrLocked) {
		t.Fatalf("both locked: %v", err)
	}
	get[ID](t)(b.Encryption().AddPassword(ctx, "pw", "")) // a data key of its own
	if _, err := b.Merge(ctx, a); !errors.Is(err, ErrWrongKey) {
		t.Fatalf("two data keys: %v", err)
	}
	ok(t, a.Encryption().Unlock(ctx, "pw"))
	b.Encryption().Lock()
	if _, err := b.Merge(ctx, a); !errors.Is(err, ErrWrongKey) {
		t.Fatalf("two data keys: %v", err)
	}
	if b.Encryption().IsUnlocked() {
		t.Fatal("a failed merge left b unlocked")
	}
}

// A copy without keys that holds a sealed name (a damaged file) is LOCKED for
// a merge that must seal the name anew, in either direction; nothing changes.
func TestMergeOfASealedNameWithoutKeysIsLocked(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	get[sql.Result](t)(b.conn.ExecContext(ctx,
		"UPDATE nodes SET name = x'61', name_mac = zeroblob(32) WHERE parent_id IS NOT NULL"))
	dumpA, dumpB := get[idump.Dump](t)(a.dumpView(ctx)), get[idump.Dump](t)(b.dumpView(ctx))
	for _, pair := range [][2]*Container{{a, b}, {b, a}} {
		if _, err := pair[0].Merge(ctx, pair[1]); !errors.Is(err, ErrLocked) {
			t.Fatalf("%v, want LOCKED", err)
		}
	}
	if !reflect.DeepEqual(get[idump.Dump](t)(a.dumpView(ctx)), dumpA) ||
		!reflect.DeepEqual(get[idump.Dump](t)(b.dumpView(ctx)), dumpB) {
		t.Fatal("a failed merge changed a copy")
	}
}

// damage runs statements on c behind the library's back, with CHECK
// constraints off and the trigger on moves dropped for the time.
func damage(t *testing.T, ctx context.Context, c *Container, stmts ...string) {
	t.Helper()
	var trigger string
	ok(t, c.conn.QueryRowContext(ctx, "SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'").Scan(&trigger))
	all := append([]string{"PRAGMA foreign_keys = 0", "PRAGMA ignore_check_constraints = 1", "DROP TRIGGER nodes_parent_update"}, stmts...)
	for _, q := range append(all, trigger, "PRAGMA ignore_check_constraints = 0", "PRAGMA foreign_keys = 1") {
		get[sql.Result](t)(c.conn.ExecContext(ctx, q))
	}
}

// A copy whose node with the root's ID is missing, has a tombstone, is not
// the root or has a parent is CORRUPT for a merge, in either direction and
// after OTHER_CONTAINER, before WRONG_KEY; nothing changes.
func TestMergeRefusesADamagedRoot(t *testing.T) {
	ctx, at := mergeFixture(t)
	cases := map[string][]string{
		"tombstone": {"INSERT INTO tombstones (id, kind) VALUES (zeroblob(16), 'node')"},
		"missing":   {"UPDATE nodes SET id = x'01000000000000000000000000000099' WHERE id = zeroblob(16)"},
		"not root":  {"UPDATE nodes SET type = 'folder', parent_id = x'01000000000000000000000000000001' WHERE id = zeroblob(16)"},
		"parent":    {"UPDATE nodes SET parent_id = x'01000000000000000000000000000001' WHERE id = zeroblob(16)"},
	}
	n := 0
	for name, stmts := range cases {
		n++
		c := get[*Container](t)(Create(ctx, Memory, withArgon2(8, 1)))
		defer c.Close()
		f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
		get[ID](t)(c.Write(ctx, f, Bytes([]byte("x")), WithMediaType("text/plain")))
		if name == "not root" || name == "parent" {
			// a folder for the root to hang from
			get[sql.Result](t)(c.conn.ExecContext(ctx, "INSERT INTO nodes (id, parent_id, type, name, created_at, "+
				"updated_at, changed_at) VALUES (x'01000000000000000000000000000001', zeroblob(16), 'folder', 'up', 1, 1, 1)"))
		}
		a := copyOf(t, ctx, c, at(fmt.Sprintf("a%d.amqhora", n)))
		b := copyOf(t, ctx, c, at(fmt.Sprintf("b%d.amqhora", n)))
		damage(t, ctx, b, stmts...)
		// the raw dump: the canonical one reads b's damaged root as CORRUPT
		dumpA, dumpB := get[string](t)(a.RawDump(ctx)), get[string](t)(b.RawDump(ctx))
		for _, pair := range [][2]*Container{{a, b}, {b, a}} {
			if _, err := pair[0].Merge(ctx, pair[1]); !errors.Is(err, ErrCorrupt) {
				t.Fatalf("%s: %v, want CORRUPT", name, err)
			}
		}
		if get[string](t)(a.RawDump(ctx)) != dumpA || get[string](t)(b.RawDump(ctx)) != dumpB {
			t.Fatalf("%s: a failed merge changed a copy", name)
		}
		// another container comes first
		other := get[*Container](t)(Create(ctx, Memory))
		defer other.Close()
		if _, err := b.Merge(ctx, other); !errors.Is(err, ErrOtherContainer) {
			t.Fatalf("%s, another container: %v", name, err)
		}
		// two data keys come after
		get[ID](t)(a.Encryption().AddPassword(ctx, "pw", ""))
		get[ID](t)(b.Encryption().AddPassword(ctx, "pw", ""))
		for _, pair := range [][2]*Container{{a, b}, {b, a}} {
			if _, err := pair[0].Merge(ctx, pair[1]); !errors.Is(err, ErrCorrupt) {
				t.Fatalf("%s with two data keys: %v, want CORRUPT", name, err)
			}
		}
	}
}

func TestMergeNodePropertiesTheSameWayInBothDirections(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	g := get[ID](t)(c.CreateFile(ctx, RootID, "g"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	prop := func(c *Container, n ID, k string, v any) {
		t.Helper()
		_, err := c.conn.ExecContext(ctx, "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)",
			n[:], k, v)
		ok(t, err)
	}
	prop(a, f, "k", "1")
	prop(a, f, "only-a", "a")
	prop(a, f, "n", int64(7))
	prop(a, f, "mixed", []byte{1})
	prop(a, g, "k", "a")
	prop(b, f, "k", "2")
	prop(b, f, "only-b", "b")
	prop(b, f, "n", 6.5)
	prop(b, f, "mixed", "text")
	prop(b, g, "k", "b")
	ok(t, b.Trash().Purge(ctx, g))
	x := copyOf(t, ctx, a, at("x.amqhora"))
	y := copyOf(t, ctx, b, at("y.amqhora"))
	get[[]Conflict](t)(x.Merge(ctx, b))
	get[[]Conflict](t)(y.Merge(ctx, a))
	props := func(c *Container) []string {
		var out []string
		ok(t, c.eachRow(ctx, "SELECT lower(hex(node_id)), key, quote(value) FROM node_properties ORDER BY 1, 2", nil,
			func(rows *sql.Rows) error {
				var n, k, v string
				err := rows.Scan(&n, &k, &v)
				out = append(out, n+" "+k+"="+v)
				return err
			}))
		return out
	}
	want := []string{
		f.Hex() + " k='2'", f.Hex() + " mixed=X'01'", f.Hex() + " n=7", f.Hex() + " only-a='a'", f.Hex() + " only-b='b'",
	}
	if got := props(x); !reflect.DeepEqual(got, want) {
		t.Fatalf("x: %v, want %v", got, want)
	}
	if got := props(y); !reflect.DeepEqual(got, want) {
		t.Fatalf("y: %v, want %v", got, want)
	}
}

func TestMergeKeepsCompression(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	get[ID](t)(b.Write(ctx, f, Bytes([]byte("abc")), WithMediaType("text/plain")))
	_, err := b.conn.ExecContext(ctx, "UPDATE blobs SET compression = 'deflate'")
	ok(t, err)
	get[[]Conflict](t)(a.Merge(ctx, b))
	var compression string
	ok(t, a.conn.QueryRowContext(ctx, "SELECT compression FROM blobs").Scan(&compression))
	if compression != "deflate" {
		t.Fatalf("compression %q", compression)
	}
	if _, err := a.Read(ctx, f); !errors.Is(err, ErrUnsupportedVersion) {
		t.Fatalf("reading compressed content: %v", err)
	}
}

func TestMergeDropsASignatureWhosePayloadIsNotUTF8(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	v := get[ID](t)(c.Write(ctx, f, Bytes([]byte("abc")), WithMediaType("text/plain")))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	sid := get[ID](t)(b.Signatures().SignVersion(ctx, f, v, ed25519.NewKeyFromSeed(make([]byte, 32)), ""))
	_, err := b.conn.ExecContext(ctx, "UPDATE signatures SET payload = x'ff'")
	ok(t, err)
	// a never had the signature: nothing to report there; b loses it
	if conflicts := get[[]Conflict](t)(a.Merge(ctx, b)); len(conflicts) != 0 {
		t.Fatalf("conflicts %v, want none", conflicts)
	}
	if sigs := get[[]Signature](t)(a.Signatures().All(ctx)); len(sigs) != 0 {
		t.Fatalf("signatures: %v", sigs)
	}
	conflicts := get[[]Conflict](t)(b.Merge(ctx, a))
	if want := []Conflict{{ConflictUnsigned, sid}}; !reflect.DeepEqual(conflicts, want) {
		t.Fatalf("conflicts %v, want %v", conflicts, want)
	}
	if sigs := get[[]Signature](t)(b.Signatures().All(ctx)); len(sigs) != 0 {
		t.Fatalf("signatures: %v", sigs)
	}
}

func TestVersionStringsWithNumbersOfAnySize(t *testing.T) {
	big := "99999999999999999999" // more than int64
	if got := incrementLabel(big); got != "100000000000000000000" {
		t.Fatal(got)
	}
	if got := incrementLabel("2.1." + big); got != "2.1.100000000000000000000" {
		t.Fatal(got)
	}
	for _, tc := range []struct {
		parent, v string
		want      bool
	}{
		{big, "100000000000000000000", true},
		{"100000000000000000000", big, false},
		{big, big + ".1.1", true},
		{"2", "10", true},
		{"10", "9", false},
		{"2.1.1", "2.1.2", true},
		{"2.1.1", "2.2.1", false},
	} {
		parent := tc.parent
		if got := descendsFrom(&parent, tc.v); got != tc.want {
			t.Errorf("descendsFrom(%s, %s) = %v", tc.parent, tc.v, got)
		}
	}
}

// TestMergeSpeed merges two copies of 4,000 files written 20 times each (as
// pruning leaves them: the current version and 19 version tombstones), each
// copy with a new version of half of the files.
func TestMergeSpeed(t *testing.T) {
	if testing.Short() {
		t.Skip("slow")
	}
	ctx, at := mergeFixture(t)
	const files, writes = 4000, 20
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	ids := make([]ID, files)
	ok(t, c.transaction(ctx, true, func() error {
		id := func(n int) []byte { return fmt.Appendf(nil, "%016d", n) }
		for i := range ids {
			copy(ids[i][:], id(i+1))
			if _, err := c.conn.ExecContext(ctx, "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, "+
				"changed_at, change_count) VALUES (?, ?, 'file', ?, 0, ?, 0, ?)",
				ids[i][:], RootID[:], fmt.Sprintf("f%d", i), writes, writes); err != nil {
				return err
			}
			for w := 1; w < writes; w++ {
				if _, err := c.conn.ExecContext(ctx, "INSERT INTO tombstones VALUES (?, 'version', ?, ?)",
					id(files+i*writes+w), ids[i][:], fmt.Sprint(w)); err != nil {
					return err
				}
			}
			content := fmt.Appendf(nil, "%d %d", i, writes)
			hash := sha256Sum(content)
			v := id(files + i*writes + writes)
			for _, q := range []struct {
				sql  string
				args []any
			}{
				{"INSERT INTO blobs (hash, size) VALUES (?, ?)", []any{hash, len(content)}},
				{"INSERT INTO blob_chunks VALUES (?, 0, ?, ?)", []any{hash, len(content), content}},
				{"INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) VALUES (?, ?, ?, ?, 'text/plain', ?)",
					[]any{v, ids[i][:], fmt.Sprint(writes), hash, writes}},
				{"UPDATE nodes SET head_version_id = ? WHERE id = ?", []any{v, ids[i][:]}},
			} {
				if _, err := c.conn.ExecContext(ctx, q.sql, q.args...); err != nil {
					return err
				}
			}
		}
		return nil
	}))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	for i, f := range ids {
		side := a
		if i%2 == 1 {
			side = b
		}
		get[ID](t)(side.Write(ctx, f, Bytes(fmt.Appendf(nil, "%d new", i)), WithMediaType("text/plain")))
	}
	start := time.Now()
	conflicts := get[[]Conflict](t)(a.Merge(ctx, b))
	took := time.Since(start)
	t.Logf("%d files, %d writes each: merged in %v", files, writes, took)
	if len(conflicts) != 0 {
		t.Fatalf("%d conflicts", len(conflicts))
	}
	if took > 10*time.Second {
		t.Fatalf("merging took %v", took)
	}
	if problems := get[[]Problem](t)(a.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems[:min(3, len(problems))])
	}
}

// TestMergeDeepChain merges a copy holding a chain of 10,000 folders whose
// IDs fall with depth: with equal times the node moved is always the top of
// the path, one per pass.
func TestMergeDeepChain(t *testing.T) {
	if testing.Short() {
		t.Skip("slow")
	}
	ctx, at := mergeFixture(t)
	const n = 10000
	id := func(k int) ID {
		var b ID
		b[0] = 0x7f
		binary.BigEndian.PutUint32(b[12:], uint32(k))
		return b
	}
	a := get[*Container](t)(Create(ctx, at("a.amqhora")))
	defer a.Close()
	b := copyOf(t, ctx, a, at("b.amqhora"))
	// bottom up, so that the triggers find no ancestors to walk
	ok(t, b.transaction(ctx, true, func() error {
		if _, err := b.conn.ExecContext(ctx, "PRAGMA defer_foreign_keys = ON"); err != nil {
			return err
		}
		for k := 1; k <= n; k++ {
			self, parent := id(k), RootID
			if k < n {
				parent = id(k + 1)
			}
			if _, err := b.conn.ExecContext(ctx, "INSERT INTO nodes (id, parent_id, type, name, created_at, "+
				"updated_at, changed_at) VALUES (?, ?, 'folder', 'd', 0, 0, 0)", self[:], parent[:]); err != nil {
				return err
			}
		}
		return nil
	}))
	start := time.Now()
	conflicts := get[[]Conflict](t)(a.Merge(ctx, b))
	took := time.Since(start)
	t.Logf("a chain of %d folders: %d conflicts, merged in %v", n, len(conflicts), took)
	// every move but the first leaves a folder named "d" in the root
	kinds := map[ConflictKind]int{}
	for _, c := range conflicts {
		kinds[c.Kind]++
	}
	if want := (map[ConflictKind]int{ConflictTooDeep: n - maxDepth, ConflictRenamed: n - maxDepth}); !reflect.DeepEqual(kinds, want) {
		t.Fatalf("conflicts %v, want %v", kinds, want)
	}
	if took > 10*time.Second {
		t.Fatalf("merging took %v", took)
	}
	if problems := get[[]Problem](t)(a.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems[:min(3, len(problems))])
	}
}

// deepChainWithLeaves is step 4's input for a copy holding a chain of depth
// folders changed later the deeper they are, plus leaves files with smaller
// IDs, one under each of its lowest folders. Each file is too deep and moves
// the folder above it: walking each file's path up to the root takes
// quadratic time.
func deepChainWithLeaves(depth, leaves int) *mergeResult {
	m := &mergeResult{nodes: map[ID]*mNode{}}
	m.nodes[RootID] = &mNode{id: RootID, kind: string(KindRoot)}
	id := func(tag byte, k int) ID {
		var b ID
		b[0] = tag
		binary.BigEndian.PutUint32(b[12:], uint32(k))
		return b
	}
	for k := 1; k <= depth; k++ {
		parent := RootID
		if k > 1 {
			parent = id(0x7f, k-1)
		}
		m.nodes[id(0x7f, k)] = &mNode{id: id(0x7f, k), parent: &parent, kind: "folder", name: fmt.Sprint(k), changedAt: int64(k)}
	}
	for j := range leaves {
		parent := id(0x7f, depth-j)
		m.nodes[id(0x10, j)] = &mNode{id: id(0x10, j), parent: &parent, kind: "file", name: "f"}
	}
	m.nodeOrder = sortedIDs(m.nodes)
	return m
}

// TestFixDepthOfADeepChainWithLeaves checks that the depth fix takes less
// than quadratic time on deepChainWithLeaves.
func TestFixDepthOfADeepChainWithLeaves(t *testing.T) {
	const depth, leaves = 20000, 10000
	m := deepChainWithLeaves(depth, leaves)
	start := time.Now()
	m.fixDepth()
	took := time.Since(start)
	t.Logf("a chain of %d folders and %d files: %d moved in %v", depth, leaves, len(m.conflicts), took)
	// one per file, then every 255th of the rest of the chain
	if want := leaves + (depth-leaves-1)/maxDepth; len(m.conflicts) != want {
		t.Fatalf("%d moved, want %d", len(m.conflicts), want)
	}
	if took > time.Second {
		t.Fatalf("fixing the depth took %v", took)
	}
}

// TestFixTreeAsBefore checks step 4 against the same steps with
// fixDepthByPathWalk, the depth fix it replaced.
func TestFixTreeAsBefore(t *testing.T) {
	rounds := 400
	if testing.Short() {
		rounds = 50
	}
	kinds := map[ConflictKind]int{}
	for seed := range uint64(rounds) {
		fast, slow := randomTree(seed+1000), randomTree(seed+1000)
		fast.fixTree()
		root := RootID
		for _, id := range slow.nodeOrder {
			n := slow.nodes[id]
			if n.kind != string(KindRoot) && n.parent != nil && slow.nodes[*n.parent] == nil {
				slow.modify(n).parent = &root
				slow.conflict(ConflictOrphaned, id)
			}
		}
		slow.fixCycles()
		fixDepthByPathWalk(slow)
		slow.fixNames()
		if !reflect.DeepEqual(fast.conflicts, slow.conflicts) {
			t.Fatalf("seed %d: conflicts %v, want %v", seed, fast.conflicts, slow.conflicts)
		}
		for _, c := range fast.conflicts {
			kinds[c.Kind]++
		}
		for _, id := range fast.nodeOrder {
			x, y := fast.nodes[id], slow.nodes[id]
			if !sameID(x.parent, y.parent) || x.name != y.name || x.changeCount != y.changeCount {
				t.Fatalf("seed %d: node %v differs", seed, id)
			}
		}
	}
	t.Logf("conflicts: %v", kinds)
	for _, k := range []ConflictKind{ConflictOrphaned, ConflictCycle, ConflictTooDeep, ConflictRenamed} {
		if kinds[k] == 0 {
			t.Fatalf("no %v conflicts", k)
		}
	}
}

// fixDepthByPathWalk is the depth fix as it was: for each node too deep, a
// walk up its whole path, which takes quadratic time on deepChainWithLeaves.
func fixDepthByPathWalk(m *mergeResult) {
	root := RootID
	var path []ID
	var marks []int
	for _, id := range m.nodeOrder {
		path = append(path[:0], id)
		for p := m.nodes[id].parent; p != nil && len(path) <= len(m.nodes); p = m.nodes[*p].parent {
			path = append(path, *p)
			if m.nodes[*p] == nil {
				break
			}
		}
		depth := len(path) - 1
		if depth <= maxDepth {
			continue
		}
		marks = marks[:0]
		for i, x := range path[:len(path)-2] {
			if len(marks) == 0 || later(m.nodes[x].changedAt, x, m.nodes[path[marks[len(marks)-1]]].changedAt, path[marks[len(marks)-1]]) {
				marks = append(marks, i)
			}
		}
		for depth > maxDepth {
			i := marks[len(marks)-1]
			marks = marks[:len(marks)-1]
			m.modify(m.nodes[path[i]]).parent = &root
			m.conflict(ConflictTooDeep, path[i])
			depth = i + 1
		}
	}
}

// randomTree is step 4's input for a random tree with cycles, orphans,
// chains deeper than maxDepth and clashing names.
func randomTree(seed uint64) *mergeResult {
	r := rand.New(rand.NewPCG(seed, 2))
	m := &mergeResult{nodes: map[ID]*mNode{}}
	size, order := 1+r.IntN(1200), r.IntN(3) // changed at random, as the chain goes, or against it
	ids := []ID{RootID}
	m.nodes[RootID] = &mNode{id: RootID, kind: string(KindRoot)}
	for range size {
		var id ID
		id[0] = 1
		binary.BigEndian.PutUint64(id[8:], r.Uint64())
		if m.nodes[id] != nil {
			continue
		}
		ids = append(ids, id)
		at := []int64{int64(r.IntN(5)), int64(len(ids)), -int64(len(ids))}[order]
		m.nodes[id] = &mNode{id: id, kind: "folder", name: []string{"a", "b", "a (2)"}[r.IntN(3)], changedAt: at}
	}
	// chains, with jumps back to a random node (cycles or branches)
	// and parents that are not there (orphans)
	prev, jumps := RootID, []int{1, 5, 30}[r.IntN(3)]
	for _, id := range ids[1:] {
		p := prev
		switch x := r.IntN(1000); {
		case x < jumps:
			p = ids[r.IntN(len(ids))]
		case x < jumps+3:
			var gone ID
			gone[0] = 2
			p = gone
		case x < jumps+6:
			p = RootID
		}
		m.nodes[id].parent = &p
		prev = id
	}
	m.nodeOrder = sortedIDs(m.nodes)
	return m
}

// TestFixTreeAsByWalking checks that the cycle and depth fixes decide as
// walking every node's ancestors on each pass does, on random trees with
// cycles, orphans and chains deeper than maxDepth.
func TestFixTreeAsByWalking(t *testing.T) {
	rounds := 150
	if testing.Short() {
		rounds = 30
	}
	kinds := map[ConflictKind]int{}
	for seed := range uint64(rounds) {
		fast, slow := randomTree(seed), randomTree(seed)
		fast.fixTree()
		root := RootID
		for _, id := range slow.nodeOrder {
			n := slow.nodes[id]
			if n.kind != string(KindRoot) && n.parent != nil && slow.nodes[*n.parent] == nil {
				slow.modify(n).parent = &root
				slow.conflict(ConflictOrphaned, id)
			}
		}
		fixTreeByWalking(slow)
		slow.fixNames()
		if !reflect.DeepEqual(fast.conflicts, slow.conflicts) {
			t.Fatalf("seed %d: conflicts %v, want %v", seed, fast.conflicts, slow.conflicts)
		}
		for _, c := range fast.conflicts {
			kinds[c.Kind]++
		}
		for _, id := range fast.nodeOrder {
			x, y := fast.nodes[id], slow.nodes[id]
			if !sameID(x.parent, y.parent) || x.name != y.name || x.changeCount != y.changeCount {
				t.Fatalf("seed %d: node %v differs", seed, id)
			}
		}
	}
	t.Logf("conflicts: %v", kinds)
	for _, k := range []ConflictKind{ConflictOrphaned, ConflictCycle, ConflictTooDeep, ConflictRenamed} {
		if kinds[k] == 0 {
			t.Fatalf("no %v conflicts", k)
		}
	}
}

// A write after a version string beyond int64 continues it as digits, as in
// Dart.
func TestWriteAfterAHugeVersionString(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	ok(t, c.SetKeepCopies(ctx, f, KeepAll))
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("1")), WithMediaType("text/plain")))
	if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET version = '99999999999999999999'"); err != nil {
		t.Fatal(err)
	}
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("2")), WithMediaType("text/plain")))
	vs := get[[]Version](t)(c.Versions(ctx, f))
	if got := vs[len(vs)-1].Label; got != "100000000000000000000" {
		t.Fatal(got)
	}
}

// A merge sets its guard triggers aside and puts them back: if one is missing
// it fails instead of putting back fewer.
func TestMergeWithAGuardMissingFails(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, at("base.amqhora")))
	x := copyOf(t, ctx, c, at("x.amqhora"))
	ok(t, c.Close())
	get[ID](t)(x.CreateFile(ctx, RootID, "a.txt"))
	y := copyOf(t, ctx, x, at("y.amqhora"))
	get[ID](t)(x.CreateFile(ctx, RootID, "b.txt"))
	_, err := y.conn.ExecContext(ctx, "DROP TRIGGER "+mergeGuards[len(mergeGuards)-1])
	ok(t, err)
	if _, err := y.Merge(ctx, x); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
}

// A signature in both copies with the same ID but different rows: the merge
// chooses by data, not by side. The row whose payload matches the merged
// version wins in both directions, and merging again changes nothing.
func TestMergeKeepsTheIntactRowOfASignatureInBothCopies(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	v := get[ID](t)(c.Write(ctx, f, Bytes([]byte("abc")), WithMediaType("text/plain")))
	sid := get[ID](t)(c.Signatures().SignVersion(ctx, f, v, ed25519.NewKeyFromSeed(make([]byte, 32)), "signer"))
	want := get[[]Signature](t)(c.Signatures().All(ctx))
	for _, intactInto := range []bool{true, false} {
		t.Run(fmt.Sprintf("intact into: %v", intactInto), func(t *testing.T) {
			intact := copyOf(t, ctx, c, at(fmt.Sprintf("intact-%v.amqhora", intactInto)))
			damaged := copyOf(t, ctx, c, at(fmt.Sprintf("damaged-%v.amqhora", intactInto)))
			_, err := damaged.conn.ExecContext(ctx, "UPDATE signatures SET payload = CAST(x'ff' || payload AS BLOB) WHERE id = ?", sid[:])
			ok(t, err)
			into, from := intact, damaged
			if !intactInto {
				into, from = damaged, intact
			}
			if conflicts := get[[]Conflict](t)(into.Merge(ctx, from)); len(conflicts) != 0 {
				t.Fatalf("conflicts %v", conflicts)
			}
			if got := get[[]Signature](t)(into.Signatures().All(ctx)); !reflect.DeepEqual(got, want) {
				t.Fatalf("signatures %+v, want %+v", got, want)
			}
			changes := totalChanges(t, ctx, into)
			if conflicts := get[[]Conflict](t)(into.Merge(ctx, from)); len(conflicts) != 0 {
				t.Fatalf("conflicts merging again %v", conflicts)
			}
			if n := totalChanges(t, ctx, into); n != changes {
				t.Fatalf("merging again changed %d rows", n-changes)
			}
		})
	}
}

// rawValue returns the SQLite type and hex bytes of the value a query selects.
func rawValue(t *testing.T, ctx context.Context, c *Container, query string, args ...any) string {
	t.Helper()
	var kind, hex string
	ok(t, c.conn.QueryRowContext(ctx, "SELECT typeof(v), hex(v) FROM ("+query+")", args...).Scan(&kind, &hex))
	return kind + " " + hex
}

// The values a merge only compares and copies (a node's role, node property
// values, a signature's signer, a key's label and kdf_params) need not be
// UTF-8: they arrive byte for byte, in both directions (decision G1).
func TestMergeCopiesOpaqueValuesByteForByte(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory, withArgon2(8, 1)))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	v := get[ID](t)(c.Write(ctx, f, Bytes([]byte("abc")), WithMediaType("text/plain")))
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	bad := "CAST(x'61ff' AS TEXT)"
	for i, tc := range []struct {
		name   string
		damage func(b *Container) error // on the copy merged in
		query  string                   // selects the value as v
	}{
		{"role", func(b *Container) error {
			_, err := b.conn.ExecContext(ctx, "UPDATE nodes SET role = "+bad+", changed_at = changed_at + 1000 WHERE id = ?", f[:])
			return err
		}, "SELECT role AS v FROM nodes WHERE id = x'" + f.Hex() + "'"},
		{"node property value", func(b *Container) error {
			_, err := b.conn.ExecContext(ctx, "INSERT INTO node_properties VALUES (?, 'k', "+bad+")", f[:])
			return err
		}, "SELECT value AS v FROM node_properties"},
		{"signer", func(b *Container) error {
			if _, err := b.Signatures().SignVersion(ctx, f, v, ed25519.NewKeyFromSeed(make([]byte, 32)), "s"); err != nil {
				return err
			}
			_, err := b.conn.ExecContext(ctx, "UPDATE signatures SET signer = "+bad)
			return err
		}, "SELECT signer AS v FROM signatures"},
		{"label", func(b *Container) error {
			_, err := b.conn.ExecContext(ctx, "UPDATE encryption_keys SET label = "+bad)
			return err
		}, "SELECT label AS v FROM encryption_keys"},
		{"kdf_params", func(b *Container) error {
			if _, err := b.Encryption().AddPassword(ctx, "pw2", "second"); err != nil {
				return err
			}
			_, err := b.conn.ExecContext(ctx, "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, "+
				"length(kdf_params) - 1) || ', \"x\": \"' || "+bad+" || '\"}' WHERE label = 'second'")
			return err
		}, "SELECT kdf_params AS v FROM encryption_keys WHERE label = 'second'"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			a := copyOf(t, ctx, c, at(fmt.Sprintf("a%d.amqhora", i)), withArgon2(8, 1))
			b := copyOf(t, ctx, c, at(fmt.Sprintf("b%d.amqhora", i)), withArgon2(8, 1))
			ok(t, a.Encryption().Unlock(ctx, "pw"))
			ok(t, b.Encryption().Unlock(ctx, "pw"))
			ok(t, tc.damage(b))
			want := rawValue(t, ctx, b, tc.query)
			get[[]Conflict](t)(a.Merge(ctx, b))
			if got := rawValue(t, ctx, a, tc.query); got != want {
				t.Fatalf("merged in: %s, want %s", got, want)
			}
			// and the other way: the damaged copy takes the intact one in
			r := copyOf(t, ctx, c, at(fmt.Sprintf("r%d.amqhora", i)), withArgon2(8, 1))
			ok(t, r.Encryption().Unlock(ctx, "pw"))
			get[[]Conflict](t)(b.Merge(ctx, r))
			if got := rawValue(t, ctx, b, tc.query); got != want {
				t.Fatalf("kept: %s, want %s", got, want)
			}
		})
	}
}

// The same key row with different labels: the larger label by bytes wins in
// both directions (no label is smallest), and merging again writes nothing.
func TestMergeKeepsTheLargerKeyLabelInBothDirections(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory, withArgon2(8, 1)))
	defer c.Close()
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	for i, tc := range []struct{ x, y, want string }{
		{"'a'", "'b'", "text 62"},
		{"'b'", "'ab'", "text 62"},
		{"NULL", "''", "text "},
		{"CAST(x'ff' AS TEXT)", "'z'", "text FF"},
	} {
		for _, flip := range []bool{false, true} {
			a := copyOf(t, ctx, c, at(fmt.Sprintf("a%d%v.amqhora", i, flip)), withArgon2(8, 1))
			b := copyOf(t, ctx, c, at(fmt.Sprintf("b%d%v.amqhora", i, flip)), withArgon2(8, 1))
			ok(t, a.Encryption().Unlock(ctx, "pw"))
			ok(t, b.Encryption().Unlock(ctx, "pw"))
			lx, ly := tc.x, tc.y
			if flip {
				lx, ly = ly, lx
			}
			_, err := a.conn.ExecContext(ctx, "UPDATE encryption_keys SET label = "+lx)
			ok(t, err)
			_, err = b.conn.ExecContext(ctx, "UPDATE encryption_keys SET label = "+ly)
			ok(t, err)
			get[[]Conflict](t)(a.Merge(ctx, b))
			if got := strings.ToLower(rawValue(t, ctx, a, "SELECT label AS v FROM encryption_keys")); got != strings.ToLower(tc.want) {
				t.Fatalf("%s %s flip %v: %s, want %s", tc.x, tc.y, flip, got, tc.want)
			}
			changes := totalChanges(t, ctx, a)
			get[[]Conflict](t)(a.Merge(ctx, b))
			if n := totalChanges(t, ctx, a); n != changes {
				t.Fatalf("%s %s flip %v: merging again changed %d rows", tc.x, tc.y, flip, n-changes)
			}
		}
	}
}

// A version tombstone whose node_id is not 16 bytes is damage wherever it is
// read, merging in either direction included (decision G4).
func TestTombstoneWithAShortNodeIDIsCorrupt(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	_, err := b.conn.ExecContext(ctx, "INSERT INTO tombstones VALUES (x'0b000000000000000000000000000001', 'version', x'0102', '1')")
	ok(t, err)
	if _, err := a.Merge(ctx, b); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("merging it in: %v", err)
	}
	if _, err := b.Merge(ctx, a); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("merging into it: %v", err)
	}
	// the dump shows it as stored, as every implementation does
	if d := get[idump.Dump](t)(b.dumpView(ctx)); *d.Tombstones[0].Node != "0102" {
		t.Fatalf("dump: %v", *d.Tombstones[0].Node)
	}
}

// fixTreeByWalking is the oracle for fixTree: it moves the nodes on cycles,
// then those too deep, to the root, one per pass, walking every node's
// ancestors on each pass, as the model does. It takes quadratic time or
// worse.
func fixTreeByWalking(m *mergeResult) {
	root := RootID
	for fuel := len(m.nodes) + 1; fuel > 0; fuel-- {
		var found *ID
		var up []ID
		for _, id := range m.nodeOrder {
			if a := ancestors(m, id); slices.Contains(a, id) {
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
			if a := ancestors(m, id); len(a) > maxDepth {
				found = true
				for _, i := range append([]ID{id}, a...) {
					if len(ancestors(m, i)) >= 2 {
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
}

// ancestors returns every node above id.
func ancestors(m *mergeResult, id ID) []ID {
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

// Merge reads the other copy in one snapshot: a purge of the other file by
// another connection while the merge runs cannot leave it with a version
// whose content has no chunks. The purge waits for the merge to end.
func TestMergeReadsTheOtherCopyInOneSnapshot(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	get[ID](t)(b.Write(ctx, f, Bytes([]byte("only in b")), WithMediaType("text/plain")))
	purger := get[*Container](t)(Open(ctx, at("b.amqhora")))
	defer purger.Close()
	purged := make(chan error, 1)
	mergeHook = func() {
		mergeHook = nil
		go func() {
			err := purger.Trash().Delete(ctx, f)
			if err == nil {
				err = purger.Trash().Purge(ctx, f)
			}
			if err == nil {
				err = purger.Maintenance().CollectGarbage(ctx)
			}
			purged <- err
		}()
		// without one snapshot the purge ends here, before the merge writes
		select {
		case err := <-purged:
			purged <- err
		case <-time.After(300 * time.Millisecond):
		}
	}
	defer func() { mergeHook = nil }()
	get[[]Conflict](t)(a.Merge(ctx, b))
	ok(t, <-purged)
	if got := string(get[[]byte](t)(a.Read(ctx, f))); got != "only in b" {
		t.Fatalf("read %q", got)
	}
	if problems := get[[]Problem](t)(a.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems %v", problems)
	}
}

// A blob the merge would copy whose chunks are incomplete in the other copy
// is refused before anything is written.
func TestMergeRefusesABlobWithMissingChunks(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	get[ID](t)(b.Write(ctx, f, Bytes([]byte("only in b")), WithMediaType("text/plain")))
	damage(t, ctx, b, "DELETE FROM blob_chunks")
	before := totalChanges(t, ctx, a)
	if _, err := a.Merge(ctx, b); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
	if totalChanges(t, ctx, a) != before {
		t.Fatal("a failed merge wrote")
	}
}
