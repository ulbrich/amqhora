package amqhora_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

func newSealingContainer(t *testing.T) (*amqhora.Container, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(context.Background(), path, amqhora.WithChunkSize(4),
		amqhoratest.WithArgon2(8, 1)))
	t.Cleanup(func() { c.Close() })
	return c, path
}

func TestCopyOfReadOnlyFile(t *testing.T) {
	ctx := context.Background()
	c, _ := newSealingContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("one")), amqhora.WithMediaType("text/plain")))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("two")), amqhora.WithMediaType("text/plain"),
		amqhora.WithComment("second")))
	check(t, c.SetWritable(ctx, f, false))
	cp := must[amqhora.ID](t)(c.CopyAs(ctx, f, amqhora.RootID, "b.txt"))
	n := must[amqhora.Node](t)(c.Node(ctx, cp))
	if n.Name != "b.txt" || n.IsWritable {
		t.Fatalf("copy %v, writable %v", n, n.IsWritable)
	}
	versions := must[[]amqhora.Version](t)(c.Versions(ctx, cp))
	if len(versions) != 1 || versions[0].Label != "1" || versions[0].Comment != "" {
		t.Fatalf("versions %+v", versions)
	}
	if got := must[[]byte](t)(c.Read(ctx, cp)); string(got) != "two" {
		t.Fatalf("content %q", got)
	}
	if _, err := c.Copy(ctx, f, amqhora.RootID); !errors.Is(err, amqhora.ErrNameTaken) {
		t.Fatalf("got %v", err)
	}
}

func TestSealingRemovesPlainTextFromTheFile(t *testing.T) {
	ctx := context.Background()
	c, path := newSealingContainer(t)
	folder := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Plain folder"))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, folder, "plain-name.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("PLAIN CONTENT")), amqhora.WithMediaType("text/plain"),
		amqhora.WithComment("plain comment")))
	if err := c.Encryption().Seal(ctx, folder); !errors.Is(err, amqhora.ErrNotEncrypted) {
		t.Fatalf("got %v", err)
	}
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	check(t, c.Encryption().Seal(ctx, folder))
	if !must[amqhora.Node](t)(c.Node(ctx, f)).NameSealed {
		t.Fatal("the name is not sealed")
	}
	if got := must[[]byte](t)(c.Read(ctx, f)); string(got) != "PLAIN CONTENT" {
		t.Fatalf("content %q", got)
	}
	if v := must[[]amqhora.Version](t)(c.Versions(ctx, f)); len(v) != 1 || v[0].Comment != "plain comment" || !v[0].Sealed {
		t.Fatalf("versions %+v", v)
	}
	check(t, c.Close())
	raw, err := os.ReadFile(path)
	check(t, err)
	for _, secret := range []string{"PLAIN CONTENT", "Plain folder", "plain-name", "plain comment"} {
		if bytes.Contains(raw, []byte(secret)) {
			t.Errorf("the file still contains %q", secret)
		}
	}
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
	defer c.Close()
	check(t, c.Encryption().Unlock(ctx, "pw"))
	if p := must[string](t)(c.PathOf(ctx, f)); p != "Plain folder/plain-name.txt" {
		t.Fatalf("path %q", p)
	}
}

