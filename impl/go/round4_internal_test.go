package amqhora

import (
	"bytes"
	"context"
	"errors"
	"io"
	"testing"
)

// A connection whose data key another connection has rekeyed away forgets
// it and fails with LOCKED (SPECIFICATION 2.11): it never seals with a key
// that no wrapping holds, nor reports a sealed value as CORRUPT.
func TestStaleDataKeyIsLocked(t *testing.T) {
	ctx, at := mergeFixture(t)
	argon := WithArgon2(8, 1)
	path := at("x.amqhora")
	keyOf := func(b byte) []byte { return bytes.Repeat([]byte{b}, DataKeySize) }
	a := get[*Container](t)(Create(ctx, path, argon))
	defer a.Close()
	get[ID](t)(a.Encryption().AddKey(ctx, keyOf(1), ""))
	f := get[ID](t)(a.CreateFile(ctx, RootID, "f"))
	sealedName := get[ID](t)(a.CreateFile(ctx, RootID, "hidden", SealedName()))
	b := get[*Container](t)(Open(ctx, path, argon))
	defer b.Close()
	ok(t, b.Encryption().UnlockWithKey(ctx, keyOf(1)))

	// rekey on b, then a writes sealed content
	get[ID](t)(b.Encryption().RekeyWithKey(ctx, keyOf(2), ""))
	before := totalChanges(t, ctx, a)
	if _, err := a.Write(ctx, f, []byte("secret"), "text/plain", Sealed()); !errors.Is(err, ErrLocked) {
		t.Fatalf("write with a stale key: %v", err)
	}
	if a.Encryption().IsUnlocked() {
		t.Fatal("a still holds the stale key")
	}
	if totalChanges(t, ctx, a) != before {
		t.Fatal("the failed write wrote")
	}
	if vs := get[[]Version](t)(b.Versions(ctx, f)); len(vs) != 0 {
		t.Fatalf("%d versions stored", len(vs))
	}
	fresh := get[*Container](t)(Open(ctx, path, argon))
	defer fresh.Close()
	if err := fresh.Encryption().UnlockWithKey(ctx, keyOf(1)); !errors.Is(err, ErrWrongKey) {
		t.Fatalf("the old secret: %v", err)
	}
	ok(t, fresh.Encryption().UnlockWithKey(ctx, keyOf(2)))
	if p := get[string](t)(fresh.PathOf(ctx, sealedName)); p != "hidden" {
		t.Fatalf("path %q", p)
	}

	// add_password and add_key after a rekey
	ok(t, a.Encryption().UnlockWithKey(ctx, keyOf(2)))
	get[ID](t)(b.Encryption().RekeyWithKey(ctx, keyOf(3), ""))
	if _, err := a.Encryption().AddPassword(ctx, "pw", ""); !errors.Is(err, ErrLocked) {
		t.Fatalf("add_password with a stale key: %v", err)
	}
	ok(t, a.Encryption().UnlockWithKey(ctx, keyOf(3)))
	get[ID](t)(b.Encryption().RekeyWithKey(ctx, keyOf(4), ""))
	if _, err := a.Encryption().AddKey(ctx, keyOf(9), ""); !errors.Is(err, ErrLocked) {
		t.Fatalf("add_key with a stale key: %v", err)
	}

	// a read of a sealed name: locked, not corrupt
	ok(t, a.Encryption().UnlockWithKey(ctx, keyOf(4)))
	get[ID](t)(b.Encryption().RekeyWithKey(ctx, keyOf(5), ""))
	if _, err := a.PathOf(ctx, sealedName); !errors.Is(err, ErrLocked) {
		t.Fatalf("path with a stale key: %v", err)
	}

	// merge: a's stale key does not open the other copy
	ok(t, a.Encryption().UnlockWithKey(ctx, keyOf(5)))
	get[ID](t)(b.Encryption().RekeyWithKey(ctx, keyOf(6), ""))
	other := copyOf(t, ctx, b, at("other.amqhora"), argon)
	before = totalChanges(t, ctx, a)
	if _, err := a.Merge(ctx, other); !errors.Is(err, ErrLocked) {
		t.Fatalf("merge with a stale key: %v", err)
	}
	if a.Encryption().IsUnlocked() || totalChanges(t, ctx, a) != before {
		t.Fatal("the failed merge left a key or wrote")
	}
}

