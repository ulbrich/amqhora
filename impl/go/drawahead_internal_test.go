package amqhora

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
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

// AddPassword and Rekey derive a password's key before the write lock, from
// the salt drawn at the same place of the random source as before; if the
// salt drawn in the transaction is another, the key is derived again.
func TestPasswordIsDerivedBeforeTheWriteLock(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	random := &streamRandom{}
	c, err := Create(ctx, path, WithArgon2(8, 1), WithRandom(random))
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
	var during func()
	beforeDerive = func() {
		derived++
		// another connection can write while the key is derived
		if _, err := other.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
			locked++
			return
		}
		if during != nil {
			during()
			during = nil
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
	// data key (if newKey), the salt and the nonce of the wrapping, then
	// nonces nonces; shift bytes drawn in between move the salt
	step := func(name string, newKey bool, nonces, shift, derivations int, op func() error) {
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
		offset := shift
		for _, n := range want {
			offset += n
		}
		want = append(want, saltSize, 24)
		for range nonces {
			want = append(want, 24)
		}
		if derivations == 1 && !slices.Equal(random.sizes[from:], want) {
			t.Errorf("%s: random calls %v, want %v", name, random.sizes[from:], want)
		}
		if got := salt(); !bytes.Equal(got, streamAt(start+offset, saltSize)) {
			t.Errorf("%s: salt %x is not the stream at %d", name, got, offset)
		}
		// a second derivation, after a change, is in the transaction
		if derived != derivations || locked != derivations-1 {
			t.Errorf("%s: %d derivations (want %d), %d under the write lock", name, derived, derivations, locked)
		}
	}

	step("first AddPassword", true, 0, 0, 1, func() error { _, err := c.Encryption().AddPassword(ctx, "one", ""); return err })
	step("second AddPassword", false, 0, 0, 1, func() error { _, err := c.Encryption().AddPassword(ctx, "two", ""); return err })

	// sealed: a name, content of one chunk, a comment, an author, a preview
	file := must[ID](t)(c.CreateFile(ctx, RootID, "f"))
	must[ID](t)(c.Write(ctx, file, []byte("content"), "text/plain", WithComment("c"), WithAuthor("b")))
	png := append([]byte("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR"), make([]byte, 40)...)
	if err := c.Previews().Set(ctx, file, png, 64); err != nil {
		t.Fatal(err)
	}
	if err := c.Encryption().Seal(ctx, file); err != nil {
		t.Fatal(err)
	}
	step("Rekey", true, 5, 0, 1, func() error { _, err := c.Encryption().RekeyWithPassword(ctx, "three", ""); return err })

	// a byte drawn between the derivation and the lock moves the salt
	during = func() {
		if _, err := c.random.Read(make([]byte, 1)); err != nil {
			t.Fatal(err)
		}
	}
	step("Rekey after a change", true, 5, 1, 2, func() error { _, err := c.Encryption().RekeyWithPassword(ctx, "four", ""); return err })

	beforeDerive = nil
	c.Encryption().Lock()
	if err := c.Encryption().Unlock(ctx, "four"); err != nil {
		t.Fatal(err)
	}
	if got := must[[]byte](t)(c.Read(ctx, file)); string(got) != "content" {
		t.Fatalf("content %q", got)
	}
}

// must is get for tests of this package that are not about merging.
func must[T any](t *testing.T) func(T, error) T { return get[T](t) }