func TestNewDataKeyLocksOutOldSecrets(t *testing.T) {
	ctx := context.Background()
	c, _ := newSealingContainer(t)
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "old", ""))
	must[amqhora.ID](t)(c.Encryption().AddKey(ctx, make([]byte, 32), ""))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "s", amqhora.WithSealedName()))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("secret")), amqhora.WithMediaType("text/plain"),
		amqhora.WithSealing(amqhora.SealingSealed)))
	must[amqhora.ID](t)(c.Encryption().RekeyWithPassword(ctx, "new", "fresh"))
	if keys := must[[]amqhora.KeyInfo](t)(c.Encryption().Keys(ctx)); len(keys) != 1 || keys[0].Label != "fresh" {
		t.Fatalf("keys %+v", keys)
	}
	if got := must[[]byte](t)(c.Read(ctx, f)); string(got) != "secret" {
		t.Fatalf("content %q", got)
	}
	c.Encryption().Lock()
	if err := c.Encryption().Unlock(ctx, "old"); !errors.Is(err, amqhora.ErrWrongKey) {
		t.Fatalf("old password: %v", err)
	}
	if err := c.Encryption().UnlockWithKey(ctx, make([]byte, 32)); !errors.Is(err, amqhora.ErrWrongKey) {
		t.Fatalf("old key: %v", err)
	}
	check(t, c.Encryption().Unlock(ctx, "new"))
	if p := must[string](t)(c.PathOf(ctx, f)); p != "s" {
		t.Fatalf("path %q", p)
	}
	if got := must[[]byte](t)(c.Read(ctx, f)); string(got) != "secret" {
		t.Fatalf("content %q", got)
	}
	if problems := must[[]amqhora.Problem](t)(c.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems %v", problems)
	}
}

func TestSealedStreamRoundTrip(t *testing.T) {
	ctx := context.Background()
	c, _ := newSealingContainer(t)
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "s"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Stream(strings.NewReader("STAGED SECRET")),
		amqhora.WithMediaType("text/plain"), amqhora.WithSealing(amqhora.SealingSealed)))
	if got := must[[]byte](t)(c.Read(ctx, f)); string(got) != "STAGED SECRET" {
		t.Fatalf("content %q", got)
	}
	empty := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "empty"))
	if _, err := c.OpenReader(ctx, empty, amqhora.ByteRange(0, 1)); err == nil {
		t.Fatal("an end past an empty file reads")
	}
}

// Error messages name nodes by ID, never by name: a name may be sealed.
func TestErrorsDoNotShowNames(t *testing.T) {
	ctx := context.Background()
	c, _ := newSealingContainer(t)
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	const secret = "TOPSECRET"
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, secret+".txt", amqhora.WithSealedName()))
	d := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, secret+"-dir", amqhora.WithSealedName()))
	g := must[amqhora.ID](t)(c.CreateFile(ctx, d, secret+".txt", amqhora.WithSealedName()))
	h := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, secret+"-other", amqhora.WithSealedName()))
	v := must[amqhora.ID](t)(c.Write(ctx, g, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
	errs := map[string]error{}
	_, errs["create taken"] = c.CreateFile(ctx, amqhora.RootID, secret+".txt", amqhora.WithSealedName())
	_, errs["create in file"] = c.CreateFolder(ctx, f, "y")
	_, errs["create invalid"] = c.CreateFile(ctx, amqhora.RootID, secret+"/x")
	errs["rename taken"] = c.Rename(ctx, h, secret+".txt")
	errs["rename invalid"] = c.Rename(ctx, h, secret+"/x")
	errs["move taken"] = c.Move(ctx, g, amqhora.RootID)
	errs["move into file"] = c.Move(ctx, g, f)
	_, errs["copy taken"] = c.Copy(ctx, g, amqhora.RootID)
	_, errs["copy into file"] = c.Copy(ctx, g, f)
	_, errs["node at"] = c.NodeAt(ctx, secret+"-missing")
	errs["flags of folder"] = c.SetWritable(ctx, d, false)
	errs["keep copies of folder"] = c.SetKeepCopies(ctx, d, 1)
	_, errs["read folder"] = c.Read(ctx, d)
	_, errs["version of other"] = c.ReadVersion(ctx, f, v)
	check(t, c.SetWritable(ctx, f, false))
	_, errs["write read-only"] = c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain"),
		amqhora.WithSealing(amqhora.SealingSealed))
	check(t, c.Trash().Delete(ctx, h))
	must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, secret+"-other"))
	errs["restore taken"] = c.Trash().Restore(ctx, h)
	for what, err := range errs {
		if err == nil {
			t.Errorf("%s: no error", what)
		} else if strings.Contains(err.Error(), secret) {
			t.Errorf("%s: the name in the message: %v", what, err)
		}
	}
}

