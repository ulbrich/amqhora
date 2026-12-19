package amqhora_test

import (
	"context"
	"crypto/ed25519"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

// A read-only open does not check CHECK constraints (SPECIFICATION R10), so
// a row whose values lie outside the schema's domain reaches the reads. Each
// read that touches such a value gives CORRUPT; no read panics, fails with a
// driver's error or hands the value on as if it were valid. Every library
// runs the same table.
type damagedRow struct {
	name    string
	damage  []string
	target  string   // the node the damage is in: "f" (default), "d" or "root"
	corrupt []string // the reads that give CORRUPT
	ok      []string // the reads that succeed
}

var (
	nodeReads    = []string{"node", "children", "export", "merge"}
	rootReads    = []string{"node", "export", "merge"}
	versionReads = []string{"versions", "merge"}
	contentReads = []string{"read", "stream", "export", "merge"}
	sigReads     = []string{"sigs", "verify", "merge"}
	keyReads     = []string{"keys", "unlock", "merge"}
)

var damagedRows = []damagedRow{
	// nodes
	{"a type outside the domain", []string{"UPDATE nodes SET type = 'weird' WHERE name = 'f'"}, "", nodeReads, nil},
	{"is_writable 2", []string{"UPDATE nodes SET is_writable = 2 WHERE name = 'f'"}, "", nodeReads, nil},
	{"is_writable -1", []string{"UPDATE nodes SET is_writable = -1 WHERE name = 'f'"}, "", nodeReads, nil},
	{"is_deletable 2", []string{"UPDATE nodes SET is_deletable = 2 WHERE name = 'f'"}, "", nodeReads, nil},
	{"keep_copies -1", []string{"UPDATE nodes SET keep_copies = -1 WHERE name = 'f'"}, "", nodeReads, nil},
	{"a name that is a number", []string{"UPDATE nodes SET name = 5 WHERE name = 'f'"}, "", nodeReads, nil},
	{"a name that is a real", []string{"UPDATE nodes SET name = 1.5 WHERE name = 'f'"}, "", nodeReads, nil},
	{"an empty name", []string{"UPDATE nodes SET name = '' WHERE name = 'f'"}, "", nodeReads, nil},
	{"a name with a slash", []string{"UPDATE nodes SET name = 'a/b' WHERE name = 'f'"}, "", nodeReads, nil},
	{"the name ..", []string{"UPDATE nodes SET name = '..' WHERE name = 'f'"}, "", nodeReads, nil},
	{"a name with a line feed", []string{"UPDATE nodes SET name = 'a' || char(10) || 'b' WHERE name = 'f'"}, "", nodeReads, nil},
	{"a name of 256 bytes", []string{"UPDATE nodes SET name = printf('%.256c', 'n') WHERE name = 'f'"}, "", nodeReads, nil},
	{"a sealed name without name_mac", []string{"UPDATE nodes SET name = x'0102' WHERE name = 'f'"}, "", nodeReads, nil},
	{"a sealed name with a name_mac of 1 byte", []string{
		"UPDATE nodes SET name = x'0102', name_mac = x'01' WHERE name = 'f'"}, "", nodeReads, nil},
	{"a plain name with a name_mac", []string{"UPDATE nodes SET name_mac = zeroblob(32) WHERE name = 'f'"}, "", nodeReads, nil},
	{"a node ID of 1 byte", []string{"UPDATE nodes SET id = x'01' WHERE name = 'f'"}, "",
		[]string{"children", "export", "merge"}, nil},
	{"a folder without a parent", []string{"UPDATE nodes SET parent_id = NULL WHERE name = 'd'"}, "d",
		[]string{"node", "merge"}, nil},
	{"a folder with a head", []string{"UPDATE nodes SET head_version_id = " +
		"(SELECT head_version_id FROM nodes WHERE name = 'f') WHERE name = 'd'"}, "d", nodeReads, nil},
	{"a folder with keep_copies 5", []string{"UPDATE nodes SET keep_copies = 5 WHERE name = 'd'"}, "d", nodeReads, nil},
	{"a root in the trash", []string{"UPDATE nodes SET deleted_at = 1 WHERE type = 'root'"}, "root", rootReads, nil},
	{"a root with a name", []string{"UPDATE nodes SET name = 'r' WHERE type = 'root'"}, "root", rootReads, nil},
	{"times at the limits of 64 bits", []string{
		"UPDATE nodes SET created_at = 9223372036854775807, updated_at = -9223372036854775808, " +
			"changed_at = 9223372036854775807, deleted_at = -9223372036854775808 WHERE name = 'g2'",
		"UPDATE nodes SET created_at = -9223372036854775808, updated_at = 9223372036854775807, " +
			"changed_at = -9223372036854775808 WHERE name = 'f'",
		"UPDATE versions SET created_at = 9223372036854775807, deleted_at = -9223372036854775808 " +
			"WHERE parent_id IS NULL"}, "", nil, []string{"node", "children", "versions", "read", "merge"}},
	// versions
	{"a version 1.0", []string{"UPDATE versions SET version = '1.0' WHERE parent_id IS NULL"}, "", versionReads, nil},
	{"a version x", []string{"UPDATE versions SET version = 'x' WHERE parent_id IS NULL"}, "", versionReads, nil},
	{"a media type without a slash", []string{"UPDATE versions SET media_type = 'text'"}, "", versionReads, nil},
	{"a comment that is a number", []string{"UPDATE versions SET comment = 5"}, "", versionReads, nil},
	{"a comment of 64 KiB + 1", []string{"UPDATE versions SET comment = printf('%.65537c', 'c')"}, "", versionReads, nil},
	{"an author that is a number", []string{"UPDATE versions SET created_by = 5"}, "", versionReads, nil},
	{"an author of 1 KiB + 1", []string{"UPDATE versions SET created_by = printf('%.1025c', 'a')"}, "", versionReads, nil},
	// blobs and chunks
	{"a blob of size -1", []string{"UPDATE blobs SET size = -1"}, "",
		[]string{"versions", "read", "stream", "export", "merge"}, nil},
	{"a hash of 1 byte", []string{
		"UPDATE blob_chunks SET blob_hash = x'01' WHERE blob_hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
		"UPDATE blobs SET hash = x'01' WHERE hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
		"UPDATE versions SET blob_hash = x'01' WHERE parent_id IS NULL"}, "", versionReads, nil},
	{"a compression outside the domain", []string{"UPDATE blobs SET compression = 'gzip'"}, "", contentReads, nil},
	{"an encryption outside the domain", []string{"UPDATE blobs SET encryption = 'rot13'"}, "",
		[]string{"versions", "read", "stream", "export", "merge"}, nil},
	{"a chunk with seq -1", []string{"UPDATE blob_chunks SET seq = -1"}, "", contentReads, nil},
	{"a chunk of size 0", []string{"UPDATE blob_chunks SET size = 0"}, "", contentReads, nil},
	{"a chunk of size -1", []string{"UPDATE blob_chunks SET size = -1"}, "", contentReads, nil},
	{"a chunk of 64 MiB + 1", []string{"UPDATE blob_chunks SET size = 67108865"}, "", contentReads, nil},
	// properties
	{"an empty node property key", []string{"UPDATE node_properties SET key = ''"}, "", []string{"props", "merge"}, nil},
	{"a node property key of 256 bytes", []string{"UPDATE node_properties SET key = printf('%.256c', 'k')"}, "",
		[]string{"props", "merge"}, nil},
	{"a node property of 64 KiB + 1", []string{"UPDATE node_properties SET value = printf('%.65537c', 'v')"}, "",
		[]string{"props", "merge"}, nil},
	{"an empty container property key", []string{"UPDATE container_properties SET key = ''"}, "",
		[]string{"cprops", "merge"}, nil},
	{"a container property of 64 KiB + 1", []string{"UPDATE container_properties SET value = printf('%.65537c', 'v')"},
		"", []string{"cprops", "merge"}, nil},
	// previews
	{"a preview of 8 px", []string{"UPDATE previews SET max_px = 8"}, "", []string{"previews", "merge"}, nil},
	{"a preview as GIF", []string{"UPDATE previews SET media_type = 'image/gif'"}, "", []string{"previews", "merge"}, nil},
	{"a preview's encryption outside the domain", []string{"UPDATE previews SET encryption = 'rot13'"}, "",
		[]string{"previews", "merge"}, nil},
	// signatures
	{"a signature's scope outside the domain", []string{"UPDATE signatures SET scope = 'file'"}, "", sigReads, nil},
	{"a signature's scheme outside the domain", []string{"UPDATE signatures SET scheme = 'rsa'"}, "", sigReads, nil},
	{"a container signature with a version", []string{"UPDATE signatures SET scope = 'container'"}, "", sigReads, nil},
	{"an ed25519 public key of 31 bytes", []string{"UPDATE signatures SET public_key = substr(public_key, 2)"}, "",
		sigReads, nil},
	{"an ed25519 signature of 63 bytes", []string{"UPDATE signatures SET signature = substr(signature, 2)"}, "",
		sigReads, nil},
	{"a signer of 1 KiB + 1", []string{"UPDATE signatures SET signer = printf('%.1025c', 's')"}, "", sigReads, nil},
	// tombstones
	{"a tombstone's kind outside the domain", []string{"UPDATE tombstones SET kind = 'file'"}, "",
		[]string{"merge"}, nil},
	{"a version tombstone without a file", []string{"UPDATE tombstones SET kind = 'version'"}, "", []string{"merge"}, nil},
	{"a node tombstone with a file", []string{"UPDATE tombstones SET node_id = id"}, "", []string{"merge"}, nil},
	{"a tombstone ID of 1 byte", []string{"UPDATE tombstones SET id = x'01'"}, "", []string{"merge"}, nil},
	// extension tables
	{"an extension table name outside the domain", []string{"UPDATE extension_tables SET name = 'Notes'"}, "",
		[]string{"ext", "merge"}, nil},
	{"an empty extension purpose", []string{"UPDATE extension_tables SET purpose = ''"}, "",
		[]string{"ext", "merge"}, nil},
	{"an empty extension owner", []string{"UPDATE extension_tables SET owner = ''"}, "", []string{"ext", "merge"}, nil},
	// encryption keys
	{"a kdf outside the domain", []string{"UPDATE encryption_keys SET kdf = 'scrypt'"}, "", keyReads, nil},
	{"argon2id without kdf_params", []string{"UPDATE encryption_keys SET kdf = 'argon2id'"}, "", keyReads, nil},
	{"raw with kdf_params", []string{"UPDATE encryption_keys SET kdf_params = '{}'"}, "", keyReads, nil},
	{"a wrapping ID of 1 byte", []string{"UPDATE encryption_keys SET id = x'01'"}, "", keyReads, nil},
	{"a key ID of 1 byte", []string{"UPDATE encryption_keys SET key_id = x'01'"}, "", keyReads, nil},
	{"a key label of 1 KiB + 1", []string{"UPDATE encryption_keys SET label = printf('%.1025c', 'l')"}, "",
		keyReads, nil},
}

// allReads are the reads of each case; a read the case does not name may
// succeed or fail with any of the format's codes.
var allReads = []string{"node", "children", "versions", "read", "stream", "export", "merge", "check", "dump", "props",
	"cprops", "previews", "sigs", "verify", "keys", "unlock", "ext"}

func TestDamagedRowsOpenedReadOnly(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	base, empty := filepath.Join(dir, "base.amqhora"), filepath.Join(dir, "empty.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, base))
	check(t, c.Close())
	copyFile(t, base, empty) // the same container, for merges that read every row
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, base))
	d := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "d"))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, d, "f"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("one")), amqhora.WithMediaType("text/plain"),
		amqhora.WithComment("c"), amqhora.WithAuthor("a")))
	head := must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("two"))))
	check(t, c.NodeProperties().Set(ctx, f, "k", "v"))
	check(t, c.Properties().Set(ctx, "ck", "cv"))
	check(t, c.Previews().Set(ctx, f, png("t"), 64))
	sig := must[amqhora.ID](t)(c.Signatures().SignVersion(ctx, f, head, ed25519.NewKeyFromSeed(make([]byte, 32)), "s"))
	check(t, c.Extensions().Register(ctx, "x_notes", "notes", "app"))
	g := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "g"))
	check(t, c.Trash().Delete(ctx, g))
	check(t, c.Trash().Purge(ctx, g))
	g2 := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "g2"))
	check(t, c.Trash().Delete(ctx, g2))
	key := make([]byte, 32)
	must[amqhora.ID](t)(c.Encryption().AddKey(ctx, key, "app"))
	check(t, c.Close())

	targets := map[string][2]amqhora.ID{"": {f, d}, "d": {d, amqhora.RootID}, "root": {amqhora.RootID, amqhora.RootID}}
	for i, tc := range damagedRows {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(dir, fmt.Sprintf("damaged-%d.amqhora", i))
			copyFile(t, base, path)
			damageRows(t, path, tc.damage)
			target := targets[tc.target]
			r := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhora.ReadOnly()))
			defer r.Close()
			reads := map[string]func() error{
				"node":     func() error { _, err := r.Node(ctx, target[0]); return err },
				"children": func() error { _, err := r.Children(ctx, target[1]); return err },
				"versions": func() error { _, err := r.Versions(ctx, f); return err },
				"read":     func() error { _, err := r.Read(ctx, f); return err },
				"stream": func() error {
					rd, err := r.OpenReader(ctx, f)
					if err != nil {
						return err
					}
					_, err = io.Copy(io.Discard, rd)
					return errors.Join(err, rd.Close())
				},
				"export": func() error {
					_, err := r.Export(ctx, filepath.Join(t.TempDir(), "export.zip"), amqhora.ArchiveZIP, amqhora.RootID)
					return err
				},
				// into a copy that holds only the root, so that the merge reads every row
				"merge": func() error {
					from := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhora.ReadOnly()))
					defer from.Close()
					if err := from.Encryption().UnlockWithKey(ctx, key); err != nil {
						return err
					}
					into := filepath.Join(t.TempDir(), "into.amqhora")
					copyFile(t, empty, into)
					w := must[*amqhora.Container](t)(amqhora.Open(ctx, into))
					defer w.Close()
					_, err := w.Merge(ctx, from)
					return err
				},
				"check":    func() error { _, err := r.Maintenance().Check(ctx, true); return err },
				"dump":     func() error { _, err := amqhoratest.DumpOf(ctx, r); return err },
				"props":    func() error { _, err := r.NodeProperties().All(ctx, f); return err },
				"cprops":   func() error { _, err := r.Properties().All(ctx); return err },
				"previews": func() error { _, err := r.Previews().All(ctx, f); return err },
				"sigs":     func() error { _, err := r.Signatures().All(ctx); return err },
				"verify":   func() error { _, err := r.Signatures().Verify(ctx, sig); return err },
				"keys":     func() error { _, err := r.Encryption().Keys(ctx); return err },
				"unlock":   func() error { return r.Encryption().UnlockWithKey(ctx, key) },
				"ext":      func() error { _, err := r.Extensions().All(ctx); return err },
			}
			for _, name := range allReads {
				got := outcome(reads[name])
				switch {
				case slices.Contains(tc.corrupt, name):
					if got != string(amqhora.CodeCorrupt) {
						t.Errorf("%s: %s, want CORRUPT", name, got)
					}
				case slices.Contains(tc.ok, name):
					if got != "ok" {
						t.Errorf("%s: %s, want success", name, got)
					}
				case strings.HasPrefix(got, "PANIC") || strings.HasPrefix(got, "ERR"):
					t.Errorf("%s: %s, want success or one of the format's codes", name, got)
				}
			}
		})
	}
}

