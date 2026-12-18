package amqhora_test

import (
	"archive/zip"
	"bytes"
	"context"
	"database/sql"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

// ---------------------------------------------------------------------------
// Export

func TestZIPExportSetsTheUTF8FlagForNonASCIINames(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	names := []string{"plain.txt", "é.txt", "\ufeffbom", "\ufeff", "a\uffff", strings.Repeat("ü", 127)}
	for _, name := range names {
		must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, name))
	}
	must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Ordner ✓"))
	out := filepath.Join(dir, "out.zip")
	must[int](t)(c.Export(ctx, out, amqhora.ArchiveZIP, amqhora.RootID))
	r := must[*zip.ReadCloser](t)(zip.OpenReader(out))
	defer r.Close()
	if len(r.File) != len(names)+1 {
		t.Fatalf("%d entries", len(r.File))
	}
	for _, f := range r.File {
		ascii := f.Name == "plain.txt"
		if got := f.Flags&0x800 != 0; got == ascii {
			t.Errorf("%q: UTF-8 flag %v", f.Name, got)
		}
	}
}

// insertChain adds a chain of n folders below the root behind the library's
// back, each named name, and returns the ID of the deepest; a damaged file if
// n > 255.
func insertChain(t *testing.T, path string, n int, name string) amqhora.ID {
	t.Helper()
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	tx := must[*sql.Tx](t)(db.Begin())
	parent := amqhora.RootID
	for i := 1; i <= n; i++ {
		id := must[amqhora.ID](t)(amqhora.ParseID(fmt.Sprintf("01d00000-0000-7000-8000-%012x", i)))
		must[sql.Result](t)(tx.Exec("INSERT INTO nodes (id, parent_id, type, name, change_count, created_at, updated_at, "+
			"changed_at) VALUES (?, ?, 'folder', ?, 0, 1, 1, 1)", id[:], parent[:], name))
		parent = id
	}
	check(t, tx.Commit())
	return parent
}

// A node more than 255 levels below the root, which only a damaged file can
// hold, makes every export CORRUPT, and nothing is written (decision E3).
func TestExportOfATreeDeeperThan255LevelsIsCorrupt(t *testing.T) {
	ctx := context.Background()
	id := func(i int) amqhora.ID {
		return must[amqhora.ID](t)(amqhora.ParseID(fmt.Sprintf("01d00000-0000-7000-8000-%012x", i)))
	}
	for _, depth := range []int{255, 256, 300} {
		dir := t.TempDir()
		path := filepath.Join(dir, "c.amqhora")
		check(t, must[*amqhora.Container](t)(amqhora.Create(ctx, path)).Close())
		insertChain(t, path, depth, "n")
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		for _, from := range []amqhora.ID{amqhora.RootID, id(1), id(200), id(255)} {
			for _, format := range []amqhora.Archive{amqhora.ArchiveFolder, amqhora.ArchiveZIP, amqhora.ArchiveSQLar} {
				out := filepath.Join(dir, "out")
				_, err := c.Export(ctx, out, format, from)
				if depth == 255 {
					check(t, err)
					check(t, os.RemoveAll(out))
					continue
				}
				if !errors.Is(err, amqhora.ErrCorrupt) {
					t.Errorf("depth %d from %s %s: %v", depth, from, format, err)
				}
				if _, err := os.Lstat(out); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("depth %d from %s %s: the export left %s", depth, from, format, out)
				}
			}
		}
		// a folder deeper than 255 levels, exported on its own
		if depth > 255 {
			if _, err := c.Export(ctx, filepath.Join(dir, "deep.zip"), amqhora.ArchiveZIP, id(256)); !errors.Is(err,
				amqhora.ErrCorrupt) {
				t.Errorf("depth %d from the node at 256: %v", depth, err)
			}
		}
		check(t, c.Close())
	}
}

