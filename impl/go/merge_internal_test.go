package amqhora

import (
	"context"
	"crypto/ed25519"
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"
	"reflect"
	"testing"
	"time"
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
			get[ID](t)(c.Write(ctx, f, fmt.Appendf(nil, "%d %d", i, w), "text/plain"))
		}
		ok(t, c.SetPreview(ctx, f, png, 16))
	}
	ok(t, c.Purge(ctx, get[ID](t)(c.CreateFile(ctx, RootID, "gone"))))
	ok(t, c.SetProperty(ctx, "k", "v"))
	ok(t, c.GCBlobs(ctx)) // a merge keeps only content a version uses
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	before := totalChanges(t, ctx, a)
	dump := get[Dump](t)(a.Dump(ctx))
	if conflicts := get[[]Conflict](t)(a.Merge(ctx, a)); len(conflicts) != 0 {
		t.Fatalf("merging with itself: %v", conflicts)
	}
	if conflicts := get[[]Conflict](t)(a.Merge(ctx, b)); len(conflicts) != 0 {
		t.Fatalf("merging an identical copy: %v", conflicts)
	}
	if after := totalChanges(t, ctx, a); after != before {
		t.Fatalf("%d rows written", after-before)
	}
	if after := get[Dump](t)(a.Dump(ctx)); !reflect.DeepEqual(after, dump) {
		t.Fatal("the dump changed")
	}
}

func TestMergeEditedCopiesAndReopen(t *testing.T) {
	ctx, at := mergeFixture(t)
	argon := WithArgon2(8, 1)
	c := get[*Container](t)(Create(ctx, at("base.amqhora"), argon))
	get[ID](t)(c.AddPassword(ctx, "pw", ""))
	f := get[ID](t)(c.CreateFile(ctx, RootID, "notes.md", SealedName()))
	get[ID](t)(c.Write(ctx, f, []byte("base"), "text/markdown", Sealed()))
	folder := get[ID](t)(c.CreateFolder(ctx, RootID, "Plain"))
	x := copyOf(t, ctx, c, at("x.amqhora"), argon)
	y := copyOf(t, ctx, c, at("y.amqhora"), argon) // stays locked
	ok(t, c.Close())
	ok(t, x.Unlock(ctx, "pw"))
	get[ID](t)(x.Write(ctx, f, []byte("from X"), "text/markdown", Sealed()))
	get[ID](t)(x.CreateFile(ctx, folder, "a.txt"))
	get[ID](t)(y.CreateFile(ctx, folder, "a.txt"))

	conflicts := get[[]Conflict](t)(y.Merge(ctx, x))
	if len(conflicts) != 1 || conflicts[0].Kind != ConflictRenamed || conflicts[0].Kind.String() != "renamed" {
		t.Fatalf("conflicts: %v", conflicts)
	}
	if !y.IsUnlocked() {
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
	ok(t, z.Unlock(ctx, "pw"))
	if problems := get[[]Problem](t)(z.Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems)
	}
}

func TestMergeKeyErrors(t *testing.T) {
	ctx, at := mergeFixture(t)
	argon := WithArgon2(8, 1)
	c := get[*Container](t)(Create(ctx, Memory, argon))
	defer c.Close()
	a := copyOf(t, ctx, c, at("a.amqhora"), argon)
	b := copyOf(t, ctx, c, at("b.amqhora"), argon)
	get[ID](t)(a.AddPassword(ctx, "pw", ""))
	a.Lock()
	if _, err := b.Merge(ctx, a); !errors.Is(err, ErrLocked) {
		t.Fatalf("both locked: %v", err)
	}
	get[ID](t)(b.AddPassword(ctx, "pw", "")) // a data key of its own
	if _, err := b.Merge(ctx, a); !errors.Is(err, ErrWrongKey) {
		t.Fatalf("two data keys: %v", err)
	}
	ok(t, a.Unlock(ctx, "pw"))
	b.Lock()
	if _, err := b.Merge(ctx, a); !errors.Is(err, ErrWrongKey) {
		t.Fatalf("two data keys: %v", err)
	}
	if b.IsUnlocked() {
		t.Fatal("a failed merge left b unlocked")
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
	ok(t, b.Purge(ctx, g))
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
	get[ID](t)(b.Write(ctx, f, []byte("abc"), "text/plain"))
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
	v := get[ID](t)(c.Write(ctx, f, []byte("abc"), "text/plain"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	sid := get[ID](t)(b.SignVersion(ctx, f, v, ed25519.NewKeyFromSeed(make([]byte, 32)), ""))
	_, err := b.conn.ExecContext(ctx, "UPDATE signatures SET payload = x'ff'")
	ok(t, err)
	conflicts := get[[]Conflict](t)(a.Merge(ctx, b))
	if want := []Conflict{{ConflictUnsigned, sid}}; !reflect.DeepEqual(conflicts, want) {
		t.Fatalf("conflicts %v, want %v", conflicts, want)
	}
	if sigs := get[[]Signature](t)(a.Signatures(ctx)); len(sigs) != 0 {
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
		get[ID](t)(side.Write(ctx, f, fmt.Appendf(nil, "%d new", i), "text/plain"))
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
	if problems := get[[]Problem](t)(a.Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems[:min(3, len(problems))])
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
	get[ID](t)(c.Write(ctx, f, []byte("1"), "text/plain"))
	if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET version = '99999999999999999999'"); err != nil {
		t.Fatal(err)
	}
	get[ID](t)(c.Write(ctx, f, []byte("2"), "text/plain"))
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
	v := get[ID](t)(c.Write(ctx, f, []byte("abc"), "text/plain"))
	sid := get[ID](t)(c.SignVersion(ctx, f, v, ed25519.NewKeyFromSeed(make([]byte, 32)), "signer"))
	want := get[[]Signature](t)(c.Signatures(ctx))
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
			if got := get[[]Signature](t)(into.Signatures(ctx)); !reflect.DeepEqual(got, want) {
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
