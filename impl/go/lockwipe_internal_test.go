package amqhora

import (
	"bytes"
	"context"
	"testing"
)

// Lock wipes and forgets the data key even when the check for a stale key
// fails; IsUnlocked then reports the key it holds.
func TestLockWipesWhenTheStaleCheckFails(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory, WithArgon2(8, 1)))
	defer c.Close()
	get[ID](t)(c.Encryption().AddKey(ctx, bytes.Repeat([]byte{1}, DataKeySize), ""))
	held := c.key
	// the stale check's query now fails
	if _, err := c.conn.ExecContext(ctx, "ALTER TABLE encryption_keys RENAME TO x_keys"); err != nil {
		t.Fatal(err)
	}
	if !c.Encryption().IsUnlocked() {
		t.Fatal("IsUnlocked is false while the key is held")
	}
	c.Encryption().Lock()
	if c.key != nil {
		t.Fatal("Lock kept the key")
	}
	if !bytes.Equal(held.key, make([]byte, DataKeySize)) || !bytes.Equal(held.seal, make([]byte, 32)) {
		t.Fatal("Lock did not wipe the key")
	}
	if c.Encryption().IsUnlocked() {
		t.Fatal("IsUnlocked after Lock")
	}
}

// firstOnlyRandom fills the first buffer it is given with ones and keeps it,
// then fails.
type firstOnlyRandom struct{ first []byte }

func (r *firstOnlyRandom) Read(p []byte) (int, error) {
	if r.first != nil {
		return 0, errRandom
	}
	r.first = p
	for i := range p {
		p[i] = 1
	}
	return len(p), nil
}

// newDataKey wipes the key it drew if drawing its key ID fails.
func TestNewDataKeyWipesOnError(t *testing.T) {
	ctx := context.Background()
	random := &firstOnlyRandom{}
	c := get[*Container](t)(Create(ctx, Memory, WithRandom(random)))
	defer c.Close()
	if _, err := c.Encryption().AddKey(ctx, bytes.Repeat([]byte{1}, DataKeySize), ""); err == nil {
		t.Fatal("AddKey without random bytes")
	}
	if len(random.first) != DataKeySize || !bytes.Equal(random.first, make([]byte, DataKeySize)) {
		t.Fatalf("the drawn key is kept: %x", random.first)
	}
}
