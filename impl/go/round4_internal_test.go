package amqhora

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/chacha20poly1305"
)

// A connection whose data key another connection has rekeyed away forgets
// it and fails with LOCKED (SPECIFICATION 2.11): it never seals with a key
// that no wrapping holds, nor reports a sealed value as CORRUPT.
func TestStaleDataKeyIsLocked(t *testing.T) {
	ctx, at := mergeFixture(t)
	argon := withArgon2(8, 1)
	path := at("x.amqhora")
	keyOf := func(b byte) []byte { return bytes.Repeat([]byte{b}, DataKeySize) }
	a := get[*Container](t)(Create(ctx, path, argon))
	defer a.Close()
	get[ID](t)(a.Encryption().AddKey(ctx, keyOf(1), ""))
	f := get[ID](t)(a.CreateFile(ctx, RootID, "f"))
	sealedName := get[ID](t)(a.CreateFile(ctx, RootID, "hidden", WithSealedName()))
	b := get[*Container](t)(Open(ctx, path, argon))
	defer b.Close()
	ok(t, b.Encryption().UnlockWithKey(ctx, keyOf(1)))

	// rekey on b, then a writes sealed content
	get[ID](t)(b.Encryption().RekeyWithKey(ctx, keyOf(2), ""))
	before := totalChanges(t, ctx, a)
	if _, err := a.Write(ctx, f, Bytes([]byte("secret")), WithMediaType("text/plain"),
		WithSealing(SealingSealed)); !errors.Is(err, ErrLocked) {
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
	argon := withArgon2(8, 1)
	path := at("x.amqhora")
	keyOf := func(b byte) []byte { return bytes.Repeat([]byte{b}, DataKeySize) }
	a := get[*Container](t)(Create(ctx, path, argon))
	defer a.Close()
	get[ID](t)(a.Encryption().AddKey(ctx, keyOf(1), ""))
	hidden := get[ID](t)(a.CreateFile(ctx, RootID, "hidden", WithSealedName()))
	v := get[ID](t)(a.Write(ctx, hidden, Bytes([]byte("secret")), WithMediaType("text/plain"),
		WithSealing(SealingSealed),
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
	get[ID](t)(b.Write(ctx, f, Bytes([]byte("only in b, stored raw")), WithMediaType("text/plain")))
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
	c := get[*Container](t)(Create(ctx, Memory, withRandom(io.Reader(random))))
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
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("content")), WithMediaType("text/plain")))
	damage(t, ctx, c, "DELETE FROM blob_chunks", "DELETE FROM blobs")
	if _, err := c.Read(ctx, f); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("read: %v", err)
	}
	if _, err := c.OpenReader(ctx, f); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("open_reader: %v", err)
	}
}

// panicSwitch is a random source and an ID source that panics while on is
// set.
type panicSwitch struct {
	on  atomic.Bool
	ids *UUIDv7Source
}

func (p *panicSwitch) check() {
	if p.on.Load() {
		panic("a source panicked")
	}
}

func (p *panicSwitch) Read(b []byte) (int, error) {
	p.check()
	return rand.Read(b)
}

func (p *panicSwitch) NextID() ID {
	p.check()
	return p.ids.NextID()
}

// panicSigner is an Ed25519 key whose Sign panics.
type panicSigner struct{ ed25519.PrivateKey }

func (panicSigner) Sign(io.Reader, []byte, crypto.SignerOpts) ([]byte, error) {
	panic("a signer panicked")
}

// sealedNonces gives the nonce of every value sealed with the data key:
// names, comments, authors, content chunks and previews.
func sealedNonces(t *testing.T, c *Container) [][]byte {
	t.Helper()
	var out [][]byte
	for _, query := range []string{
		"SELECT name FROM nodes WHERE typeof(name) = 'blob'",
		"SELECT comment FROM versions WHERE typeof(comment) = 'blob'",
		"SELECT created_by FROM versions WHERE typeof(created_by) = 'blob'",
		"SELECT c.data FROM blob_chunks c JOIN blobs b ON b.hash = c.blob_hash WHERE b.encryption IS NOT NULL",
		"SELECT data FROM previews WHERE encryption IS NOT NULL",
	} {
		rows, err := c.conn.QueryContext(context.Background(), query)
		if err != nil {
			t.Fatal(err)
		}
		for rows.Next() {
			var v []byte
			if err := rows.Scan(&v); err != nil {
				t.Fatal(err)
			}
			out = append(out, v[1+keyIDSize:1+keyIDSize+chacha20poly1305.NonceSizeX])
		}
		if err := rows.Close(); err != nil {
			t.Fatal(err)
		}
	}
	return out
}

