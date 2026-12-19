package amqhora

import (
	"context"
	"crypto/ed25519"
	"crypto/sha512"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"filippo.io/edwards25519"
	"modernc.org/sqlite"
	sqlite3 "modernc.org/sqlite/lib"

	idump "github.com/ulbrich/amqhora/impl/go/internal/dump"
)

// A decrypted sealed name must be a valid name: "../../x" is damage, read as
// ErrCorrupt, and an export never writes outside its target.
func TestSealedNameMustBeAValidName(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := get[*Container](t)(Create(ctx, filepath.Join(dir, "c.amqhora"), withArgon2(8, 1)))
	defer c.Close()
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	d := get[ID](t)(c.CreateFolder(ctx, RootID, "d"))
	f := get[ID](t)(c.CreateFile(ctx, d, "f", WithSealedName()))
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("evil")), WithMediaType("text/plain")))
	for _, name := range []string{"../../x", "a/b", "..", ".", "", "a\x00b", "a\nb", strings.Repeat("a", 256)} {
		bad := get[[]byte](t)(c.seal(c.random, sealContext("nodes.name", f[:]), []byte(name)))
		_, err := c.conn.ExecContext(ctx, "UPDATE nodes SET name = ? WHERE id = ?", bad, f[:])
		ok(t, err)
		if _, err := c.Node(ctx, f); !errors.Is(err, ErrCorrupt) {
			t.Fatalf("%q: Node: %v", name, err)
		}
		if _, err := c.Children(ctx, d); !errors.Is(err, ErrCorrupt) {
			t.Fatalf("%q: Children: %v", name, err)
		}
		for _, format := range []Archive{ArchiveFolder, ArchiveZIP, ArchiveSQLar} {
			out := filepath.Join(dir, "out", "x")
			if _, err := c.Export(ctx, out, format, RootID); !errors.Is(err, ErrCorrupt) {
				t.Fatalf("%q: export %v: %v", name, format, err)
			}
			if _, err := os.Lstat(filepath.Join(dir, "x")); err == nil {
				t.Fatalf("%q: export %v wrote outside its target", name, format)
			}
		}
		if _, err := c.Encryption().RekeyWithPassword(ctx, "pw2", ""); !errors.Is(err, ErrCorrupt) {
			t.Fatalf("%q: rekey: %v", name, err)
		}
	}
}

func TestNormalizeSQLTrimsOnlySQLiteWhiteSpace(t *testing.T) {
	for in, want := range map[string]string{
		" \t\n\f\rCREATE  TABLE x(a) -- note\n": "CREATE TABLE x(a)",
		" CREATE TABLE x(a)\u0085":              " CREATE TABLE x(a)\u0085",
		"CREATE TABLE x(a) ":                    "CREATE TABLE x(a) ",
		"\vCREATE TABLE x(a)":                   "\vCREATE TABLE x(a)", // not white space to SQLite
	} {
		if got := normalizeSQL(in); got != want {
			t.Errorf("normalizeSQL(%q) = %q, want %q", in, got, want)
		}
	}
}

// signWithR signs message with key as Ed25519 does, but with the nonce point
// R given: s = r + h·a with R = r·B, or s = h·a for the identity (r = 0).
func signWithR(t *testing.T, key ed25519.PrivateKey, r *edwards25519.Scalar, message []byte) []byte {
	digest := sha512.Sum512(key.Seed())
	a := get[*edwards25519.Scalar](t)(edwards25519.NewScalar().SetBytesWithClamping(digest[:32]))
	R := new(edwards25519.Point).ScalarBaseMult(r).Bytes()
	k := sha512.New()
	k.Write(R)
	k.Write(key.Public().(ed25519.PublicKey))
	k.Write(message)
	h := get[*edwards25519.Scalar](t)(edwards25519.NewScalar().SetUniformBytes(k.Sum(nil)))
	s := edwards25519.NewScalar().MultiplyAdd(h, a, r)
	return append(R, s.Bytes()...)
}

