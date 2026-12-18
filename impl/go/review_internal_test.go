package amqhora

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// within runs f in a goroutine, recovering a panic, and fails the test if f
// has not returned after five seconds (a lock held for ever).
func within(t *testing.T, what string, f func()) {
	t.Helper()
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer func() { _ = recover() }()
		f()
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatalf("%s did not return", what)
	}
}

// requireExclusive fails unless the container's lock is free now and keeps
// one operation at a time: a second lock waits while the first is held.
func requireExclusive(t *testing.T, c *Container) {
	t.Helper()
	ctx := context.Background()
	short, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	unlock, err := c.lock(short)
	if err != nil {
		t.Fatalf("the lock is still held: %v", err)
	}
	waiting, cancelWaiting := context.WithTimeout(ctx, 50*time.Millisecond)
	defer cancelWaiting()
	if second, err := c.lock(waiting); err == nil {
		second()
		unlock()
		t.Fatal("two operations held the lock at once")
	} else if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("got %v", err)
	}
	unlock()
	if _, err := c.CreateFolder(short, RootID, fmt.Sprintf("after %d", time.Now().UnixNano())); err != nil {
		t.Fatal(err)
	}
}

// Calling the function lock returns twice releases the lock once.
func TestUnlockIsIdempotent(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	unlock, err := c.lock(ctx)
	if err != nil {
		t.Fatal(err)
	}
	unlock()
	held, err := c.lock(ctx)
	if err != nil {
		t.Fatal(err)
	}
	within(t, "a second unlock", unlock) // must not release the lock held now
	waiting, cancel := context.WithTimeout(ctx, 50*time.Millisecond)
	defer cancel()
	if _, err := c.lock(waiting); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("a second unlock released another operation's lock: %v", err)
	}
	held()
	requireExclusive(t, c)
}

// A panic in the first pass of a two-pass operation releases the lock.
func TestPanicInFirstPassReleasesTheLock(t *testing.T) {
	ctx := context.Background()
	_, priv, _ := ed25519.GenerateKey(bytes.NewReader(make([]byte, 64)))
	ops := map[string]func(c *Container, file, version ID){
		"SignVersion": func(c *Container, file, version ID) {
			_, _ = c.Signatures().SignVersion(ctx, file, version, priv, "")
		},
		"SignContainer": func(c *Container, _, _ ID) { _, _ = c.Signatures().SignContainer(ctx, priv, "") },
		"streamed CreateFile": func(c *Container, _, _ ID) {
			_, _ = c.CreateFile(ctx, RootID, "g", WithContent(Stream(strings.NewReader("x"))),
				WithMediaType("text/plain"))
		},
		"streamed Write": func(c *Container, file, _ ID) {
			_, _ = c.Write(ctx, file, Stream(strings.NewReader("y")), WithMediaType("text/plain"))
		},
	}
	for name, op := range ops {
		t.Run(name, func(t *testing.T) {
			c, err := Create(ctx, Memory)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			file, err := c.CreateFile(ctx, RootID, "f", WithContent(Bytes([]byte("x"))), WithMediaType("text/plain"))
			if err != nil {
				t.Fatal(err)
			}
			n, err := c.Node(ctx, file)
			if err != nil {
				t.Fatal(err)
			}
			firstPassHook = func() { panic("in the first pass") }
			defer func() { firstPassHook = nil }()
			within(t, name, func() { op(c, file, *n.Head) })
			firstPassHook = nil
			requireExclusive(t, c)
		})
	}
}

// A panic while a password's key is derived without the lock leaves the
// lock free, and another operation's lock is not released by it.
func TestPanicWhileDerivingReleasesTheLockOnce(t *testing.T) {
	ctx := context.Background()
	ops := map[string]func(c *Container){
		"AddPassword":       func(c *Container) { _, _ = c.Encryption().AddPassword(ctx, "two", "") },
		"RekeyWithPassword": func(c *Container) { _, _ = c.Encryption().RekeyWithPassword(ctx, "two", "") },
	}
	for name, op := range ops {
		t.Run(name, func(t *testing.T) {
			c, err := Create(ctx, Memory, withArgon2(8, 1))
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			if _, err := c.Encryption().AddPassword(ctx, "one", ""); err != nil {
				t.Fatal(err)
			}
			beforeDerive = func() { panic("while deriving") }
			defer func() { beforeDerive = nil }()
			within(t, name, func() { op(c) })
			beforeDerive = nil
			requireExclusive(t, c)
		})
	}
}