// Only what a copy copies counts for NESTED_TOO_DEEP: soft-deleted
// descendants stay behind.
func TestCopyHeightIgnoresTrash(t *testing.T) {
	ctx := context.Background()
	c, _ := newSealingContainer(t)
	x := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "x"))
	y := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "y"))
	parent := x
	var first amqhora.ID
	for i := 0; i < 254; i++ { // depths 2..255
		id := must[amqhora.ID](t)(c.CreateFolder(ctx, parent, "d"))
		if i == 0 {
			first = id
		}
		parent = id
	}
	check(t, c.Trash().Delete(ctx, first))
	must[amqhora.ID](t)(c.Copy(ctx, x, y))
}

// dbSnapshot returns every row of every table of the file at path, to see
// that a failed operation changed nothing.
func dbSnapshot(t *testing.T, path string) string {
	t.Helper()
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	var tables []string
	rows := must[*sql.Rows](t)(db.Query("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name"))
	for rows.Next() {
		var name string
		check(t, rows.Scan(&name))
		tables = append(tables, name)
	}
	check(t, rows.Err())
	rows.Close()
	var out strings.Builder
	for _, table := range tables {
		rows := must[*sql.Rows](t)(db.Query(`SELECT * FROM "` + table + `"`))
		columns := must[[]string](t)(rows.Columns())
		var lines []string
		for rows.Next() {
			values := make([]any, len(columns))
			pointers := make([]any, len(columns))
			for i := range values {
				pointers[i] = &values[i]
			}
			check(t, rows.Scan(pointers...))
			lines = append(lines, fmt.Sprintf("%q", values))
		}
		check(t, rows.Err())
		rows.Close()
		slices.Sort(lines)
		fmt.Fprintf(&out, "%s\n%s\n", table, strings.Join(lines, "\n"))
	}
	return out.String()
}

// Sealing or rekeying content whose stored chunks no longer match the blob's
// hash fails with ErrCorrupt and changes nothing: it must not store the
// damaged content under a fresh, valid hash.
func TestResealingDamagedContentIsCorrupt(t *testing.T) {
	ctx := context.Background()
	reopen := func(t *testing.T, path string) *amqhora.Container {
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
		t.Cleanup(func() { c.Close() })
		return c
	}
	t.Run("plain content changed, then sealed", func(t *testing.T) {
		c, path := newSealingContainer(t)
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("good content")), amqhora.WithMediaType("text/plain")))
		must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
		check(t, c.Close())
		rawSQL(t, path, "UPDATE blob_chunks SET data = CAST('EVL!' AS BLOB) WHERE seq = 1")
		c = reopen(t, path)
		check(t, c.Encryption().Unlock(ctx, "pw"))
		before := dbSnapshot(t, path)
		if err := c.Encryption().Seal(ctx, f); !errors.Is(err, amqhora.ErrCorrupt) {
			t.Fatalf("seal: %v", err)
		}
		if after := dbSnapshot(t, path); after != before {
			t.Fatalf("the failed seal changed the file:\n%s\n%s", before, after)
		}
	})
	for _, damage := range []struct{ name, query string }{
		{"a middle chunk", "DELETE FROM blob_chunks WHERE seq = 1; UPDATE blobs SET size = 11"},
		{"the last chunk", "DELETE FROM blob_chunks WHERE seq = 3; UPDATE blobs SET size = 12"},
		{"a true chunk size", "UPDATE blob_chunks SET size = 3 WHERE seq = 0"},
	} {
		t.Run("sealed content without "+damage.name+", then rekeyed", func(t *testing.T) {
			c, path := newSealingContainer(t)
			must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
			f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
			must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("pay 1000 to bob")),
				amqhora.WithMediaType("text/plain"), amqhora.WithSealing(amqhora.SealingSealed)))
			check(t, c.Close())
			rawSQL(t, path, damage.query)
			c = reopen(t, path)
			check(t, c.Encryption().Unlock(ctx, "pw"))
			before := dbSnapshot(t, path)
			if _, err := c.Encryption().RekeyWithPassword(ctx, "pw2", ""); !errors.Is(err, amqhora.ErrCorrupt) {
				t.Fatalf("rekey: %v", err)
			}
			if after := dbSnapshot(t, path); after != before {
				t.Fatalf("the failed rekey changed the file:\n%s\n%s", before, after)
			}
			c.Encryption().Lock()
			check(t, c.Encryption().Unlock(ctx, "pw"))
		})
	}
}