// Verification follows libsodium's strict rule; crypto/ed25519 alone
// accepts every one of these.
func TestVerifyEd25519IsStrict(t *testing.T) {
	message := []byte("message")
	key := ed25519.NewKeyFromSeed(make([]byte, 32))
	public := key.Public().(ed25519.PublicKey)
	if !verifyEd25519(public, message, ed25519.Sign(key, message)) {
		t.Fatal("a good signature is invalid")
	}
	// R is the identity, a point of small order: s = h·a
	zeroR := signWithR(t, key, edwards25519.NewScalar(), message)
	if !ed25519.Verify(public, message, zeroR) || verifyEd25519(public, message, zeroR) {
		t.Fatal("a signature with R of small order")
	}
	// the public key is the identity, R too, and s = 0: valid for every message
	identity := edwards25519.NewIdentityPoint().Bytes()
	small := append(append([]byte{}, identity...), make([]byte, 32)...)
	if !ed25519.Verify(identity, message, small) || verifyEd25519(identity, message, small) {
		t.Fatal("a public key of small order")
	}
	// the identity encoded with y = p + 1, which is not canonical
	nonCanonical := append([]byte{0xee}, append(repeatByte(0xff, 30), 0x7f)...)
	if !ed25519.Verify(nonCanonical, message, small) || verifyEd25519(nonCanonical, message, small) {
		t.Fatal("a public key that is not canonical")
	}
	if !canonicalY(append([]byte{0xec}, append(repeatByte(0xff, 30), 0xff)...)) ||
		canonicalY(append([]byte{0xed}, append(repeatByte(0xff, 30), 0xff)...)) {
		t.Fatal("canonicalY is off by one at p")
	}
	for _, bad := range [][]byte{nil, public[:31]} {
		if verifyEd25519(bad, message, ed25519.Sign(key, message)) {
			t.Fatal("a public key of the wrong length")
		}
	}
}

func repeatByte(b byte, n int) []byte { return []byte(strings.Repeat(string([]byte{b}), n)) }

// A damaged file with a sealed version whose comment is plain text, and no
// keys: the MAC of the comment needs the key. Signing and verifying say the
// container has none; merging returns ErrLocked instead of panicking.
func TestVersionPayloadWithoutKeyIsLocked(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	path := filepath.Join(dir, "c.amqhora")
	c := get[*Container](t)(Create(ctx, path, withArgon2(8, 1)))
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	v := get[ID](t)(c.Write(ctx, f, Bytes([]byte("content")), WithMediaType("text/plain"), WithSealing(SealingSealed),
		WithComment("c")))
	_, signer, err := ed25519.GenerateKey(nil)
	ok(t, err)
	sig := get[ID](t)(c.Signatures().SignVersion(ctx, f, v, signer, ""))
	ok(t, c.Close())
	db := get[*sql.DB](t)(sql.Open("sqlite", path))
	var trigger string
	ok(t, db.QueryRow("SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'").Scan(&trigger))
	for _, q := range []string{
		"DROP TRIGGER versions_immutable",
		"UPDATE versions SET comment = 'plain'",
		"DELETE FROM encryption_keys",
		trigger,
	} {
		get[sql.Result](t)(db.Exec(q))
	}
	ok(t, db.Close())
	c = get[*Container](t)(Open(ctx, path))
	defer c.Close()
	if _, err := c.Signatures().Verify(ctx, sig); !errors.Is(err, ErrNotEncrypted) {
		t.Fatalf("verify: %v", err)
	}
	if _, err := c.Signatures().SignVersion(ctx, f, v, signer, ""); !errors.Is(err, ErrNotEncrypted) {
		t.Fatalf("sign: %v", err)
	}
	other := filepath.Join(dir, "other.amqhora")
	ok(t, c.VacuumInto(ctx, other))
	o := get[*Container](t)(Open(ctx, other))
	defer o.Close()
	if _, err := c.Merge(ctx, o); !errors.Is(err, ErrLocked) {
		t.Fatalf("merge: %v", err)
	}
}

// A ZIP path longer than 65,535 bytes cannot be written: the export fails
// with ErrTooLargeForZIP before anything is written. A tree no deeper than
// 255 levels has no such path (255 * 256 - 1 bytes at most), so this is
// tested on the writer.
func TestZIPExportRefusesNamesLongerThan65535Bytes(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "a.zip")
	empty := func(func([]byte) error) error { return nil }
	for what, item := range map[string]exportItem{
		"folder": {path: strings.Repeat("a", zipMaxNameBytes)}, // a folder's name gets a "/"
		"file":   {path: strings.Repeat("a", zipMaxNameBytes+1), chunks: empty},
	} {
		if err := exportZIP(path, []exportItem{item}); !errors.Is(err, ErrTooLargeForZIP) {
			t.Errorf("%s: %v", what, err)
		}
		if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("%s: the export left %s: %v", what, path, err)
		}
	}
	if err := exportZIP(path, []exportItem{{path: strings.Repeat("a", zipMaxNameBytes), chunks: empty}}); err != nil {
		t.Fatalf("the longest name: %v", err)
	}
}