func outcome(read func() error) (s string) {
	defer func() {
		if p := recover(); p != nil {
			s = fmt.Sprintf("PANIC(%v)", p)
		}
	}()
	err := read()
	var e *amqhora.Error
	switch {
	case err == nil:
		return "ok"
	case errors.As(err, &e):
		return string(e.Code)
	default:
		return "ERR(" + err.Error() + ")"
	}
}

func copyFile(t *testing.T, from, to string) {
	t.Helper()
	check(t, os.WriteFile(to, must[[]byte](t)(os.ReadFile(from)), 0o600))
}

// damageRows runs damage with CHECK constraints, foreign keys and the
// triggers set aside, then puts the triggers back.
func damageRows(t *testing.T, path string, damage []string) {
	t.Helper()
	ctx := context.Background()
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	db.SetMaxOpenConns(1) // the pragmas hold for their connection
	rows := must[*sql.Rows](t)(db.QueryContext(ctx, "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'"))
	var names, sqls []string
	for rows.Next() {
		var name, text string
		check(t, rows.Scan(&name, &text))
		names, sqls = append(names, name), append(sqls, text)
	}
	check(t, rows.Close())
	stmts := []string{"PRAGMA foreign_keys = 0", "PRAGMA ignore_check_constraints = 1"}
	for _, name := range names {
		stmts = append(stmts, "DROP TRIGGER "+name)
	}
	stmts = append(append(stmts, damage...), sqls...)
	for _, s := range stmts {
		if _, err := db.ExecContext(ctx, s); err != nil {
			t.Fatalf("%s: %v", s, err)
		}
	}
}