// A panic anywhere, in a source, a reader or a signer the container calls,
// inside a transaction or outside, leaves no state behind that changes later
// writes: every value sealed afterwards has a random nonce.
func TestNoZeroNonceAfterAPanic(t *testing.T) {
	ctx := context.Background()
	random := &panicSwitch{ids: NewUUIDv7Source(SystemClock{})}
	ids := &panicSwitch{ids: NewUUIDv7Source(SystemClock{})}
	c := get[*Container](t)(Create(ctx, Memory, withArgon2(8, 1), withRandom(random), withIDSource(ids)))
	defer c.Close()
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	sealed := []VersionOption{WithSealing(SealingSealed), WithComment("c"), WithAuthor("a"),
		WithMediaType("text/plain")}
	fileOpts := []FileOption{WithSealedName(), WithSealing(SealingSealed), WithComment("c"), WithAuthor("a"),
		WithMediaType("text/plain")}
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f", WithSealedName()))
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("v1")), WithMediaType("text/plain")))
	expectPanic := func(what string, f func()) {
		t.Helper()
		defer func() {
			if recover() == nil {
				t.Fatalf("%s did not panic", what)
			}
		}()
		f()
	}
	// in the random source, while sealing in a write transaction
	random.on.Store(true)
	expectPanic("seal", func() { _, _ = c.Write(ctx, f, Bytes([]byte("v2")), sealed...) })
	expectPanic("seal a container", func() { _ = c.Encryption().Seal(ctx, RootID) })
	random.on.Store(false)
	// in the ID source, with the lock held
	ids.on.Store(true)
	expectPanic("ids", func() { _, _ = c.CreateFolder(ctx, RootID, "d", WithSealedName()) })
	ids.on.Store(false)
	// in a reader while content is staged, after the first checks
	expectPanic("streamed CreateFile", func() {
		_, _ = c.CreateFile(ctx, RootID, "g", append([]FileOption{WithContent(Stream(panicReader{}))}, fileOpts...)...)
	})
	expectPanic("streamed Write", func() { _, _ = c.Write(ctx, f, Stream(panicReader{}), sealed...) })
	// in a signer
	_, key, _ := ed25519.GenerateKey(bytes.NewReader(bytes.Repeat([]byte{1}, 64)))
	head := get[Node](t)(c.Node(ctx, f)).Head
	expectPanic("sign", func() { _, _ = c.Signatures().SignVersion(ctx, f, *head, panicSigner{key}, "") })

	g := get[ID](t)(c.CreateFile(ctx, RootID, "g", WithSealedName()))
	get[ID](t)(c.Write(ctx, g, Bytes([]byte("content")), sealed...))
	get[ID](t)(c.Write(ctx, f, Stream(bytes.NewReader([]byte("streamed"))), sealed...))
	get[ID](t)(c.CreateFile(ctx, RootID, "h",
		append([]FileOption{WithContent(Stream(bytes.NewReader([]byte("streamed"))))}, fileOpts...)...))
	if err := c.Previews().Set(ctx, g, []byte("\x89PNG\r\n\x1a\nimage"), 64); err != nil {
		t.Fatal(err)
	}
	get[ID](t)(c.CopyAs(ctx, g, RootID, "g2"))
	if err := c.Encryption().Seal(ctx, RootID); err != nil {
		t.Fatal(err)
	}
	zero := make([]byte, chacha20poly1305.NonceSizeX)
	nonces := sealedNonces(t, c)
	if len(nonces) < 12 {
		t.Fatalf("only %d sealed values", len(nonces))
	}
	for _, n := range nonces {
		if bytes.Equal(n, zero) {
			t.Fatal("a value was sealed with a zero nonce")
		}
	}
	get[ID](t)(c.Encryption().RekeyWithPassword(ctx, "new", ""))
	for _, n := range sealedNonces(t, c) {
		if bytes.Equal(n, zero) {
			t.Fatal("a value was sealed again with a zero nonce")
		}
	}
}