func TestDOSTimeIsClampedTo1980Through2107(t *testing.T) {
	first, last := [2]uint16{1<<5 | 1, 0}, [2]uint16{127<<9 | 12<<5 | 31, 23<<11 | 59<<5 | 29}
	for _, c := range []struct {
		at   time.Time
		want [2]uint16
	}{
		{time.Date(1979, 12, 31, 23, 59, 59, 0, time.UTC), first},
		{time.Date(1980, 1, 1, 0, 0, 0, 0, time.UTC), first},
		{time.Date(2024, 5, 6, 7, 8, 10, 0, time.UTC), [2]uint16{44<<9 | 5<<5 | 6, 7<<11 | 8<<5 | 5}},
		{time.Date(2107, 12, 31, 23, 59, 58, 0, time.UTC), last},
		{time.Date(2108, 1, 1, 0, 0, 0, 0, time.UTC), last},
		{time.UnixMilli(math.MaxInt64), last},
	} {
		date, clock := dosTime(c.at)
		if got := [2]uint16{date, clock}; got != c.want {
			t.Errorf("dosTime(%v) = %v, want %v", c.at, got, c.want)
		}
	}
}

// Rule R10: every connection is defensive and bounded, in memory and in a
// file.
func TestConnectionIsDefensiveAndBounded(t *testing.T) {
	ctx := context.Background()
	for _, path := range []string{Memory, filepath.Join(t.TempDir(), "r10.amqhora")} {
		c, err := Create(ctx, path)
		if err != nil {
			t.Fatal(err)
		}
		// defensive: writable_schema is a no-op, so the schema cannot be written
		if _, err := c.conn.ExecContext(ctx, "PRAGMA writable_schema = ON"); err != nil {
			t.Fatal(err)
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE sqlite_schema SET sql = sql WHERE name = 'nodes'"); err == nil {
			t.Errorf("%s: sqlite_schema was written", path)
		}
		for _, l := range []struct{ id, want int }{
			{sqlite3.SQLITE_LIMIT_LENGTH, maxValueBytes},
			{sqlite3.SQLITE_LIMIT_SQL_LENGTH, maxSQLBytes},
		} {
			if got, err := sqlite.Limit(c.conn.Conn, l.id, -1); err != nil || got != l.want {
				t.Errorf("%s: limit %d is %d, want %d (%v)", path, l.id, got, l.want, err)
			}
		}
		// the limit is enforced
		if _, err := c.conn.ExecContext(ctx, "SELECT zeroblob(?)", maxValueBytes+1); err == nil {
			t.Errorf("%s: a value longer than the limit was made", path)
		}
		if _, err := c.conn.ExecContext(ctx, "SELECT 1 -- "+strings.Repeat("x", maxSQLBytes)); err == nil {
			t.Errorf("%s: a statement longer than the limit ran", path)
		}
		if err := c.Close(); err != nil {
			t.Fatal(err)
		}
	}
}

// Role reads the column nodes.role as it is stored: nil without one, CORRUPT
// for text that is not UTF-8, NOT_FOUND for an unknown node.
func TestRole(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	if role, found, err := c.Role(ctx, f); err != nil || found || role != "" {
		t.Fatalf("got %q %v %v", role, found, err)
	}
	if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET role = 'main-document' WHERE id = ?", f[:]); err != nil {
		t.Fatal(err)
	}
	if role, found, err := c.Role(ctx, f); err != nil || !found || role != "main-document" {
		t.Fatalf("got %q %v %v", role, found, err)
	}
	if _, _, err := c.Role(ctx, MustParseID("ffffffffffffffffffffffffffffffff")); !errors.Is(err, ErrNotFound) {
		t.Fatalf("got %v", err)
	}
	for _, bad := range []string{"CAST(x'61ff' AS TEXT)"} { // a STRICT table stores nothing else
		if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET role = "+bad+" WHERE id = ?", f[:]); err != nil {
			t.Fatal(err)
		}
		if _, _, err := c.Role(ctx, f); !errors.Is(err, ErrCorrupt) {
			t.Fatalf("%s: got %v", bad, err)
		}
		// the node itself still reads
		get[Node](t)(c.Node(ctx, f))
	}
}

// A copy walks below the copied node without trusting the file to be
// acyclic: a loop of folders in a damaged file is CORRUPT, not a walk
// without end, and nothing changes.
func TestCopyOfAFolderInsideItselfIsCorrupt(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	a := get[ID](t)(c.CreateFolder(ctx, RootID, "a"))
	b := get[ID](t)(c.CreateFolder(ctx, a, "b"))
	get[ID](t)(c.CreateFile(ctx, b, "f"))
	damage(t, ctx, c, fmt.Sprintf("UPDATE nodes SET parent_id = x'%x' WHERE id = x'%x'", b[:], a[:]))
	before := get[idump.Dump](t)(c.dumpView(ctx))
	for _, from := range []ID{a, b} {
		if _, err := c.Copy(ctx, from, RootID); !errors.Is(err, ErrCorrupt) {
			t.Fatalf("%v, want CORRUPT", err)
		}
	}
	if !reflect.DeepEqual(get[idump.Dump](t)(c.dumpView(ctx)), before) {
		t.Fatal("a failed copy changed the container")
	}
}