// A leading U+FEFF is part of a text like any other character: names,
// sealed names, comments, signed payloads, property values and archive
// names keep it.
func TestLeadingByteOrderMarkIsKept(t *testing.T) {
	ctx := context.Background()
	const bom = "\ufeff"
	c, path := newSealingContainer(t)
	marked := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, bom+"plain"))
	plain := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "plain"))
	for name, id := range map[string]amqhora.ID{bom + "plain": marked, "plain": plain} {
		if got := must[amqhora.Node](t)(c.NodeAt(ctx, name)); got.ID != id || got.Name != name {
			t.Fatalf("node at %q: %+v", name, got)
		}
	}
	if children := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(children) != 2 {
		t.Fatalf("children %+v", children)
	}
	check(t, c.Properties().Set(ctx, bom+"key", bom+"value"))
	if v, found := must2[string, bool](t)(c.Properties().Get(ctx, bom+"key")); !found || v != bom+"value" {
		t.Fatalf("property %q, %v", v, found)
	}

	v := must[amqhora.ID](t)(c.Write(ctx, marked, amqhora.Bytes([]byte(bom+"content")),
		amqhora.WithMediaType("text/plain"), amqhora.WithComment(bom+"comment")))
	sid := must[amqhora.ID](t)(c.Signatures().SignVersion(ctx, marked, v, ed25519.NewKeyFromSeed(make([]byte, 32)), bom+"signer"))
	if status := must[amqhora.SignatureStatus](t)(c.Signatures().Verify(ctx, sid)); status != amqhora.SignatureValid {
		t.Fatalf("verify: %v", status)
	}
	signature := must[[]amqhora.Signature](t)(c.Signatures().All(ctx))[0]
	if !strings.Contains(string(signature.Payload), `"comment":"`+bom+`comment"`) || signature.Signer != bom+"signer" {
		t.Fatalf("signature %+v", signature)
	}
	if got := must[[]amqhora.Version](t)(c.Versions(ctx, marked)); got[0].Comment != bom+"comment" {
		t.Fatalf("comment %q", got[0].Comment)
	}

	for _, format := range []amqhora.Archive{amqhora.ArchiveZIP, amqhora.ArchiveSQLar} {
		out := filepath.Join(t.TempDir(), "out")
		must[int](t)(c.Export(ctx, out, format, amqhora.RootID))
		folder := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "in-"+format.String()))
		must[int](t)(c.Import(ctx, out, format, folder))
		back := must[amqhora.Node](t)(c.NodeAt(ctx, "in-"+format.String()+"/"+bom+"plain"))
		if got := must[[]byte](t)(c.Read(ctx, back.ID)); string(got) != bom+"content" {
			t.Fatalf("%s: content %q", format, got)
		}
	}

	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	secret := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, bom+"secret", amqhora.WithSealedName()))
	must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "secret", amqhora.WithSealedName()))
	must[amqhora.ID](t)(c.Encryption().RekeyWithPassword(ctx, "pw2", ""))
	check(t, c.Close())
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
	defer c.Close()
	check(t, c.Encryption().Unlock(ctx, "pw2"))
	if got := must[amqhora.Node](t)(c.NodeAt(ctx, bom+"secret")); got.ID != secret || got.Name != bom+"secret" {
		t.Fatalf("sealed name after rekey: %+v", got)
	}
	if status := must[amqhora.SignatureStatus](t)(c.Signatures().Verify(ctx, sid)); status != amqhora.SignatureValid {
		t.Fatalf("verify after reopening: %v", status)
	}
	if problems := must[[]amqhora.Problem](t)(c.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems %v", problems)
	}
}

