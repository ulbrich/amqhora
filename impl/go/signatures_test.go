package amqhora_test

import (
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

func TestSignAndVerify(t *testing.T) {
	ctx := context.Background()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	check(t, err)
	c := newContainer(t)
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	v := must[amqhora.ID](t)(c.Write(ctx, file, amqhora.Bytes([]byte("hello")), amqhora.WithMediaType("text/plain")))
	sig := must[amqhora.ID](t)(c.Signatures().SignVersion(ctx, file, v, key, "Jane"))
	whole := must[amqhora.ID](t)(c.Signatures().SignContainer(ctx, key, ""))
	for _, id := range []amqhora.ID{sig, whole} {
		if s := must[amqhora.SignatureStatus](t)(c.Signatures().Verify(ctx, id)); s != amqhora.SignatureValid {
			t.Fatalf("%s: %s", id, s)
		}
	}
	all := must[[]amqhora.Signature](t)(c.Signatures().All(ctx))
	if len(all) != 2 || all[0].Signer != "Jane" || all[1].Version != nil || all[1].Signer != "" {
		t.Fatalf("got %+v", all)
	}
	if got := must[[]amqhora.Signature](t)(c.Signatures().OfVersion(ctx, v)); len(got) != 1 || got[0].ID != sig {
		t.Fatalf("got %+v", got)
	}
	must[amqhora.ID](t)(c.Write(ctx, file, amqhora.Bytes([]byte("changed")), amqhora.WithMediaType("text/plain")))
	if s := must[amqhora.SignatureStatus](t)(c.Signatures().Verify(ctx, whole)); s != amqhora.SignatureChanged {
		t.Fatalf("got %s", s)
	}
	if s := must[amqhora.SignatureStatus](t)(c.Signatures().Verify(ctx, sig)); s != amqhora.SignatureValid {
		t.Fatalf("got %s", s)
	}
}

func TestOnlyEd25519Keys(t *testing.T) {
	ctx := context.Background()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(t, err)
	c := newContainer(t)
	if _, err := c.Signatures().SignContainer(ctx, key, ""); err == nil || errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.Signatures().SignContainer(ctx, nil, ""); err == nil {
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
	v := must[amqhora.ID](t)(c.Write(ctx, file, amqhora.Bytes([]byte("hello")), amqhora.WithMediaType("text/plain")))
	sig := must[amqhora.ID](t)(c.Signatures().SignVersion(ctx, file, v, key, ""))
	whole := must[amqhora.ID](t)(c.Signatures().SignContainer(ctx, key, ""))
	check(t, c.Close())

	open := func() *amqhora.Container {
		t.Helper()
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		t.Cleanup(func() { c.Close() })
		return c
	}
	rawSQL(t, path, "UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'")
	if s := must[amqhora.SignatureStatus](t)(open().Signatures().Verify(ctx, whole)); s != amqhora.SignatureInvalid {
		t.Fatalf("forged signature: %s", s)
	}
	rawSQL(t, path, "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) WHERE scope = 'version'")
	if s := must[amqhora.SignatureStatus](t)(open().Signatures().Verify(ctx, sig)); s != amqhora.SignatureInvalid {
		t.Fatalf("changed payload: %s", s)
	}
}

// In the dump, a signature without a public key (a row of the reserved scheme
// cms, as another program stores it) has public_key null, like every other column without a value.
func TestDumpOfASignatureWithoutPublicKey(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	check(t, c.Close())
	rawSQL(t, path, "INSERT INTO signatures (id, scope, scheme, payload, signature, created_at) "+
		"VALUES (x'0190000000007000800000000000000a', 'container', 'cms', x'7b7d', x'00', 0)")
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	d := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
	text := string(must[[]byte](t)(json.Marshal(d.Signatures)))
	if len(d.Signatures) != 1 || !strings.Contains(text, `"public_key":null`) {
		t.Fatalf("got %s", text)
	}
}

// slowKey signs with an Ed25519 key after running during, as a hardware key
// or a remote service would, or fails with err.
type slowKey struct {
	ed25519.PrivateKey
	during func()
	err    error
}

func (k slowKey) Sign(r io.Reader, payload []byte, opts crypto.SignerOpts) ([]byte, error) {
	if k.during != nil {
		k.during()
	}
	if k.err != nil {
		return nil, k.err
	}
	return k.PrivateKey.Sign(r, payload, opts)
}

// A key that fails leaves the container as it was, with the key's error.
func TestSignerFailureChangesNothing(t *testing.T) {
	ctx := context.Background()
	_, priv := must2[ed25519.PublicKey, ed25519.PrivateKey](t)(ed25519.GenerateKey(rand.Reader))
	c := newContainer(t)
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	version := must[amqhora.ID](t)(c.Write(ctx, file, amqhora.Bytes([]byte("hello")),
		amqhora.WithMediaType("text/plain")))
	refused := errors.New("the card was removed")
	key := slowKey{PrivateKey: priv, err: refused}
	before := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
	if _, err := c.Signatures().SignVersion(ctx, file, version, key, ""); !errors.Is(err, refused) {
		t.Fatalf("signing a version: %v", err)
	}
	if _, err := c.Signatures().SignContainer(ctx, key, ""); !errors.Is(err, refused) {
		t.Fatalf("signing the container: %v", err)
	}
	if after := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c)); !reflect.DeepEqual(after, before) {
		t.Fatal("a failed signing changed the container")
	}
}

// The key signs without the write lock: another connection can write
// meanwhile. A change in between that fails a check of signing fails it.
func TestSignerRunsWithoutWriteLock(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	defer c.Close()
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	version := must[amqhora.ID](t)(c.Write(ctx, file, amqhora.Bytes([]byte("hello")),
		amqhora.WithMediaType("text/plain")))
	check(t, c.SetKeepCopies(ctx, file, amqhora.KeepAll))
	other := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer other.Close()
	_, priv := must2[ed25519.PublicKey, ed25519.PrivateKey](t)(ed25519.GenerateKey(rand.Reader))
	write := func(f func(context.Context) error) func() {
		return func() {
			short, cancel := context.WithTimeout(ctx, 2*time.Second)
			defer cancel()
			if err := f(short); err != nil {
				t.Errorf("another connection cannot write while the key signs: %v", err)
			}
		}
	}
	key := slowKey{PrivateKey: priv, during: write(func(ctx context.Context) error { return other.Properties().Set(ctx, "k", "v") })}
	sid := must[amqhora.ID](t)(c.Signatures().SignVersion(ctx, file, version, key, ""))
	if s := must[amqhora.SignatureStatus](t)(c.Signatures().Verify(ctx, sid)); s != amqhora.SignatureValid {
		t.Fatalf("signature is %s", s)
	}
	// the version goes to the trash while the key signs: the second pass fails
	key.during = write(func(ctx context.Context) error {
		if _, err := other.Write(ctx, file, amqhora.Bytes([]byte("newer")),
			amqhora.WithMediaType("text/plain")); err != nil {
			return err
		}
		return other.Trash().DeleteVersion(ctx, file, version)
	})
	before := len(must[[]amqhora.Signature](t)(c.Signatures().All(ctx)))
	if _, err := c.Signatures().SignVersion(ctx, file, version, key, ""); !errors.Is(err, amqhora.ErrInTrash) {
		t.Fatalf("signing a version that went to the trash meanwhile: %v", err)
	}
	if after := len(must[[]amqhora.Signature](t)(c.Signatures().All(ctx))); after != before {
		t.Fatal("the signature was stored")
	}
}