// Node and Version open sealed names, comments and authors in the
// transaction that checks for a stale key: after a rekey by another
// connection between lock's own check and the read, they forget the key and
// read the values as while locked, never as CORRUPT.
func TestStaleKeyBetweenLockAndRead(t *testing.T) {
	ctx, at := mergeFixture(t)
	argon := WithArgon2(8, 1)
	path := at("x.amqhora")
	keyOf := func(b byte) []byte { return bytes.Repeat([]byte{b}, DataKeySize) }
	a := get[*Container](t)(Create(ctx, path, argon))
	defer a.Close()
	get[ID](t)(a.Encryption().AddKey(ctx, keyOf(1), ""))
	hidden := get[ID](t)(a.CreateFile(ctx, RootID, "hidden", SealedName()))
	v := get[ID](t)(a.Write(ctx, hidden, []byte("secret"), "text/plain", Sealed(),
		WithComment("a comment"), WithAuthor("Jane")))
	b := get[*Container](t)(Open(ctx, path, argon))
	defer b.Close()
	ok(t, b.Encryption().UnlockWithKey(ctx, keyOf(1)))
	next := byte(2)
	rekeyAfterCheck := func() {
		afterStaleCheckHook = func() {
			afterStaleCheckHook = nil
			get[ID](t)(b.Encryption().RekeyWithKey(ctx, keyOf(next), ""))
		}
	}
	defer func() { afterStaleCheckHook = nil }()

	rekeyAfterCheck()
	n, err := a.Node(ctx, hidden)
	if err != nil {
		t.Fatalf("node with a key gone stale after the check: %v", err)
	}
	if n.Name != "" || a.Encryption().IsUnlocked() {
		t.Fatalf("name %q read with a stale key", n.Name)
	}

	ok(t, a.Encryption().UnlockWithKey(ctx, keyOf(next)))
	next++
	rekeyAfterCheck()
	got, err := a.Version(ctx, v)
	if err != nil {
		t.Fatalf("version with a key gone stale after the check: %v", err)
	}
	if got.Comment != "" || got.CreatedBy != "" || a.Encryption().IsUnlocked() {
		t.Fatalf("comment %q, author %q read with a stale key", got.Comment, got.CreatedBy)
	}
}

// Merge on a closed container is ErrClosed, also with itself or nil; nil
// as the other copy is ErrInvalidArgument.
func TestMergeClosedOrNil(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory))
	if _, err := c.Merge(ctx, nil); !errors.Is(err, ErrInvalidArgument) {
		t.Fatalf("nil: %v", err)
	}
	ok(t, c.Close())
	if _, err := c.Merge(ctx, c); !errors.Is(err, ErrClosed) {
		t.Fatalf("itself after close: %v", err)
	}
	if _, err := c.Merge(ctx, nil); !errors.Is(err, ErrClosed) {
		t.Fatalf("nil after close: %v", err)
	}
}

// A chunk of the other copy whose data does not have its size is CORRUPT
// in the checks of a merge.
func TestMergeRefusesAChunkOfTheWrongLength(t *testing.T) {
	ctx, at := mergeFixture(t)
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	a := copyOf(t, ctx, c, at("a.amqhora"))
	b := copyOf(t, ctx, c, at("b.amqhora"))
	get[ID](t)(b.Write(ctx, f, []byte("only in b, stored raw"), "text/plain"))
	damage(t, ctx, b, "UPDATE blob_chunks SET data = substr(data, 1, 3)")
	before := totalChanges(t, ctx, a)
	if _, err := a.Merge(ctx, b); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
	if totalChanges(t, ctx, a) != before {
		t.Fatal("a failed merge wrote")
	}
}

// panickingRandom gives bytes until its budget of reads is spent, then panics.
type panickingRandom struct{ reads int }

func (r *panickingRandom) Read(p []byte) (int, error) {
	if r.reads == 0 {
		panic("random source")
	}
	r.reads--
	for i := range p {
		p[i] = 0x5a
	}
	return len(p), nil
}

// A panic after a new data key was drawn wipes it: the first AddKey and a
// rekey.
func TestPanicWipesANewDataKey(t *testing.T) {
	ctx := context.Background()
	var made []*dataKey
	newKeyHook = func(k *dataKey) { made = append(made, k) }
	defer func() { newKeyHook = nil }()
	wiped := func(k *dataKey) bool {
		for _, b := range [][]byte{k.key, k.seal, k.name, k.content} {
			if !bytes.Equal(b, make([]byte, len(b))) {
				return false
			}
		}
		return true
	}
	expectPanic := func(f func()) {
		t.Helper()
		defer func() {
			if recover() == nil {
				t.Fatal("no panic")
			}
		}()
		f()
	}

	// the data key and its ID, then the nonce of the wrapping panics
	random := &panickingRandom{reads: 2}
	c := get[*Container](t)(Create(ctx, Memory, WithRandom(io.Reader(random))))
	defer c.Close()
	expectPanic(func() { _, _ = c.Encryption().AddKey(ctx, bytes.Repeat([]byte{1}, DataKeySize), "") })
	if len(made) != 1 || !wiped(made[0]) || c.Encryption().IsUnlocked() {
		t.Fatal("the first key survived a panic")
	}

	random.reads = 3
	get[ID](t)(c.Encryption().AddKey(ctx, bytes.Repeat([]byte{1}, DataKeySize), ""))
	random.reads = 2
	expectPanic(func() { _, _ = c.Encryption().RekeyWithKey(ctx, bytes.Repeat([]byte{2}, DataKeySize), "") })
	if len(made) != 3 || !wiped(made[2]) || wiped(made[1]) || c.key != made[1] {
		t.Fatal("the rekey's new key survived a panic, or the old one is gone")
	}
}

// A version whose blob row is missing is CORRUPT for a read and a streamed
// read, not a raw "no rows" error of database/sql.
func TestMissingBlobRowIsCorrupt(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	get[ID](t)(c.Write(ctx, f, []byte("content"), "text/plain"))
	damage(t, ctx, c, "DELETE FROM blob_chunks", "DELETE FROM blobs")
	if _, err := c.Read(ctx, f); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("read: %v", err)
	}
	if _, err := c.OpenReader(ctx, f); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("open_reader: %v", err)
	}
}
