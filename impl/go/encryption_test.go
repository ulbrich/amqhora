package amqhora_test

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

func TestSealedRoundTrip(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "x.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path)) // the real Argon2id cost, once
	if _, err := c.CreateFolder(ctx, amqhora.RootID, "Secret", amqhora.WithSealedName()); !errors.Is(err,
		amqhora.ErrNotEncrypted) {
		t.Fatalf("got %v", err)
	}
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "correct horse", "main"))
	appKey := bytes.Repeat([]byte{7}, 32)
	must[amqhora.ID](t)(c.Encryption().AddKey(ctx, appKey, "keychain"))
	folder := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "secret-folder", amqhora.WithSealedName()))
	file := must[amqhora.ID](t)(c.CreateFile(ctx, folder, "plan.txt", amqhora.WithSealedName()))
	check(t, c.Previews().Set(ctx, file, png("thumb"), 64))
	v := must[amqhora.ID](t)(c.Write(ctx, file, amqhora.Bytes([]byte("TOP SECRET CONTENT")),
		amqhora.WithMediaType("text/plain"),
		amqhora.WithSealing(amqhora.SealingSealed), amqhora.WithComment("hush comment"), amqhora.WithAuthor("Agent Smith")))
	if p := must[string](t)(c.PathOf(ctx, file)); p != "secret-folder/plan.txt" {
		t.Fatalf("path %q", p)
	}
	if n := must[amqhora.Node](t)(c.NodeAt(ctx, "secret-folder/plan.txt")); n.ID != file {
		t.Fatal("NodeAt")
	}
	check(t, c.Close())

	raw, err := os.ReadFile(path)
	check(t, err)
	for _, secret := range []string{"TOP SECRET CONTENT", "secret-folder", "plan.txt", "hush comment", "Agent Smith", "thumb"} {
		if bytes.Contains(raw, []byte(secret)) {
			t.Errorf("the file contains %q in clear", secret)
		}
	}

	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	if c.Encryption().IsUnlocked() {
		t.Fatal("unlocked after opening")
	}
	n := must[amqhora.Node](t)(c.Node(ctx, file))
	if n.Name != "" || !n.NameSealed {
		t.Fatalf("locked node %+v", n)
	}
	if _, err := c.Read(ctx, file); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("read: %v", err)
	}
	if _, err := c.PathOf(ctx, file); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("path: %v", err)
	}
	if _, err := c.NodeAt(ctx, "secret-folder"); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("node at: %v", err)
	}
	if _, err := c.Previews().All(ctx, file); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("previews: %v", err)
	}
	if err := c.Encryption().Unlock(ctx, "wrong"); !errors.Is(err, amqhora.ErrWrongKey) {
		t.Fatalf("wrong password: %v", err)
	}
	check(t, c.Encryption().UnlockWithKey(ctx, appKey))
	c.Encryption().Lock()
	check(t, c.Encryption().Unlock(ctx, "correct horse"))
	if got := must[[]byte](t)(c.Read(ctx, file)); string(got) != "TOP SECRET CONTENT" {
		t.Fatalf("read %q", got)
	}
	version := must[amqhora.Version](t)(c.Version(ctx, v))
	if !version.Sealed || version.Comment != "hush comment" || version.CreatedBy != "Agent Smith" {
		t.Fatalf("version %+v", version)
	}
	if ps := must[[]amqhora.Preview](t)(c.Previews().All(ctx, file)); len(ps) != 1 || !ps[0].Sealed || !bytes.Equal(ps[0].Image, png("thumb")) {
		t.Fatalf("previews %+v", ps)
	}
	keys := must[[]amqhora.KeyInfo](t)(c.Encryption().Keys(ctx))
	if len(keys) != 2 || keys[0].KDF != "argon2id" || keys[1].KDF != "raw" || keys[0].KeyID != keys[1].KeyID {
		t.Fatalf("keys %+v", keys)
	}
}

// Sealed values are bound to their place: moved or changed, they do not open.
func TestSealedValuesAreBound(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "x.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path, amqhoratest.WithArgon2(8, 1)))
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	a := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a", amqhora.WithSealedName()))
	b := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "b", amqhora.WithSealedName()))
	must[amqhora.ID](t)(c.Write(ctx, a, amqhora.Bytes([]byte("content")), amqhora.WithMediaType("text/plain"),
		amqhora.WithSealing(amqhora.SealingSealed)))
	check(t, c.Close())

	open := func() *amqhora.Container {
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
		t.Cleanup(func() { c.Close() })
		check(t, c.Encryption().Unlock(ctx, "pw"))
		return c
	}
	// always a different last byte: with a random key and nonce it is 0x00 about once in 256 runs
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB)")
	if _, err := open().Read(ctx, a); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("changed chunk: %v", err)
	}
	rawSQL(t, path, "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'"+b.Hex()+"') WHERE id = x'"+a.Hex()+"'")
	if _, err := open().Node(ctx, a); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("copied name: %v", err)
	}
}