// File times are set from seconds and nanoseconds: also outside the years
// 1678 to 2262, where time.UnixNano overflows, and in year 1, which
// os.Chtimes leaves unset. A file system may hold a narrower range (ext4:
// 1901 to 2446) and clamps.
func TestFolderExportTimesOutsideTheNanosecondRange(t *testing.T) {
	ctx := context.Background()
	for _, when := range []time.Time{
		time.Date(2300, 1, 2, 3, 4, 5, 6e6, time.UTC),
		time.Date(1600, 1, 2, 3, 4, 5, 0, time.UTC),
		time.Date(1, 1, 1, 0, 0, 0, 0, time.UTC),
	} {
		dir := t.TempDir()
		c := exchangeContainer(t, dir, "c.amqhora", amqhoratest.WithClock(fixedClock(when)))
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
		must[int](t)(c.Export(ctx, filepath.Join(dir, "out"), amqhora.ArchiveFolder, amqhora.RootID))
		got := must[os.FileInfo](t)(os.Stat(filepath.Join(dir, "out", "f"))).ModTime().UTC()
		switch {
		// exact, or clamped to the file system's last moment (APFS on macOS
		// stores nanoseconds in 64 bits and ends in April 2262)
		case when.Year() > 2262 && !got.Equal(when) && (got.After(when) || got.Year() < 2262):
			t.Errorf("%v: modified %v", when, got)
		case when.Year() < 1678 && got.Year() >= 1970: // unset (now) or wrapped
			t.Errorf("%v: modified %v", when, got)
		}
	}
}

