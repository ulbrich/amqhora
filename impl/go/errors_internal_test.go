package amqhora

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"modernc.org/sqlite"
)

// Arguments no container accepts match ErrInvalidArgument and are not an
// *Error.
func TestInvalidArgumentErrors(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	f, err := c.CreateFile(ctx, RootID, "f", WithContent(Bytes([]byte("abc"))), WithMediaType("text/plain"))
	if err != nil {
		t.Fatal(err)
	}
	empty, err := c.CreateFile(ctx, RootID, "e")
	if err != nil {
		t.Fatal(err)
	}
	ecKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "c.amqhora")
	calls := map[string]func() error{
		"chunk size":    func() error { _, err := Create(ctx, Memory, WithChunkSize(0)); return err },
		"created by":    func() error { _, err := Create(ctx, Memory, WithCreatedBy("\xff")); return err },
		"document type": func() error { _, err := Create(ctx, Memory, WithDocumentType("no type")); return err },
		"argon2":        func() error { _, err := Create(ctx, path, withArgon2(1, 1)); return err },
		"argon2 open":   func() error { _, err := Open(ctx, path, withArgon2(8, 0)); return err },
		"keep copies":   func() error { return c.SetKeepCopies(ctx, f, -2) },
		"start":         func() error { _, err := c.OpenReader(ctx, f, StartAt(4)); return err },
		"end":           func() error { _, err := c.OpenReader(ctx, f, ByteRange(1, 4)); return err },
		"start empty":   func() error { _, err := c.OpenReader(ctx, empty, StartAt(1)); return err },
		"end empty":     func() error { _, err := c.OpenReader(ctx, empty, ByteRange(0, 1)); return err },
		"format":        func() error { _, err := c.Import(ctx, path, Archive(99), RootID); return err },
		"export format": func() error {
			_, err := c.Export(ctx, filepath.Join(t.TempDir(), "x"), Archive(99), RootID)
			return err
		},
		"signing key": func() error { _, err := c.Signatures().SignContainer(ctx, ecKey, ""); return err },
		"no key":      func() error { _, err := c.Signatures().SignContainer(ctx, nil, ""); return err },
		"ID":          func() error { _, err := ParseID("nope"); return err },
	}
	for name, call := range calls {
		err := call()
		if !errors.Is(err, ErrInvalidArgument) {
			t.Errorf("%s: got %v, want ErrInvalidArgument", name, err)
		}
		if e := (*Error)(nil); errors.As(err, &e) {
			t.Errorf("%s: %v is an *Error", name, err)
		}
	}
}

// An *Error keeps the error behind its code; errors.Is still compares codes.
func TestErrorWrapsItsCause(t *testing.T) {
	cause := errors.New("disk on fire")
	err := error(&Error{Code: CodeCorrupt, Message: "m", Err: cause})
	if !errors.Is(err, cause) || !errors.Is(err, ErrCorrupt) || errors.Is(err, ErrNotFound) {
		t.Fatalf("errors.Is on %v", err)
	}
	if got := err.Error(); got != "amqhora: CORRUPT: m: disk on fire" {
		t.Fatalf("message %q", got)
	}

	// a damaged file: the SQLite error behind CORRUPT is kept
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c, err := Create(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	for i := range 200 {
		if _, err := c.CreateFolder(ctx, RootID, fmt.Sprintf("folder %d", i)); err != nil {
			t.Fatal(err)
		}
	}
	c.Close()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	// every other page after the first, past its header
	pageSize := int(b[16])<<8 | int(b[17])
	for page := 2; page*pageSize <= len(b)-pageSize; page += 2 {
		for i := (page-1)*pageSize + 100; i < page*pageSize; i++ {
			b[i] = 0xAB
		}
	}
	if err := os.WriteFile(path, b, 0o644); err != nil {
		t.Fatal(err)
	}
	_, err = Open(ctx, path)
	if !errors.Is(err, ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
	if se := (*sqlite.Error)(nil); !errors.As(err, &se) {
		t.Fatalf("%v does not wrap the SQLite error", err)
	}
}
