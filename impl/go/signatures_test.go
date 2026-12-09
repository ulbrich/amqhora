package amqhora_test

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

func TestSignAndVerify(t *testing.T) {
	ctx := context.Background()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	check(t, err)
	c := newContainer(t)
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	v := must[amqhora.ID](t)(c.Write(ctx, file, []byte("hello"), "text/plain"))
	sig := must[amqhora.ID](t)(c.SignVersion(ctx, file, v, key, "Jane"))
	whole := must[amqhora.ID](t)(c.SignContainer(ctx, key, ""))
	for _, id := range []amqhora.ID{sig, whole} {
		if s := must[amqhora.SignatureStatus](t)(c.Verify(ctx, id)); s != amqhora.SignatureValid {
			t.Fatalf("%s: %s", id, s)
		}
	}
	all := must[[]amqhora.Signature](t)(c.Signatures(ctx))
	if len(all) != 2 || all[0].Signer != "Jane" || all[1].Version != nil || all[1].Signer != "" {
		t.Fatalf("got %+v", all)
	}
	if got := must[[]amqhora.Signature](t)(c.VersionSignatures(ctx, v)); len(got) != 1 || got[0].ID != sig {
		t.Fatalf("got %+v", got)
	}
	must[amqhora.ID](t)(c.Write(ctx, file, []byte("changed"), "text/plain"))
	if s := must[amqhora.SignatureStatus](t)(c.Verify(ctx, whole)); s != amqhora.SignatureChanged {
		t.Fatalf("got %s", s)
	}
	if s := must[amqhora.SignatureStatus](t)(c.Verify(ctx, sig)); s != amqhora.SignatureValid {
		t.Fatalf("got %s", s)
	}
}

func TestOnlyEd25519Keys(t *testing.T) {
	ctx := context.Background()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(t, err)
	c := newContainer(t)
	if _, err := c.SignContainer(ctx, key, ""); err == nil || errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.SignContainer(ctx, nil, ""); err == nil {
		t.Fatal("signed without a key")
	}
}

// A forged signature or payload is invalid. (Version metadata cannot change:
// the schema's triggers forbid it.)
func TestTamperedSignatures(t *testing.T) {
	ctx := context.Background()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	check(t, err)
	path := filepath.Join(t.TempDir(), "x.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	v := must[amqhora.ID](t)(c.Write(ctx, file, []byte("hello"), "text/plain"))
	sig := must[amqhora.ID](t)(c.SignVersion(ctx, file, v, key, ""))
	whole := must[amqhora.ID](t)(c.SignContainer(ctx, key, ""))
	check(t, c.Close())

	open := func() *amqhora.Container {
		t.Helper()
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		t.Cleanup(func() { c.Close() })
		return c
	}
	rawSQL(t, path, "UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'")
	if s := must[amqhora.SignatureStatus](t)(open().Verify(ctx, whole)); s != amqhora.SignatureInvalid {
		t.Fatalf("forged signature: %s", s)
	}
	rawSQL(t, path, "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) WHERE scope = 'version'")
	if s := must[amqhora.SignatureStatus](t)(open().Verify(ctx, sig)); s != amqhora.SignatureInvalid {
		t.Fatalf("changed payload: %s", s)
	}
}

// In the dump, a signature without a public key (scheme cms keeps it in the
// signature) has public_key null, like every other column without a value.
func TestDumpOfASignatureWithoutPublicKey(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	check(t, c.Close())
	rawSQL(t, path, "INSERT INTO signatures (id, scope, scheme, payload, signature, created_at) "+
		"VALUES (x'0190000000007000800000000000000a', 'container', 'cms', x'7b7d', x'00', 0)")
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	d := must[amqhora.Dump](t)(c.Dump(ctx))
	text := string(must[[]byte](t)(json.Marshal(d.Signatures)))
	if len(d.Signatures) != 1 || !strings.Contains(text, `"public_key":null`) {
		t.Fatalf("got %s", text)
	}
}