func TestFolderExportComparesNamesBySimpleLowercase(t *testing.T) {
	ctx := context.Background()
	for _, pair := range []struct {
		a, b  string
		clash bool
	}{
		{"İ", "i", true},   // U+0130 maps to U+0069
		{"Σ", "ς", false},  // no final-sigma rule: σ is not ς
		{"Σ", "σ", true},   //
		{"ǅ", "ǆ", true},   // titlecase
		{"ẞ", "ß", true},   // U+1E9E maps to U+00DF
		{"ß", "ss", false}, // no mapping to several code points
		{"K", "k", true},   // U+212A Kelvin sign
	} {
		dir := t.TempDir()
		c := exchangeContainer(t, dir, "c.amqhora")
		for _, name := range []string{pair.a, pair.b} {
			must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, name))
		}
		_, err := c.Export(ctx, filepath.Join(dir, "out"), amqhora.ArchiveFolder, amqhora.RootID)
		// the simple mapping lets a pair that does not clash through; a file
		// system that folds more (APFS on macOS treats ς and σ as one name)
		// refuses it, and the export fails without leaving anything behind
		folded := !pair.clash && errors.Is(err, amqhora.ErrUnportableName) && strings.Contains(err.Error(), "clashes with another in the file system")
		if pair.clash && !errors.Is(err, amqhora.ErrUnportableName) || !pair.clash && err != nil && !folded {
			t.Errorf("%q and %q: %v", pair.a, pair.b, err)
		}
		if err != nil {
			if _, statErr := os.Lstat(filepath.Join(dir, "out")); !errors.Is(statErr, os.ErrNotExist) {
				t.Errorf("%q and %q: the failed export left %v", pair.a, pair.b, statErr)
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Import

func TestImportSQLarWithAHugeDeclaredSize(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	for i, data := range [][]byte{deflate(t, []byte("hello")), []byte("hello")} {
		path := filepath.Join(dir, fmt.Sprintf("huge%d.sqlar", i))
		newSQLar(t, path, []any{"a", 0o100644, 0, int64(math.MaxInt64), data})
		if _, err := c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
			t.Fatalf("%d: %v", i, err)
		}
	}
}

// craftedEntry is one entry of a ZIP file written byte by byte.
type craftedEntry struct {
	name       string
	data       []byte
	flags      uint16
	crc        *uint32 // nil: the right one
	size       uint32  // in the directory, 0: len(data)
	localStart int     // the entry whose local header the directory points to, -1: its own
}

// writeCraftedZIP writes stored entries; the central directory may differ from the
// local headers.
func writeCraftedZIP(t *testing.T, path string, entries []craftedEntry) {
	t.Helper()
	var out bytes.Buffer
	le := func(v ...any) {
		for _, x := range v {
			check(t, binary.Write(&out, binary.LittleEndian, x))
		}
	}
	offsets := make([]uint32, len(entries))
	for i, e := range entries {
		offsets[i] = uint32(out.Len())
		crc := crc32.ChecksumIEEE(e.data)
		le(uint32(0x04034b50), uint16(20), e.flags, uint16(0), uint16(0), uint16(0x21), crc, uint32(len(e.data)),
			uint32(len(e.data)), uint16(len(e.name)), uint16(0))
		out.WriteString(e.name)
		out.Write(e.data)
	}
	start := out.Len()
	for i, e := range entries {
		crc := crc32.ChecksumIEEE(e.data)
		if e.crc != nil {
			crc = *e.crc
		}
		size := uint32(len(e.data))
		if e.size != 0 {
			size = e.size
		}
		offset := offsets[i]
		if e.localStart >= 0 {
			offset = offsets[e.localStart]
		}
		le(uint32(0x02014b50), uint16(20), uint16(20), e.flags, uint16(0), uint16(0), uint16(0x21), crc, size, size,
			uint16(len(e.name)), uint16(0), uint16(0), uint16(0), uint16(0), uint32(0), offset)
		out.WriteString(e.name)
	}
	le(uint32(0x06054b50), uint16(0), uint16(0), uint16(len(entries)), uint16(len(entries)),
		uint32(out.Len()-start), uint32(start), uint16(0))
	check(t, os.WriteFile(path, out.Bytes(), 0o644))
}

func TestImportZIPGoesByTheCentralDirectory(t *testing.T) {
	ctx := context.Background()
	zero := uint32(0)
	for _, tc := range []struct {
		name    string
		entries []craftedEntry
		want    map[string]string // nil: ErrDamagedArchive
	}{
		// the data-descriptor flag without a descriptor: damaged (SPECIFICATION 2.13)
		{"descriptor flag", []craftedEntry{{name: "f", data: []byte("hello"), flags: 8, localStart: -1}}, nil},
		{"CRC 0 of content", []craftedEntry{{name: "f", data: []byte("hello"), crc: &zero, localStart: -1}}, nil},
		{"CRC 0 of nothing", []craftedEntry{{name: "f", data: []byte{}, crc: &zero, localStart: -1}},
			map[string]string{"f": ""}},
		// g covers f's data and g's local header: they overlap
		{"overlap", []craftedEntry{{name: "f", data: []byte("hello"), localStart: -1},
			{name: "g", data: []byte("world"), crc: &zero, size: 5 + 31 + 5, localStart: 0}}, nil},
	} {
		dir := t.TempDir()
		c := exchangeContainer(t, dir, "c.amqhora")
		path := filepath.Join(dir, "a.zip")
		writeCraftedZIP(t, path, tc.entries)
		_, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID)
		if tc.want == nil {
			if !errors.Is(err, amqhora.ErrDamagedArchive) {
				t.Errorf("%s: %v", tc.name, err)
			}
			continue
		}
		if err != nil {
			t.Errorf("%s: %v", tc.name, err)
		} else if got := tree(t, c); !reflect.DeepEqual(got, tc.want) {
			t.Errorf("%s: %q", tc.name, got)
		}
	}
}