func must2[A, B any](t *testing.T) func(A, B, error) (A, B) {
	return func(a A, b B, err error) (A, B) {
		t.Helper()
		check(t, err)
		return a, b
	}
}

// Sealing a plain version whose comment or author is already a BLOB opens
// that value first: one that does not open is damage (ErrCorrupt), and the
// failed seal changes nothing.
func TestSealingAPlainVersionWithADamagedSealedTextIsCorrupt(t *testing.T) {
	ctx := context.Background()
	for _, column := range []string{"comment", "created_by"} {
		t.Run(column, func(t *testing.T) {
			c, path := newSealingContainer(t)
			f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
			must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("plain content")),
				amqhora.WithMediaType("text/plain")))
			must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
			check(t, c.Close())
			rawSQL(t, path, "UPDATE versions SET "+column+" = x'00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899'")
			c = must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
			t.Cleanup(func() { c.Close() })
			check(t, c.Encryption().Unlock(ctx, "pw"))
			before := dbSnapshot(t, path)
			if err := c.Encryption().Seal(ctx, f); !errors.Is(err, amqhora.ErrCorrupt) {
				t.Fatalf("seal: %v", err)
			}
			if after := dbSnapshot(t, path); after != before {
				t.Fatalf("the failed seal changed the file:\n%s\n%s", before, after)
			}
		})
	}
}

// A rekey checks every sealed blob before it seals names and texts again:
// with a sealed name that does not open and compressed sealed content, it
// fails with ErrUnsupportedVersion (the blob check) and changes nothing.
func TestRekeyChecksBlobsBeforeNames(t *testing.T) {
	ctx := context.Background()
	c, path := newSealingContainer(t)
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	a := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a", amqhora.WithSealedName()))
	b := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "b", amqhora.WithSealedName()))
	must[amqhora.ID](t)(c.Write(ctx, b, amqhora.Bytes([]byte("sealed content")), amqhora.WithMediaType("text/plain"),
		amqhora.WithSealing(amqhora.SealingSealed)))
	check(t, c.Close())
	// a's name sealed for b does not open as a's
	rawSQL(t, path, "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'"+b.Hex()+"') WHERE id = x'"+a.Hex()+"'")
	rawSQL(t, path, "UPDATE blobs SET compression = 'deflate' WHERE encryption IS NOT NULL")
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
	t.Cleanup(func() { c.Close() })
	check(t, c.Encryption().Unlock(ctx, "pw"))
	before := dbSnapshot(t, path)
	if _, err := c.Encryption().RekeyWithPassword(ctx, "pw2", ""); !errors.Is(err, amqhora.ErrUnsupportedVersion) {
		t.Fatalf("rekey: %v", err)
	}
	if after := dbSnapshot(t, path); after != before {
		t.Fatalf("the failed rekey changed the file:\n%s\n%s", before, after)
	}
}

// Sealing a version whose plain comment or author is not UTF-8 is damage
// (ErrCorrupt, decision F7), and the failed seal changes nothing.
func TestSealingAPlainTextThatIsNotUTF8IsCorrupt(t *testing.T) {
	ctx := context.Background()
	for _, column := range []string{"comment", "created_by"} {
		t.Run(column, func(t *testing.T) {
			c, path := newSealingContainer(t)
			f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
			must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("plain content")),
				amqhora.WithMediaType("text/plain"),
				amqhora.WithComment("c"), amqhora.WithAuthor("a")))
			must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
			check(t, c.Close())
			withoutTrigger(t, path, "versions_immutable", "UPDATE versions SET "+column+" = CAST(x'61ff' AS TEXT)")
			c = must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
			t.Cleanup(func() { c.Close() })
			check(t, c.Encryption().Unlock(ctx, "pw"))
			before := dbSnapshot(t, path)
			if err := c.Encryption().Seal(ctx, f); !errors.Is(err, amqhora.ErrCorrupt) {
				t.Fatalf("seal: %v", err)
			}
			if after := dbSnapshot(t, path); after != before {
				t.Fatalf("the failed seal changed the file:\n%s\n%s", before, after)
			}
		})
	}
}