// Close forgets the data key and wipes it.
func TestCloseWipesTheKey(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Encryption().AddKey(ctx, bytes.Repeat([]byte{7}, DataKeySize), ""); err != nil {
		t.Fatal(err)
	}
	key := c.key
	if key == nil {
		t.Fatal("not unlocked")
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	if c.key != nil {
		t.Fatal("the key is kept after Close")
	}
	for _, part := range [][]byte{key.key, key.seal, key.content} {
		if !bytes.Equal(part, make([]byte, len(part))) {
			t.Fatal("the key was not wiped")
		}
	}
}

// failingRandom gives n bytes, then fails; it counts the calls after that.
type failingRandom struct {
	n           int
	callsFailed int
}

var errRandom = errors.New("no more random bytes")

func (r *failingRandom) Read(p []byte) (int, error) {
	if r.n <= 0 {
		r.callsFailed++
		return 0, errRandom
	}
	k := min(len(p), r.n)
	r.n -= k
	return k, nil
}

// An error of the random source while drawing the salt is returned, the
// source is not read again, and the data key drawn before it is wiped.
func TestSaltDrawErrorIsReturned(t *testing.T) {
	ctx := context.Background()
	random := &failingRandom{n: DataKeySize + keyIDSize} // the salt fails
	c, err := Create(ctx, Memory, withArgon2(8, 1), withRandom(random))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	var drawn *dataKey
	newKeyHook = func(k *dataKey) { drawn = k }
	defer func() { newKeyHook = nil }()
	if _, err := c.Encryption().AddPassword(ctx, "one", ""); !errors.Is(err, errRandom) {
		t.Fatalf("got %v", err)
	}
	if random.callsFailed != 1 {
		t.Fatalf("the failing source was read %d times, want 1", random.callsFailed)
	}
	if drawn == nil || !bytes.Equal(drawn.key, make([]byte, DataKeySize)) || c.key != nil {
		t.Fatal("the data key drawn for a failed operation is kept")
	}
	if keys, err := c.Encryption().Keys(ctx); err != nil || len(keys) != 0 {
		t.Fatalf("keys %v, %v", keys, err)
	}
}

// Unlock derives without the lock twice; if the matched wrapping changes
// both times, the third derivation holds the lock and succeeds.
func TestUnlockDerivesHoldingTheLockWhenWrappingsKeepChanging(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c, err := Create(ctx, path, withArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Encryption().AddPassword(ctx, "one", ""); err != nil {
		t.Fatal(err)
	}
	other, err := Open(ctx, path, withArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	if err := other.Encryption().Unlock(ctx, "one"); err != nil {
		t.Fatal(err)
	}
	c.Encryption().Lock()
	var inHook atomic.Bool
	derivations, rekeys := 0, 0
	beforeDerive = func() {
		if inHook.Swap(true) {
			return
		}
		defer inHook.Store(false)
		derivations++
		if derivations > unlockTries {
			// the third holds c's lock and read transaction
			short, cancel := context.WithTimeout(ctx, 20*time.Millisecond)
			defer cancel()
			if unlock, err := c.lock(short); err == nil {
				unlock()
				t.Error("the third derivation does not hold the lock")
			}
			return
		}
		if _, err := other.Encryption().RekeyWithPassword(ctx, "one", ""); err != nil {
			t.Error(err)
		}
		rekeys++
	}
	defer func() { beforeDerive = nil }()
	var unlockErr error
	within(t, "Unlock", func() { unlockErr = c.Encryption().Unlock(ctx, "one") })
	if unlockErr != nil {
		t.Fatal(unlockErr)
	}
	if derivations != 3 || rekeys != 2 {
		t.Fatalf("%d derivations and %d rekeys, want 3 and 2", derivations, rekeys)
	}
	if !c.Encryption().IsUnlocked() {
		t.Fatal("not unlocked")
	}
	f, err := other.CreateFile(ctx, RootID, "f", WithContent(Bytes([]byte("x"))), WithMediaType("text/plain"))
	if err != nil {
		t.Fatal(err)
	}
	if err := other.Encryption().Seal(ctx, f); err != nil {
		t.Fatal(err)
	}
	if got, err := c.Read(ctx, f); err != nil || string(got) != "x" {
		t.Fatalf("read %q, %v", got, err)
	}
}

// wrongSigner signs with another key than the public key it reports.
type wrongSigner struct {
	ed25519.PrivateKey
	other ed25519.PrivateKey
}

func (s wrongSigner) Sign(r io.Reader, msg []byte, o crypto.SignerOpts) ([]byte, error) {
	return s.other.Sign(r, msg, o)
}

// A signature that does not verify with the signer's public key is refused
// with ErrInvalidArgument, and nothing is stored.
func TestSignerOutputIsChecked(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	_, one, _ := ed25519.GenerateKey(bytes.NewReader(bytes.Repeat([]byte{1}, 64)))
	_, two, _ := ed25519.GenerateKey(bytes.NewReader(bytes.Repeat([]byte{2}, 64)))
	if _, err := c.Signatures().SignContainer(ctx, wrongSigner{one, two}, ""); !errors.Is(err, ErrInvalidArgument) {
		t.Fatalf("got %v", err)
	}
	if all, err := c.Signatures().All(ctx); err != nil || len(all) != 0 {
		t.Fatalf("signatures %v, %v", all, err)
	}
}

// countingIDs counts the IDs drawn.
type countingIDs struct {
	n   int
	src UUIDv7Source
}

func (s *countingIDs) NextID() ID { s.n++; return s.src.NextID() }

// A streamed Write draws its ID where a streamed CreateFile draws its IDs: before the first
// check, also if a check fails.
func TestStreamedWriteDrawsItsIDBeforeTheChecks(t *testing.T) {
	ctx := context.Background()
	ids := &countingIDs{}
	c, err := Create(ctx, Memory, withIDSource(ids))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	before := ids.n
	if _, err := c.CreateFile(ctx, (&UUIDv7Source{}).NextID(), "f", WithContent(Stream(strings.NewReader("x"))),
		WithMediaType("text/plain")); !errors.Is(err, ErrNotFound) {
		t.Fatal(err)
	}
	if ids.n-before != 2 {
		t.Fatalf("streamed CreateFile drew %d IDs", ids.n-before)
	}
	before = ids.n
	if _, err := c.Write(ctx, (&UUIDv7Source{}).NextID(), Stream(strings.NewReader("x")),
		WithMediaType("text/plain")); !errors.Is(err, ErrNotFound) {
		t.Fatal(err)
	}
	if ids.n-before != 1 {
		t.Fatalf("streamed Write drew %d IDs, want 1", ids.n-before)
	}
}

// Import reads the archive without the lock: another operation runs while
// it reads an entry.
func TestImportReadsWithoutTheLock(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("a"), 0o600); err != nil {
		t.Fatal(err)
	}
	others := 0
	beforeImportRead = func() {
		short, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if _, err := c.Root(short); err != nil {
			t.Errorf("another caller waited for the import: %v", err)
			return
		}
		others++
	}
	defer func() { beforeImportRead = nil }()
	if n, err := c.Import(ctx, dir, ArchiveFolder, RootID); err != nil || n != 1 {
		t.Fatalf("%d, %v", n, err)
	}
	if others == 0 {
		t.Fatal("the hook did not run")
	}
}

// panicReader panics on its first Read.
type panicReader struct{}

func (panicReader) Read([]byte) (int, error) { panic("reader") }

// stagingTables counts the staging tables of c's connection.
func stagingTablesOf(t *testing.T, c *Container) int {
	t.Helper()
	var n int
	if err := c.conn.QueryRowContext(context.Background(),
		"SELECT count(*) FROM temp.sqlite_schema WHERE name LIKE 'amqhora_staging_%'").Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// A reader that panics leaves no staging table behind, in a streamed Write and in
// Import's staging.
func TestPanickingReaderDropsTheStagingTable(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	f, err := c.CreateFile(ctx, RootID, "f")
	if err != nil {
		t.Fatal(err)
	}
	panics := func(what string, f func()) {
		t.Helper()
		defer func() {
			if recover() == nil {
				t.Errorf("%s did not panic", what)
			}
		}()
		f()
	}
	panics("streamed Write", func() { _, _ = c.Write(ctx, f, Stream(panicReader{}), WithMediaType("text/plain")) })
	items := []importItem{{path: "f", size: 3, open: func() (io.ReadCloser, error) { return io.NopCloser(panicReader{}), nil }}}
	panics("stageImport", func() { _, _ = c.stageImport(ctx, items, stagingKey{}, true) })
	if n := stagingTablesOf(t, c); n != 0 {
		t.Fatalf("%d staging tables are left", n)
	}
}

// A merge that panics after c took the other copy's key gives it back.
func TestMergePanicRestoresTheKey(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c, err := Create(ctx, filepath.Join(dir, "c.amqhora"), withArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Encryption().AddPassword(ctx, "one", ""); err != nil {
		t.Fatal(err)
	}
	if err := c.VacuumInto(ctx, filepath.Join(dir, "d.amqhora")); err != nil {
		t.Fatal(err)
	}
	d, err := Open(ctx, filepath.Join(dir, "d.amqhora"))
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	mergeHook = func() { panic("merge") }
	defer func() { mergeHook = nil }()
	func() {
		defer func() { _ = recover() }()
		_, _ = d.Merge(ctx, c)
	}()
	if d.Encryption().IsUnlocked() {
		t.Fatal("d kept c's key after a panic")
	}
	mergeHook = nil
	if _, err := d.Merge(ctx, c); err != nil {
		t.Fatal(err)
	}
	if !d.Encryption().IsUnlocked() {
		t.Fatal("d did not take c's key")
	}
}