// The check order of an archive import (decisions E2, E4): the target first
// (ErrNotFound, ErrNotAFolder), then the structure of the whole archive, then
// the entries one by one. Two entries that share a local header, or whose
// local header and data overlap, make the archive damaged. Nothing is written
// before all of it passes.
func TestImportZIPChecksTheTargetThenTheArchiveThenTheEntries(t *testing.T) {
	ctx := context.Background()
	zero := uint32(0)
	for _, tc := range []struct {
		name    string
		entries []craftedEntry
	}{
		// the second entry's directory record points to the first's local
		// header; their content is the same, so either reads right
		{"shared local header", []craftedEntry{{name: "f", data: []byte("hello"), localStart: -1},
			{name: "g", data: []byte("hello"), localStart: 0}}},
		// a directory shares the local header of a file
		{"directory shares a local header", []craftedEntry{{name: "f", data: []byte{}, localStart: -1},
			{name: "d/", localStart: 0}}},
		// the first entry's data runs into the second entry's local header
		{"overlap", []craftedEntry{{name: "f", data: []byte("hello"), size: 10, localStart: -1},
			{name: "g", data: []byte("world"), localStart: -1}}},
		{"CRC 0 after the first entry", []craftedEntry{{name: "f", data: []byte("hello"), localStart: -1},
			{name: "g", data: []byte("world"), crc: &zero, localStart: -1}}},
		{"out of range after the first entry", []craftedEntry{{name: "f", data: []byte("hello"), localStart: -1},
			{name: "g", data: []byte("world"), size: 5000, localStart: -1}}},
	} {
		dir := t.TempDir()
		c := exchangeContainer(t, dir, "c.amqhora")
		// "f" is taken in the root: the first entry fails with ErrNameTaken
		// unless the damage is found first
		file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
		empty := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "empty"))
		path := filepath.Join(dir, "a.zip")
		writeCraftedZIP(t, path, tc.entries)
		before := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
		for _, step := range []struct {
			into amqhora.ID
			want error
		}{
			{must[amqhora.ID](t)(amqhora.ParseID("01d00000-0000-7000-8000-000000000999")), amqhora.ErrNotFound},
			{file, amqhora.ErrNotAFolder},
			{amqhora.RootID, amqhora.ErrDamagedArchive},
			{empty, amqhora.ErrDamagedArchive},
		} {
			if _, err := c.Import(ctx, path, amqhora.ArchiveZIP, step.into); !errors.Is(err, step.want) {
				t.Errorf("%s into %s: %v, want %v", tc.name, step.into, err, step.want)
			}
		}
		if after := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c)); !reflect.DeepEqual(before, after) {
			t.Errorf("%s: the failed import changed something", tc.name)
		}
	}
}

// ---------------------------------------------------------------------------
// Damaged files

// Stored text that is not valid UTF-8 is damage: ErrCorrupt where it is read,
// ErrNotAContainer in meta.
func TestStoredTextThatIsNotUTF8(t *testing.T) {
	ctx := context.Background()
	setup := func(t *testing.T) (string, amqhora.ID) {
		path := filepath.Join(t.TempDir(), "c.amqhora")
		c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain"),
			amqhora.WithComment("c"), amqhora.WithAuthor("a")))
		check(t, c.Properties().Set(ctx, "k", "v"))
		check(t, c.Close())
		return path, f
	}
	bad := "CAST(x'61ff' AS TEXT)"
	for _, tc := range []struct {
		query string
		op    func(c *amqhora.Container, f amqhora.ID) error
	}{
		{"UPDATE nodes SET name = " + bad + " WHERE type = 'file'", func(c *amqhora.Container, f amqhora.ID) error {
			_, err := c.Children(ctx, amqhora.RootID)
			return err
		}},
		{"UPDATE versions SET comment = " + bad,
			func(c *amqhora.Container, f amqhora.ID) error { _, err := c.Versions(ctx, f); return err }},
		{"UPDATE versions SET created_by = " + bad,
			func(c *amqhora.Container, f amqhora.ID) error { _, err := c.Versions(ctx, f); return err }},
		{"UPDATE versions SET media_type = 'text/' || " + bad,
			func(c *amqhora.Container, f amqhora.ID) error { _, err := c.Versions(ctx, f); return err }},
		{"UPDATE container_properties SET value = " + bad,
			func(c *amqhora.Container, f amqhora.ID) error { _, err := c.Properties().All(ctx); return err }},
		{"UPDATE container_properties SET value = " + bad,
			func(c *amqhora.Container, f amqhora.ID) error { _, _, err := c.Properties().Get(ctx, "k"); return err }},
		{"UPDATE container_properties SET key = " + bad,
			func(c *amqhora.Container, f amqhora.ID) error { _, err := amqhoratest.DumpOf(ctx, c); return err }},
	} {
		path, f := setup(t)
		withoutTrigger(t, path, "versions_immutable", tc.query)
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		if err := tc.op(c, f); !errors.Is(err, amqhora.ErrCorrupt) {
			t.Errorf("%s: %v", tc.query, err)
		}
		c.Close()
	}
	for _, query := range []string{
		"UPDATE meta SET value = " + bad + " WHERE key = 'created_by'",
		"INSERT INTO meta (key, value) VALUES (" + bad + ", 'x')",
	} {
		path, _ := setup(t)
		rawSQL(t, path, query)
		if _, err := amqhora.Open(ctx, path); !errors.Is(err, amqhora.ErrNotAContainer) {
			t.Errorf("%s: %v", query, err)
		}
	}
}

