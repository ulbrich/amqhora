package amqhora

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"path/filepath"
	"slices"
	"testing"
)

// streamRandom returns a fixed stream of bytes and records the size of each
// call.
type streamRandom struct {
	pos   int
	sizes []int
}

func streamAt(pos, n int) []byte {
	b := make([]byte, n)
	for i := range b {
		k := pos + i
		b[i] = byte(k*131 + k>>8 + 1)
	}
	return b
}

func (r *streamRandom) Read(p []byte) (int, error) {
	copy(p, streamAt(r.pos, len(p)))
	r.pos += len(p)
	r.sizes = append(r.sizes, len(p))
	return len(p), nil
}

// AddPassword and Rekey derive a password's key once, without the lock,
// from the salt they draw before the derivation: the random source sees the
// data key (if new), its key ID, the salt and the wrapping's nonce, in this
// order, then the nonces of resealing. What another call draws meanwhile
// comes after the salt; the key is never derived again, nor under the lock.
func TestPasswordIsDerivedOnceWithoutTheLock(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	random := &streamRandom{}
	c, err := Create(ctx, path, withArgon2(8, 1), withRandom(random))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	other, err := sql.Open("sqlite", fileURI(path))
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	other.SetMaxOpenConns(1)

	derived, locked := 0, 0
	var during []func()
	beforeDerive = func() {
		derived++
		// another connection can write while the key is derived
		if _, err := other.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
			locked++
			return
		}
		if len(during) > 0 {
			during[0]()
			during = during[1:]
		}
		if _, err := other.ExecContext(ctx, "COMMIT"); err != nil {
			t.Error(err)
		}
	}
	defer func() { beforeDerive = nil }()

	salt := func() []byte {
		t.Helper()
		var params string
		if err := c.conn.QueryRowContext(ctx, "SELECT kdf_params FROM encryption_keys WHERE kdf = 'argon2id' ORDER BY created_at DESC, id DESC LIMIT 1").
			Scan(&params); err != nil {
			t.Fatal(err)
		}
		var p argon2Params
		if err := json.Unmarshal([]byte(params), &p); err != nil {
			t.Fatal(err)
		}
		return unhex(t, p.Salt)
	}
	// step runs op and checks the calls to the random source: those of the
	// data key (if newKey), the salt, shift bytes drawn by another call
	// during the derivation, the nonce of the wrapping, then nonces nonces
	step := func(name string, newKey bool, nonces, shift int, op func() error) {
		t.Helper()
		start, from := random.pos, len(random.sizes)
		derived, locked = 0, 0
		if err := op(); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		var want []int
		if newKey {
			want = append(want, DataKeySize, keyIDSize)
		}
		offset := 0
		for _, n := range want {
			offset += n
		}
		want = append(want, saltSize)
		for range shift {
			want = append(want, 1)
		}
		want = append(want, 24)
		for range nonces {
			want = append(want, 24)
		}
		if !slices.Equal(random.sizes[from:], want) {
			t.Errorf("%s: random calls %v, want %v", name, random.sizes[from:], want)
		}
		if got := salt(); !bytes.Equal(got, streamAt(start+offset, saltSize)) {
			t.Errorf("%s: salt %x is not the stream at %d", name, got, offset)
		}
		if derived != 1 || locked != 0 {
			t.Errorf("%s: %d derivations (want 1), %d under the write lock (want 0)", name, derived, locked)
		}
	}

	step("first AddPassword", true, 0, 0, func() error { _, err := c.Encryption().AddPassword(ctx, "one", ""); return err })
	step("second AddPassword", false, 0, 0, func() error { _, err := c.Encryption().AddPassword(ctx, "two", ""); return err })

	// sealed: a name, content of one chunk, a comment, an author, a preview
	file := must[ID](t)(c.CreateFile(ctx, RootID, "f"))
	must[ID](t)(c.Write(ctx, file, Bytes([]byte("content")), WithMediaType("text/plain"), WithComment("c"),
		WithAuthor("b")))
	png := append([]byte("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR"), make([]byte, 40)...)
	if err := c.Previews().Set(ctx, file, png, 64); err != nil {
		t.Fatal(err)
	}
	if err := c.Encryption().Seal(ctx, file); err != nil {
		t.Fatal(err)
	}
	step("Rekey", true, 5, 0, func() error { _, err := c.Encryption().RekeyWithPassword(ctx, "three", ""); return err })

	// bytes drawn during the derivation come after the salt
	draw := func() {
		if _, err := c.random.Read(make([]byte, 1)); err != nil {
			t.Fatal(err)
		}
	}
	during = []func(){func() { draw(); draw() }}
	step("Rekey after a change", true, 5, 2, func() error { _, err := c.Encryption().RekeyWithPassword(ctx, "four", ""); return err })
	during = []func(){func() { draw(); draw() }}
	step("AddPassword after a change", false, 0, 2, func() error { _, err := c.Encryption().AddPassword(ctx, "five", ""); return err })

	beforeDerive = nil
	c.Encryption().Lock()
	if err := c.Encryption().Unlock(ctx, "four"); err != nil {
		t.Fatal(err)
	}
	if err := c.Encryption().Unlock(ctx, "five"); err != nil {
		t.Fatal(err)
	}
	if got := must[[]byte](t)(c.Read(ctx, file)); string(got) != "content" {
		t.Fatalf("content %q", got)
	}
}

// The write transaction reads the data key to wrap again: if another
// connection rekeys while AddPassword derives, AddPassword fails with
// ErrLocked and stores nothing; the new key's wrapping is never made with
// the old data key.
func TestAddPasswordRereadsTheDataKey(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	argon := withArgon2(8, 1)
	c := must[*Container](t)(Create(ctx, path, argon))
	defer c.Close()
	must[ID](t)(c.Encryption().AddPassword(ctx, "one", ""))
	other := must[*Container](t)(Open(ctx, path, argon))
	defer other.Close()
	if err := other.Encryption().Unlock(ctx, "one"); err != nil {
		t.Fatal(err)
	}
	beforeDerive = func() {
		beforeDerive = nil
		if _, err := other.Encryption().RekeyWithKey(ctx, bytes.Repeat([]byte{7}, DataKeySize), ""); err != nil {
			t.Error(err)
		}
	}
	defer func() { beforeDerive = nil }()
	if _, err := c.Encryption().AddPassword(ctx, "two", ""); !errors.Is(err, ErrLocked) {
		t.Fatalf("AddPassword after a rekey: %v", err)
	}
	if keys := must[[]KeyInfo](t)(c.Encryption().Keys(ctx)); len(keys) != 1 || keys[0].KDF != "raw" {
		t.Fatalf("keys %v", keys)
	}
}

// must is get for tests of this package that are not about merging.
func must[T any](t *testing.T) func(T, error) T { return get[T](t) }