func TestUntrustedKeyParameters(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "x.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path, amqhoratest.WithArgon2(8, 1)))
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	check(t, c.Close())
	rawSQL(t, path, `UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '$.memory_kib', 4194304)`)
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	if err := c.Encryption().Unlock(ctx, "pw"); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("4 GiB of memory: %v", err)
	}
}

// kdf_params is read strictly: the keys exactly as written (salt, memory_kib,
// passes, lanes), the salt only hex digits, the numbers integers. Anything
// else is damage (ErrCorrupt), not a wrong password.
func TestStrictKeyParameters(t *testing.T) {
	ctx := context.Background()
	salt := `"00112233445566778899aabbccddeeff"`
	for _, tc := range []struct {
		name, params string
		code         error
	}{
		{"as written", `{"salt":` + salt + `,"memory_kib":8,"passes":1,"lanes":1}`, nil},
		{"upper-case hex", `{"salt":"00112233445566778899AABBCCDDEEFF","memory_kib":8,"passes":1,"lanes":1}`, nil},
		{"SALT", `{"SALT":` + salt + `,"memory_kib":8,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"Memory_KiB", `{"salt":` + salt + `,"Memory_KiB":8,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"Passes", `{"salt":` + salt + `,"memory_kib":8,"Passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"LANES", `{"salt":` + salt + `,"memory_kib":8,"passes":1,"LANES":1}`, amqhora.ErrCorrupt},
		{"a salt with a sign", `{"salt":"+0112233445566778899aabbccddeeff","memory_kib":8,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"a salt with a space", `{"salt":" 0112233445566778899aabbccddeeff","memory_kib":8,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"a short salt", `{"salt":"00112233445566778899aabbccddee","memory_kib":8,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"an odd salt", `{"salt":"00112233445566778899aabbccddeeff0","memory_kib":8,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"a salt as a number", `{"salt":1,"memory_kib":8,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"memory as text", `{"salt":` + salt + `,"memory_kib":"8","passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"memory as a fraction", `{"salt":` + salt + `,"memory_kib":8.0,"passes":1,"lanes":1}`, amqhora.ErrCorrupt},
		{"no lanes", `{"salt":` + salt + `,"memory_kib":8,"passes":1}`, amqhora.ErrCorrupt},
		{"not an object", `[1]`, amqhora.ErrCorrupt},
	} {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "x.amqhora")
			c := must[*amqhora.Container](t)(amqhora.Create(ctx, path, amqhoratest.WithArgon2(8, 1)))
			must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
			check(t, c.Close())
			rawSQL(t, path, "UPDATE encryption_keys SET kdf_params = '"+tc.params+"'")
			c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
			defer c.Close()
			err := c.Encryption().Unlock(ctx, "pw")
			if tc.code == nil {
				// readable parameters with another salt: the password unlocks nothing
				if !errors.Is(err, amqhora.ErrWrongKey) {
					t.Fatalf("got %v", err)
				}
			} else if !errors.Is(err, tc.code) {
				t.Fatalf("got %v", err)
			}
		})
	}
}

// kdfContainer returns a closed container with a password whose kdf_params
// get the member "x" with the JSON (or SQL expression) member.
func kdfContainer(t *testing.T, member string) string {
	t.Helper()
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "k.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path, amqhoratest.WithArgon2(8, 1)))
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	check(t, c.Close())
	rawSQL(t, path, "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || ', \"x\": ' || "+
		member+" || '}' WHERE kdf = 'argon2id'")
	return path
}

// An ignored member of kdf_params nested 1,000 levels deep, as deep as
// SQLite's json_valid accepts, does not keep the password from unlocking
// (decision F6).
func TestKDFParamsNestedAsDeepAsSQLiteAllows(t *testing.T) {
	ctx := context.Background()
	for _, open := range []string{"[", "{\"a\":"} {
		closing := map[string]string{"[": "]", "{\"a\":": "}"}[open]
		// 999 levels below the object of kdf_params
		path := kdfContainer(t, "'"+strings.Repeat(open, 999)+"1"+strings.Repeat(closing, 999)+"'")
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
		if err := c.Encryption().Unlock(ctx, "pw"); err != nil {
			t.Fatalf("%s: %v", open, err)
		}
		check(t, c.Close())
	}
}

// Bytes that are not UTF-8 anywhere in kdf_params, also in a member that is
// ignored, are damage (D1).
func TestKDFParamsThatAreNotUTF8AreCorrupt(t *testing.T) {
	ctx := context.Background()
	path := kdfContainer(t, "CAST(x'22ff22' AS TEXT)")
	c := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
	defer c.Close()
	if err := c.Encryption().Unlock(ctx, "pw"); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("unlock: %v", err)
	}
}