// withoutTrigger runs query behind the library's back with a trigger of the
// schema dropped for the time.
func withoutTrigger(t *testing.T, path, trigger, query string) {
	t.Helper()
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	var text string
	check(t, db.QueryRow("SELECT sql FROM sqlite_schema WHERE name = ?", trigger).Scan(&text))
	for _, q := range []string{"DROP TRIGGER " + trigger, query, text} {
		must[sql.Result](t)(db.Exec(q))
	}
}

// PathOf does not cut a damaged chain of parents short.
func TestPathOfADamagedDeepChainIsCorrupt(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	check(t, must[*amqhora.Container](t)(amqhora.Create(ctx, path)).Close())
	deepest := insertChain(t, path, 300, "n")
	c := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	if _, err := c.PathOf(ctx, deepest); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("depth 300: %v", err)
	}
	at255 := must[amqhora.ID](t)(amqhora.ParseID(fmt.Sprintf("01d00000-0000-7000-8000-%012x", 255)))
	if got := must[string](t)(c.PathOf(ctx, at255)); got != strings.TrimSuffix(strings.Repeat("n/", 255), "/") {
		t.Fatalf("depth 255: %q", got)
	}
}

// A version that is its own parent and a huge keep_copies: pruning ends, and
// keeps what keep_copies = NULL keeps.
func TestPruneEndsOnAVersionThatIsItsOwnParent(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	var dumps []amqhoratest.Dump
	for i, keep := range []string{"9223372036854775807", "NULL"} {
		path := filepath.Join(dir, fmt.Sprintf("c%d.amqhora", i))
		c := must[*amqhora.Container](t)(amqhora.Create(ctx, path,
			amqhoratest.WithClock(fixedClock(time.UnixMilli(1000)))))
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
		for _, s := range []string{"a", "b", "c"} {
			must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte(s)), amqhora.WithMediaType("text/plain")))
		}
		check(t, c.Close())
		rawSQL(t, path, "UPDATE versions SET parent_id = id WHERE version = '3'; UPDATE nodes SET keep_copies = "+keep+
			" WHERE type = 'file'")
		c = must[*amqhora.Container](t)(amqhora.Open(ctx, path,
			amqhoratest.WithClock(fixedClock(time.UnixMilli(2000)))))
		done := make(chan error, 1)
		go func() {
			_, err := c.Write(ctx, f, amqhora.Bytes([]byte("d")), amqhora.WithMediaType("text/plain"))
			done <- err
		}()
		select {
		case err := <-done:
			check(t, err)
		case <-time.After(30 * time.Second):
			t.Fatal("pruning does not end")
		}
		dumps = append(dumps, must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c)))
		check(t, c.Close())
	}
	// the versions by their strings: parent, deleted; the tombstones' strings
	summary := func(d amqhoratest.Dump) []string {
		label := map[string]string{}
		for _, v := range d.Versions {
			label[v.ID] = v.Version
		}
		var s []string
		for _, v := range d.Versions {
			parent := "-"
			if v.Parent != nil {
				parent = label[*v.Parent]
			}
			s = append(s, fmt.Sprintf("version %s parent %s deleted %v", v.Version, parent, v.DeletedAt != nil))
		}
		for _, b := range d.Tombstones {
			if b.Version != nil {
				s = append(s, "buried "+*b.Version)
			}
		}
		sort.Strings(s)
		return s
	}
	if a, b := summary(dumps[0]), summary(dumps[1]); !reflect.DeepEqual(a, b) {
		t.Fatalf("keep_copies = max keeps %q, NULL keeps %q", a, b)
	}
}

