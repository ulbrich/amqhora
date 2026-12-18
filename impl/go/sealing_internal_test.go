package amqhora

import (
	"bytes"
	"context"
	"errors"
	"testing"
)

// A sealed name that opens but is not UTF-8 is damaged: a rekey fails with
// ErrCorrupt and keeps the old key and the stored name.
func TestRekeyRejectsASealedNameThatIsNotUTF8(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory, withArgon2(8, 1)))
	defer c.Close()
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f", WithSealedName()))
	bad := get[[]byte](t)(c.seal(c.random, sealContext("nodes.name", f[:]), []byte("\xff\xfename")))
	_, err := c.conn.ExecContext(ctx, "UPDATE nodes SET name = ? WHERE id = ?", bad, f[:])
	ok(t, err)
	if _, err := c.Encryption().RekeyWithPassword(ctx, "pw2", ""); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("rekey: %v", err)
	}
	var stored []byte
	ok(t, c.conn.QueryRowContext(ctx, "SELECT name FROM nodes WHERE id = ?", f[:]).Scan(&stored))
	if !bytes.Equal(stored, bad) {
		t.Fatal("the failed rekey changed the name")
	}
	c.Encryption().Lock()
	ok(t, c.Encryption().Unlock(ctx, "pw"))
}