// change_count wraps from the largest to the smallest 64-bit integer, in SQL
// too, instead of failing with SQLite's integer overflow (decision E1).
func TestChangeCountWrapsInSQL(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
	check(t, c.Close())
	count := func(c *amqhora.Container) int64 { return must[amqhora.Node](t)(c.Node(ctx, f)).ChangeCount }
	for _, tc := range []struct {
		what string
		op   func(c *amqhora.Container) error
	}{
		{"rename", func(c *amqhora.Container) error { return c.Rename(ctx, f, "g") }},
		{"write", func(c *amqhora.Container) error {
			_, err := c.Write(ctx, f, amqhora.Bytes([]byte("y")), amqhora.WithMediaType("text/plain"))
			return err
		}},
		{"set writable", func(c *amqhora.Container) error { return c.SetWritable(ctx, f, false) }},
		{"seal", func(c *amqhora.Container) error {
			if _, err := c.Encryption().AddPassword(ctx, "pw", ""); err != nil {
				return err
			}
			return c.Encryption().Seal(ctx, amqhora.RootID)
		}},
	} {
		rawSQL(t, path, "UPDATE nodes SET change_count = 9223372036854775807")
		c := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		if err := tc.op(c); err != nil {
			t.Errorf("%s: %v", tc.what, err)
		} else if got := count(c); got != math.MinInt64 {
			t.Errorf("%s: change_count %d", tc.what, got)
		}
		check(t, c.Close())
	}
	// and on from there
	rawSQL(t, path, "UPDATE nodes SET change_count = -9223372036854775808")
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	check(t, c.Encryption().Unlock(ctx, "pw"))
	check(t, c.SetWritable(ctx, f, true))
	if got := count(c); got != math.MinInt64+1 {
		t.Fatalf("change_count %d", got)
	}
}

// ---------------------------------------------------------------------------
// Options

func TestArgon2CostOutsideTheReaderLimitsIsRefused(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	existing := filepath.Join(dir, "c.amqhora")
	check(t, must[*amqhora.Container](t)(amqhora.Create(ctx, existing)).Close())
	for i, cost := range [][2]uint32{{7, 1}, {0, 1}, {8, 0}, {1<<20 + 1, 1}, {8, 17}, {math.MaxUint32, math.MaxUint32}} {
		var coded *amqhora.Error
		_, err := amqhora.Create(ctx, filepath.Join(dir, fmt.Sprintf("n%d.amqhora", i)), amqhoratest.WithArgon2(cost[0],
			cost[1]))
		if err == nil || errors.As(err, &coded) {
			t.Errorf("Create with %v: %v", cost, err)
		}
		if _, err := amqhora.Open(ctx, existing, amqhoratest.WithArgon2(cost[0], cost[1])); err == nil || errors.As(err,
			&coded) {
			t.Errorf("Open with %v: %v", cost, err)
		}
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 1 {
		t.Fatalf("refused options left files: %v", entries)
	}
	for _, cost := range [][2]uint32{{8, 1}, {1 << 20, 16}} {
		check(t, must[*amqhora.Container](t)(amqhora.Open(ctx, existing, amqhoratest.WithArgon2(cost[0],
			cost[1]))).Close())
	}
}
