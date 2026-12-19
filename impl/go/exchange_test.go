package amqhora_test

import (
	"archive/zip"
	"bytes"
	"compress/zlib"
	"context"
	"database/sql"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"sort"
	"strings"
	"syscall"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

var archives = []amqhora.Archive{amqhora.ArchiveFolder, amqhora.ArchiveZIP, amqhora.ArchiveSQLar}

func exchangeContainer(t *testing.T, dir, name string, opts ...amqhora.CreateOption) *amqhora.Container {
	t.Helper()
	opts = append([]amqhora.CreateOption{amqhora.WithChunkSize(4), amqhoratest.WithArgon2(8, 1)}, opts...)
	c := must[*amqhora.Container](t)(amqhora.Create(context.Background(), filepath.Join(dir, name), opts...))
	t.Cleanup(func() { c.Close() })
	return c
}

// fill makes the tree the exchange tests export: folders, an empty folder, a
// file without content and one in the trash.
func fill(t *testing.T, c *amqhora.Container) {
	t.Helper()
	ctx := context.Background()
	docs := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Docs"))
	must[amqhora.ID](t)(c.CreateFolder(ctx, docs, "Empty"))
	notes := must[amqhora.ID](t)(c.CreateFile(ctx, docs, "notes ✓.md"))
	must[amqhora.ID](t)(c.Write(ctx, notes, amqhora.Bytes([]byte(strings.Repeat("# Notes\n", 50))),
		amqhora.WithMediaType("text/markdown")))
	bin := make([]byte, 300)
	for i := range bin {
		bin[i] = byte(i % 256)
	}
	a := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.bin"))
	must[amqhora.ID](t)(c.Write(ctx, a, amqhora.Bytes(bin), amqhora.WithMediaType("x/y")))
	must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "no content"))
	gone := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "gone"))
	must[amqhora.ID](t)(c.Write(ctx, gone, amqhora.Bytes([]byte("GONEGONE")), amqhora.WithMediaType("text/plain")))
	check(t, c.Trash().Delete(ctx, gone))
}

// tree maps every path outside the trash to its content; folders end with
// "/" and map to "<folder>".
func tree(t *testing.T, c *amqhora.Container) map[string]string {
	t.Helper()
	ctx := context.Background()
	out := map[string]string{}
	var walk func(folder amqhora.ID, prefix string)
	walk = func(folder amqhora.ID, prefix string) {
		for _, n := range must[[]amqhora.Node](t)(c.Children(ctx, folder)) {
			path := prefix + n.Name
			if n.IsFile() {
				out[path] = string(must[[]byte](t)(c.Read(ctx, n.ID)))
			} else {
				out[path+"/"] = "<folder>"
				walk(n.ID, path+"/")
			}
		}
	}
	walk(amqhora.RootID, "")
	return out
}

func writeFiles(t *testing.T, root string, files map[string]string) string {
	t.Helper()
	for name, content := range files {
		p := filepath.Join(root, filepath.FromSlash(name))
		check(t, os.MkdirAll(filepath.Dir(p), 0o755))
		check(t, os.WriteFile(p, []byte(content), 0o644))
	}
	return root
}

func listDir(t *testing.T, dir string) []string {
	t.Helper()
	entries := must[[]os.DirEntry](t)(os.ReadDir(dir))
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	sort.Strings(names)
	return names
}

func writeZIP(t *testing.T, path string, entries map[string][]byte) {
	t.Helper()
	f := must[*os.File](t)(os.Create(path))
	w := zip.NewWriter(f)
	names := make([]string, 0, len(entries))
	for name := range entries {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		out := must[interface{ Write([]byte) (int, error) }](t)(w.CreateHeader(&zip.FileHeader{
			Name: name, Method: zip.Deflate, Modified: time.Date(2024, 1, 1, 0, 0, 0, 0, time.UTC)}))
		must[int](t)(out.Write(entries[name]))
	}
	check(t, w.Close())
	check(t, f.Close())
}

func TestExportImportRoundTrip(t *testing.T) {
	for _, format := range archives {
		t.Run(format.String(), func(t *testing.T) {
			ctx := context.Background()
			dir := t.TempDir()
			c := exchangeContainer(t, dir, "c.amqhora")
			fill(t, c)
			path := filepath.Join(dir, "out."+format.String())
			if n := must[int](t)(c.Export(ctx, path, format, amqhora.RootID)); n != 3 {
				t.Fatalf("exported %d files", n)
			}
			if _, err := c.Export(ctx, path, format, amqhora.RootID); !errors.Is(err, fs.ErrExist) {
				t.Fatalf("export to an existing path: %v", err)
			}
			d := exchangeContainer(t, dir, "d.amqhora")
			into := must[amqhora.ID](t)(d.CreateFolder(ctx, amqhora.RootID, "Imported"))
			n := must[int](t)(d.Import(ctx, path, format, into, amqhora.WithMediaTypeOf(func(p string) string {
				if strings.HasSuffix(p, ".md") {
					return "text/markdown"
				}
				return "application/octet-stream"
			})))
			if n != 3 {
				t.Fatalf("imported %d files", n)
			}
			want := map[string]string{"Imported/": "<folder>"}
			for k, v := range tree(t, c) {
				want["Imported/"+k] = v
			}
			if got := tree(t, d); !reflect.DeepEqual(got, want) {
				t.Fatalf("imported tree\n got %q\nwant %q", got, want)
			}
			md := must[amqhora.Node](t)(d.NodeAt(ctx, "Imported/Docs/notes ✓.md"))
			if vs := must[[]amqhora.Version](t)(d.Versions(ctx, md.ID)); len(vs) != 1 || vs[0].MediaType != "text/markdown" {
				t.Fatalf("versions: %+v", vs)
			}
			bin := must[amqhora.Node](t)(d.NodeAt(ctx, "Imported/a.bin"))
			if vs := must[[]amqhora.Version](t)(d.Versions(ctx, bin.ID)); vs[0].MediaType != "application/octet-stream" {
				t.Fatalf("default media type: %q", vs[0].MediaType)
			}
			empty := must[amqhora.Node](t)(d.NodeAt(ctx, "Imported/no content"))
			if empty.Head == nil {
				t.Fatal("an empty file gets a version")
			}
			// a second import into the same folder: the folders are reused, the files clash
			if _, err := d.Import(ctx, path, format, into); !errors.Is(err, amqhora.ErrNameTaken) {
				t.Fatalf("second import: %v", err)
			}
			if got := must[[]amqhora.Node](t)(d.Children(ctx, into)); len(got) != 3 {
				t.Fatalf("children after a failed import: %v", got)
			}
		})
	}
}

func TestExportTimes(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	clock := time.Date(2024, 5, 6, 7, 8, 10, 0, time.UTC)
	c := exchangeContainer(t, dir, "c.amqhora", amqhoratest.WithClock(fixedClock(clock)))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
	must[int](t)(c.Export(ctx, filepath.Join(dir, "out"), amqhora.ArchiveFolder, amqhora.RootID))
	info := must[os.FileInfo](t)(os.Stat(filepath.Join(dir, "out", "f")))
	if !info.ModTime().Equal(clock) {
		t.Fatalf("modified %v, want %v", info.ModTime(), clock)
	}
	must[int](t)(c.Export(ctx, filepath.Join(dir, "out.zip"), amqhora.ArchiveZIP, amqhora.RootID))
	r := must[*zip.ReadCloser](t)(zip.OpenReader(filepath.Join(dir, "out.zip")))
	defer r.Close()
	if got := r.File[0].Modified; !got.Equal(clock) {
		t.Fatalf("ZIP time %v, want %v", got, clock)
	}
	db := must[*sql.DB](t)(sql.Open("sqlite", filepath.Join(dir, "out.sqlar")))
	defer db.Close()
	must[int](t)(c.Export(ctx, filepath.Join(dir, "out.sqlar"), amqhora.ArchiveSQLar, amqhora.RootID))
	var mode, mtime, sz int64
	var data []byte
	check(t, db.QueryRow("SELECT mode, mtime, sz, data FROM sqlar WHERE name = 'f'").Scan(&mode, &mtime, &sz, &data))
	if mode != 0o100644 || mtime != clock.Unix() || sz != 1 || string(data) != "x" {
		t.Fatalf("sqlar row: %o %d %d %q", mode, mtime, sz, data)
	}
}

// Every ZIP entry needs version 2.0 to read and is made by version 3.0 on
// Unix (0x031e), in both headers; a folder has the MS-DOS directory bit, as
// in every library.
func TestExportZIPVersionsAndAttributes(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	folder := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "d"))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, folder, "f"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
	path := filepath.Join(dir, "out.zip")
	must[int](t)(c.Export(ctx, path, amqhora.ArchiveZIP, amqhora.RootID))
	raw := must[[]byte](t)(os.ReadFile(path))
	if needed := binary.LittleEndian.Uint16(raw[4:]); needed != 20 {
		t.Fatalf("version needed %d in the first local header", needed)
	}
	r := must[*zip.ReadCloser](t)(zip.OpenReader(path))
	defer r.Close()
	want := map[string]uint32{"d/": 0o40755<<16 | 0x10, "d/f": 0o100644 << 16}
	for _, e := range r.File {
		if e.ReaderVersion != 20 || e.CreatorVersion != 0x031e || e.ExternalAttrs != want[e.Name] {
			t.Fatalf("%s: needed %d, made by %#x, attributes %#x", e.Name, e.ReaderVersion, e.CreatorVersion,
				e.ExternalAttrs)
		}
	}
	if len(r.File) != len(want) {
		t.Fatalf("%d entries", len(r.File))
	}
}

func TestImportBadZIPName(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	bad := filepath.Join(dir, "bad.zip")
	writeZIP(t, bad, map[string][]byte{"ok.txt": []byte("ok"), "../evil.txt": []byte("evil")})
	if _, err := c.Import(ctx, bad, amqhora.ArchiveZIP, amqhora.RootID); !errors.Is(err, amqhora.ErrInvalidName) {
		t.Fatalf("bad name: %v", err)
	}
	if got := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(got) != 0 {
		t.Fatalf("imported: %v", got)
	}
	broken := filepath.Join(dir, "broken.zip")
	check(t, os.WriteFile(broken, []byte{1, 2, 3}, 0o644))
	if _, err := c.Import(ctx, broken, amqhora.ArchiveZIP, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
		t.Fatalf("not a ZIP: %v", err)
	}
}

func TestExportSealedNeedsKey(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	src := writeFiles(t, filepath.Join(dir, "src"), map[string]string{"s/x.txt": "secret"})
	must[int](t)(c.Import(ctx, src, amqhora.ArchiveFolder, amqhora.RootID, amqhora.ImportSealed()))
	if n := must[amqhora.Node](t)(c.NodeAt(ctx, "s/x.txt")); !n.NameSealed {
		t.Fatal("the name is not sealed")
	}
	c.Encryption().Lock()
	out := filepath.Join(dir, "out")
	for _, format := range archives {
		if _, err := c.Export(ctx, out, format, amqhora.RootID); !errors.Is(err, amqhora.ErrLocked) {
			t.Fatalf("%v while locked: %v", format, err)
		}
		if _, err := os.Lstat(out); !errors.Is(err, fs.ErrNotExist) {
			t.Fatalf("%v left something behind: %v", format, err)
		}
	}
	check(t, c.Encryption().Unlock(ctx, "pw"))
	must[int](t)(c.Export(ctx, out, amqhora.ArchiveFolder, amqhora.RootID))
	if got := string(must[[]byte](t)(os.ReadFile(filepath.Join(out, "s", "x.txt")))); got != "secret" {
		t.Fatalf("content %q", got)
	}
}

func TestCleanCopy(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	fill(t, c)
	f := must[amqhora.Node](t)(c.NodeAt(ctx, "a.bin")).ID
	check(t, c.SetKeepCopies(ctx, f, amqhora.KeepAll))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("second")), amqhora.WithMediaType("x/y")))
	check(t, c.SetDeletable(ctx, f, false))
	check(t, c.Trash().Purge(ctx, must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "purged"))))
	clean := filepath.Join(dir, "clean.amqhora")
	check(t, c.Maintenance().CleanCopy(ctx, clean, false))
	if err := c.Maintenance().CleanCopy(ctx, clean, false); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("existing path: %v", err)
	}
	d := must[*amqhora.Container](t)(amqhora.Open(ctx, clean))
	defer d.Close()
	if d.Info().ContainerID == c.Info().ContainerID {
		t.Fatal("the copy keeps the container ID")
	}
	want := tree(t, c)
	if got := tree(t, d); !reflect.DeepEqual(got, want) {
		t.Fatalf("copy\n got %q\nwant %q", got, want)
	}
	if vs := must[[]amqhora.Version](t)(d.Versions(ctx, f)); len(vs) != 1 || vs[0].Parent != nil {
		t.Fatalf("versions of the copy: %+v", vs)
	}
	if n := must[amqhora.Node](t)(d.Node(ctx, f)); n.IsDeletable {
		t.Fatal("the copy lost the protection")
	}
	if problems := must[[]amqhora.Problem](t)(d.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems)
	}
	if raw := must[[]byte](t)(os.ReadFile(clean)); bytes.Contains(raw, []byte("GONE")) {
		t.Fatal("the copy holds deleted content")
	}
	history := filepath.Join(dir, "history.amqhora")
	check(t, c.Maintenance().CleanCopy(ctx, history, true))
	h := must[*amqhora.Container](t)(amqhora.Open(ctx, history))
	defer h.Close()
	if vs := must[[]amqhora.Version](t)(h.Versions(ctx, f)); len(vs) != 2 {
		t.Fatalf("history: %+v", vs)
	}
}

type countingIDs struct {
	inner amqhora.IDSource
	count int
}

func (s *countingIDs) NextID() amqhora.ID {
	s.count++
	return s.inner.NextID()
}

func TestFailedCleanCopyLeavesNothing(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	ids := &countingIDs{inner: amqhora.NewUUIDv7Source(amqhora.SystemClock{})}
	c := exchangeContainer(t, dir, "c.amqhora", amqhoratest.WithIDSource(ids))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("a")), amqhora.WithMediaType("text/plain")))
	check(t, os.WriteFile(filepath.Join(dir, "taken"), []byte("mine"), 0o644))
	before := ids.count
	if err := c.Maintenance().CleanCopy(ctx, filepath.Join(dir, "taken"), false); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("existing path: %v", err)
	}
	if ids.count != before {
		t.Fatal("a failed check took an ID")
	}
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if err := c.Maintenance().CleanCopy(cancelled, filepath.Join(dir, "copy.amqhora"), false); err == nil {
		t.Fatal("a cancelled clean copy succeeded")
	}
	if got := listDir(t, dir); !reflect.DeepEqual(got, []string{"c.amqhora", "taken"}) {
		t.Fatalf("left behind: %v", got)
	}
	check(t, c.Maintenance().CleanCopy(ctx, filepath.Join(dir, "copy.amqhora"), false))
	if got := listDir(t, dir); !reflect.DeepEqual(got, []string{"c.amqhora", "copy.amqhora", "taken"}) {
		t.Fatalf("files: %v", got)
	}
	copy := must[*amqhora.Container](t)(amqhora.Open(ctx, filepath.Join(dir, "copy.amqhora")))
	defer copy.Close()
	if problems := must[[]amqhora.Problem](t)(copy.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems)
	}
	if string(must[[]byte](t)(os.ReadFile(filepath.Join(dir, "taken")))) != "mine" {
		t.Fatal("the existing file changed")
	}
}

// ---------------------------------------------------------------------------
// Untrusted archives and export targets

// bomb writes a ZIP with one deflated entry of size zero bytes whose declared
// size is declared.
func bomb(t *testing.T, path string, size int, declared uint32) {
	t.Helper()
	writeZIP(t, path, map[string][]byte{"zeros": make([]byte, size)})
	data := must[[]byte](t)(os.ReadFile(path))
	for i := 0; i+4 <= len(data); i++ {
		switch binary.LittleEndian.Uint32(data[i:]) {
		case 0x04034b50:
			binary.LittleEndian.PutUint32(data[i+22:], declared)
		case 0x02014b50:
			binary.LittleEndian.PutUint32(data[i+24:], declared)
		}
	}
	check(t, os.WriteFile(path, data, 0o644))
}

func TestImportZIPLargerThanDeclared(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	path := filepath.Join(dir, "bomb.zip")
	bomb(t, path, 32<<20, 1000)
	if _, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
		t.Fatalf("bomb: %v", err)
	}
	if got := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(got) != 0 {
		t.Fatalf("imported: %v", got)
	}
}

func TestImportZIPDataOutsideTheFile(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	path := filepath.Join(dir, "lie.zip")
	writeZIP(t, path, map[string][]byte{"a": []byte("hello hello hello")})
	data := must[[]byte](t)(os.ReadFile(path))
	for i := 0; i+4 <= len(data); i++ {
		if binary.LittleEndian.Uint32(data[i:]) == 0x02014b50 {
			binary.LittleEndian.PutUint32(data[i+20:], 0xf0000000)
		}
	}
	check(t, os.WriteFile(path, data, 0o644))
	if _, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
		t.Fatalf("lie: %v", err)
	}
	if got := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(got) != 0 {
		t.Fatalf("imported: %v", got)
	}
}

func TestImportLargeEntriesChunkByChunk(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora", amqhora.WithChunkSize(1<<16))
	content := make([]byte, 300000)
	for i := range content {
		content[i] = byte((i * 31) % 251)
	}
	writeZIP(t, filepath.Join(dir, "big.zip"), map[string][]byte{"d/big.bin": content})
	if n := must[int](t)(c.Import(ctx, filepath.Join(dir, "big.zip"), amqhora.ArchiveZIP, amqhora.RootID)); n != 1 {
		t.Fatalf("imported %d", n)
	}
	big := must[amqhora.Node](t)(c.NodeAt(ctx, "d/big.bin"))
	if !bytes.Equal(must[[]byte](t)(c.Read(ctx, big.ID)), content) {
		t.Fatal("content differs")
	}
	// sealed and from a folder
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	src := filepath.Join(dir, "src")
	check(t, os.MkdirAll(filepath.Join(src, "x"), 0o755))
	check(t, os.WriteFile(filepath.Join(src, "x", "big.bin"), content, 0o644))
	must[int](t)(c.Import(ctx, src, amqhora.ArchiveFolder, amqhora.RootID, amqhora.ImportSealed()))
	sealed := must[amqhora.Node](t)(c.NodeAt(ctx, "x/big.bin"))
	if !bytes.Equal(must[[]byte](t)(c.Read(ctx, sealed.ID)), content) {
		t.Fatal("sealed content differs")
	}
	if problems := must[[]amqhora.Problem](t)(c.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("problems: %v", problems)
	}
}

func newSQLar(t *testing.T, path string, rows ...[]any) {
	t.Helper()
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	must[sql.Result](t)(db.Exec("CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)"))
	for _, row := range rows {
		must[sql.Result](t)(db.Exec("INSERT INTO sqlar VALUES (?, ?, ?, ?, ?)", row...))
	}
}

func deflate(t *testing.T, data []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := zlib.NewWriter(&buf)
	must[int](t)(w.Write(data))
	check(t, w.Close())
	return buf.Bytes()
}

func TestImportSQLar(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	path := filepath.Join(dir, "ok.sqlar")
	newSQLar(t, path,
		[]any{"d", 0o40755, 0, 0, nil},
		[]any{"d/raw", 0o100644, 0, 3, []byte("abc")},
		[]any{"d/packed", 0o100644, 0, 1000, deflate(t, make([]byte, 1000))},
		[]any{"d/empty", 0o100644, 0, 0, nil},
		[]any{"link", 0o120777, 0, 1, []byte("d")})
	if n := must[int](t)(c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID)); n != 3 {
		t.Fatalf("imported %d", n)
	}
	want := map[string]string{"d/": "<folder>", "d/raw": "abc", "d/packed": string(make([]byte, 1000)), "d/empty": ""}
	if got := tree(t, c); !reflect.DeepEqual(got, want) {
		t.Fatalf("tree %q", got)
	}
}

func TestImportSQLarLargerThanDeclared(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	path := filepath.Join(dir, "bomb.sqlar")
	newSQLar(t, path, []any{"zeros", 0o100644, 0, 1000, deflate(t, make([]byte, 32<<20))})
	if _, err := c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
		t.Fatalf("bomb: %v", err)
	}
	if got := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(got) != 0 {
		t.Fatalf("imported: %v", got)
	}
}

func TestImportSQLarWrongShape(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	view := filepath.Join(dir, "view.sqlar")
	db := must[*sql.DB](t)(sql.Open("sqlite", view))
	must[sql.Result](t)(db.Exec("CREATE VIEW sqlar AS SELECT 'a' AS name, 33188 AS mode, 0 AS mtime, 1 AS sz, x'41' AS data"))
	check(t, db.Close())
	if _, err := c.Import(ctx, view, amqhora.ArchiveSQLar, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
		t.Fatalf("view: %v", err)
	}
	for i, row := range [][]any{
		{"a", "not a mode", 0, 1, []byte{0}},
		{[]byte{0}, 0o100644, 0, 1, []byte{0}},
		{"a", 0o100644, "noon", 1, []byte{0}},
		{"a", 0o100644, 0, "one", []byte{0}},
		{"a", 0o100644, 0, 1, "text, not a blob"},
		{"a", 0o100644, 0, -1, []byte{}},
		{"a", 0o100644, int64(1) << 60, 1, []byte{0}},
	} {
		path := filepath.Join(dir, "bad"+string(rune('0'+i))+".sqlar")
		newSQLar(t, path, row)
		if _, err := c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
			t.Fatalf("row %v: %v", row, err)
		}
	}
	if got := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(got) != 0 {
		t.Fatalf("imported: %v", got)
	}
}

// An archive that cannot be read fails with the same I/O error as a ZIP file
// and an SQLite Archive; a readable file that is not an SQLite database is a
// damaged SQLite Archive.
func TestImportSQLarThatCannotBeRead(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	unreadable := []string{filepath.Join(dir, "folder")}
	check(t, os.Mkdir(unreadable[0], 0o755))
	if runtime.GOOS != "windows" && os.Getuid() != 0 {
		locked := filepath.Join(dir, "locked.sqlar")
		newSQLar(t, locked, []any{"a", 0o100644, 0, 1, []byte("a")})
		check(t, os.Chmod(locked, 0))
		unreadable = append(unreadable, locked)
	}
	for _, path := range unreadable {
		_, zipErr := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID)
		_, err := c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID)
		var pathErr *fs.PathError
		if err == nil || errors.Is(err, amqhora.ErrDamagedArchive) || !errors.As(err, &pathErr) ||
			zipErr == nil || err.Error() != zipErr.Error() {
			t.Fatalf("%s: %v, as a ZIP file %v", filepath.Base(path), err, zipErr)
		}
	}
	for name, data := range map[string]string{"text.sqlar": "not a database, only text\n", "empty.sqlar": ""} {
		path := filepath.Join(dir, name)
		check(t, os.WriteFile(path, []byte(data), 0o644))
		if _, err := c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
			t.Fatalf("%s: %v", name, err)
		}
	}
}

// A crafted sqlar whose names compare without case: each entry still gets its
// own row's data, found by rowid, or by the exact name in a table without
// rowid. A column named rowid does not get in the way.
func TestImportSQLarWithNamesThatCompareWithoutCase(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	for k, table := range []string{
		"CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB)",
		"CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, rowid INT, oid INT)",
		"CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, rowid INT, oid INT, _rowid_ INT)",
		"CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, k INTEGER PRIMARY KEY) WITHOUT ROWID",
	} {
		c := exchangeContainer(t, dir, fmt.Sprintf("c%d.amqhora", k))
		path := filepath.Join(dir, fmt.Sprintf("nocase%d.sqlar", k))
		db := must[*sql.DB](t)(sql.Open("sqlite", path))
		must[sql.Result](t)(db.Exec(table))
		without := strings.Contains(table, "WITHOUT ROWID")
		for n, row := range [][2]string{{"a.txt", "lower"}, {"A.TXT", "UPPER"}, {"A.txt", "mixed"}} {
			if without {
				must[sql.Result](t)(db.Exec("INSERT INTO sqlar (name, mode, mtime, sz, data, k) VALUES (?, 33188, 0, 5, ?, ?)",
					row[0], []byte(row[1]), n))
			} else {
				must[sql.Result](t)(db.Exec("INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, 33188, 0, 5, ?)",
					row[0], []byte(row[1])))
			}
		}
		// columns named like the rowid hold what would mislead
		db.Exec("UPDATE sqlar SET rowid = 1, oid = 1")
		check(t, db.Close())
		if n, err := c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID); err != nil || n != 3 {
			t.Fatalf("%s: imported %d, %v", table, n, err)
		}
		want := map[string]string{"a.txt": "lower", "A.TXT": "UPPER", "A.txt": "mixed"}
		if got := tree(t, c); !reflect.DeepEqual(got, want) {
			t.Fatalf("%s: tree %q", table, got)
		}
	}
	// two rows with one name in a table without rowid: a damaged archive
	c := exchangeContainer(t, dir, "twice.amqhora")
	path := filepath.Join(dir, "twice.sqlar")
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	must[sql.Result](t)(db.Exec("CREATE TABLE sqlar(name TEXT, mode INT, mtime INT, sz INT, data BLOB, k INTEGER PRIMARY KEY) WITHOUT ROWID"))
	must[sql.Result](t)(db.Exec("INSERT INTO sqlar VALUES ('a', 33188, 0, 1, x'41', 1), ('a', 33188, 0, 1, x'42', 2)"))
	check(t, db.Close())
	if _, err := c.Import(ctx, path, amqhora.ArchiveSQLar, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
		t.Fatalf("twice: %v", err)
	}
}

func TestExportUnportableNames(t *testing.T) {
	ctx := context.Background()
	for _, name := range []string{"a:b", `a\b`, "what?", "star*", `q"`, "<", ">", "pipe|", "dot.", "space ", "CON", "nul.txt"} {
		dir := t.TempDir()
		c := exchangeContainer(t, dir, "c.amqhora")
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, name))
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
		out := filepath.Join(dir, "out")
		if _, err := c.Export(ctx, out, amqhora.ArchiveFolder, amqhora.RootID); !errors.Is(err, amqhora.ErrUnportableName) {
			t.Fatalf("%q: %v", name, err)
		}
		if got := listDir(t, dir); !reflect.DeepEqual(got, []string{"c.amqhora"}) {
			t.Fatalf("%q left behind: %v", name, got)
		}
		// an archive keeps any name
		must[int](t)(c.Export(ctx, filepath.Join(dir, "out.zip"), amqhora.ArchiveZIP, amqhora.RootID))
	}
}

func TestExportNamesDifferingInCase(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	d := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Docs"))
	for _, name := range []string{"Read.me", "read.ME"} {
		f := must[amqhora.ID](t)(c.CreateFile(ctx, d, name))
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte(name)), amqhora.WithMediaType("text/plain")))
	}
	if _, err := c.Export(ctx, filepath.Join(dir, "out"), amqhora.ArchiveFolder, amqhora.RootID); !errors.Is(err, amqhora.ErrUnportableName) {
		t.Fatalf("case clash: %v", err)
	}
	if got := listDir(t, dir); !reflect.DeepEqual(got, []string{"c.amqhora"}) {
		t.Fatalf("left behind: %v", got)
	}
}

func TestExportTargetSurvives(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("a")), amqhora.WithMediaType("text/plain")))
	out := writeFiles(t, filepath.Join(dir, "out"), map[string]string{"keep.txt": "mine"})
	check(t, os.WriteFile(filepath.Join(dir, "taken.zip"), []byte("mine"), 0o644))
	for _, format := range archives {
		for _, target := range []string{out, filepath.Join(dir, "taken.zip")} {
			if _, err := c.Export(ctx, target, format, amqhora.RootID); !errors.Is(err, fs.ErrExist) {
				t.Fatalf("%v to %s: %v", format, target, err)
			}
		}
		if got := string(must[[]byte](t)(os.ReadFile(filepath.Join(out, "keep.txt")))); got != "mine" {
			t.Fatalf("%v changed the folder", format)
		}
		if got := string(must[[]byte](t)(os.ReadFile(filepath.Join(dir, "taken.zip")))); got != "mine" {
			t.Fatalf("%v changed the file", format)
		}
	}
	if got := listDir(t, dir); !reflect.DeepEqual(got, []string{"c.amqhora", "out", "taken.zip"}) {
		t.Fatalf("files: %v", got)
	}
}

func TestExportFromTrashOrFile(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	d := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "d"))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, d, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("a")), amqhora.WithMediaType("text/plain")))
	out := filepath.Join(dir, "out")
	if _, err := c.Export(ctx, out, amqhora.ArchiveFolder, f); !errors.Is(err, amqhora.ErrNotAFolder) {
		t.Fatalf("from a file: %v", err)
	}
	check(t, c.Trash().Delete(ctx, d))
	if _, err := c.Export(ctx, out, amqhora.ArchiveFolder, d); !errors.Is(err, amqhora.ErrInTrash) {
		t.Fatalf("from the trash: %v", err)
	}
	if _, err := os.Lstat(out); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("left behind: %v", err)
	}
	if _, err := c.Import(ctx, out, amqhora.ArchiveFolder, f); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("import from a missing folder: %v", err)
	}
	src := writeFiles(t, filepath.Join(dir, "src"), map[string]string{"x": "x"})
	if _, err := c.Import(ctx, src, amqhora.ArchiveFolder, f); !errors.Is(err, amqhora.ErrNotAFolder) {
		t.Fatalf("import into a file: %v", err)
	}
}

// A folder to import that does not exist, or is a file, fails with the file
// system's error, as opening it as a folder gives it.
func TestImportFolderThatIsNone(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	file := filepath.Join(dir, "file")
	check(t, os.WriteFile(file, []byte("x"), 0o644))
	for path, want := range map[string]error{filepath.Join(dir, "missing"): fs.ErrNotExist, file: syscall.ENOTDIR} {
		_, err := c.Import(ctx, path, amqhora.ArchiveFolder, amqhora.RootID)
		var pathErr *fs.PathError
		if !errors.As(err, &pathErr) || pathErr.Path != path || !errors.Is(err, want) {
			t.Fatalf("%s: %v", filepath.Base(path), err)
		}
	}
}

func TestImportSkipsSymlinks(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	src := writeFiles(t, filepath.Join(dir, "src"), map[string]string{"real.txt": "real"})
	if err := os.Symlink(filepath.Join(src, "real.txt"), filepath.Join(src, "link.txt")); err != nil {
		t.Skip("no symbolic links here:", err)
	}
	if n := must[int](t)(c.Import(ctx, src, amqhora.ArchiveFolder, amqhora.RootID)); n != 1 {
		t.Fatalf("imported %d", n)
	}
}

// An exported folder has the usual permissions, not those of a temporary
// folder (0700), and nothing temporary is left next to it.
func TestExportedFolderHasTheUsualPermissions(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("no Unix permissions")
	}
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "sub"))
	must[int](t)(c.Export(ctx, filepath.Join(dir, "out"), amqhora.ArchiveFolder, amqhora.RootID))
	check(t, os.Mkdir(filepath.Join(dir, "usual"), 0o777))
	want := must[os.FileInfo](t)(os.Stat(filepath.Join(dir, "usual"))).Mode()
	for _, p := range []string{"out", filepath.Join("out", "sub")} {
		if got := must[os.FileInfo](t)(os.Stat(filepath.Join(dir, p))).Mode(); got != want {
			t.Fatalf("%s: mode %v, want %v", p, got, want)
		}
	}
	for _, e := range must[[]os.DirEntry](t)(os.ReadDir(dir)) {
		if strings.HasPrefix(e.Name(), ".amqhora-export-") {
			t.Fatalf("left behind: %s", e.Name())
		}
	}
}

// writeRawZIP writes a ZIP file with one stored entry per header, its content
// "x".
func writeRawZIP(t *testing.T, path string, headers ...*zip.FileHeader) {
	t.Helper()
	f := must[*os.File](t)(os.Create(path))
	w := zip.NewWriter(f)
	for _, h := range headers {
		h.Method = zip.Store
		e := must[io.Writer](t)(w.CreateHeader(h))
		must[int](t)(e.Write([]byte("x")))
	}
	check(t, w.Close())
	check(t, f.Close())
}

// A ZIP entry name without the UTF-8 flag is UTF-8 if it is valid, else
// Latin-1; one with the flag that is not valid UTF-8 is damage.
func TestImportZIPNameEncodings(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	for _, tc := range []struct {
		name  string
		flag  bool
		want  string
		error bool
	}{
		{"café.txt", false, "café.txt", false},
		{"caf\xe9.txt", false, "café.txt", false},
		{"café.txt", true, "café.txt", false},
		{"caf\xe9.txt", true, "", true},
	} {
		c := exchangeContainer(t, t.TempDir(), "c.amqhora")
		path := filepath.Join(dir, "a.zip")
		os.Remove(path)
		h := &zip.FileHeader{Name: tc.name, NonUTF8: !tc.flag}
		if tc.flag {
			h.Flags = 0x800
		}
		writeRawZIP(t, path, h)
		_, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID)
		if tc.error {
			if !errors.Is(err, amqhora.ErrDamagedArchive) {
				t.Errorf("%q with the flag: got %v", tc.name, err)
			}
			continue
		}
		check(t, err)
		if got := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(got) != 1 || got[0].Name != tc.want {
			t.Errorf("%q (flag %v): imported %v", tc.name, tc.flag, got)
		}
	}
}

// ZIP64 is not supported: an entry with a ZIP64 extra field is refused.
func TestImportZIP64Refused(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	path := filepath.Join(dir, "a.zip")
	writeRawZIP(t, path, &zip.FileHeader{Name: "a.txt", Extra: []byte{1, 0, 0, 0}})
	if _, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
		t.Fatalf("got %v", err)
	}
}

// An empty media type from WithMediaTypeOf is not replaced by a default: the
// import fails with ErrInvalidMediaType.
func TestImportEmptyMediaTypeFails(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	check(t, os.WriteFile(filepath.Join(dir, "a"), []byte("x"), 0o644))
	c := exchangeContainer(t, t.TempDir(), "c.amqhora")
	_, err := c.Import(ctx, dir, amqhora.ArchiveFolder, amqhora.RootID,
		amqhora.WithMediaTypeOf(func(string) string { return "" }))
	if !errors.Is(err, amqhora.ErrInvalidMediaType) {
		t.Fatalf("got %v", err)
	}
}

// The WithMediaTypeOf callback runs before Import takes the container's lock,
// so it may call the container.
func TestMediaTypeOfMayCallTheContainer(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	check(t, os.WriteFile(filepath.Join(dir, "a"), []byte("x"), 0o644))
	// closed only without a deadlock: Close would wait for the lock
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, filepath.Join(t.TempDir(), "c.amqhora")))
	done := make(chan error, 1)
	go func() {
		_, err := c.Import(ctx, dir, amqhora.ArchiveFolder, amqhora.RootID, amqhora.WithMediaTypeOf(func(string) string {
			if _, err := c.Children(ctx, amqhora.RootID); err != nil {
				return ""
			}
			return "text/plain"
		}))
		done <- err
	}()
	select {
	case err := <-done:
		check(t, err)
		check(t, c.Close())
	case <-time.After(5 * time.Second):
		t.Fatal("deadlock: the callback runs under the container's lock")
	}
}

// rawZIPEntry is a stored entry of rawZIP: the extra field of its local
// header may differ from that of its central directory record.
type rawZIPEntry struct {
	name, data, localExtra []byte
}

// rawZIP returns a ZIP file of stored entries, written byte by byte.
func rawZIP(entries ...rawZIPEntry) []byte {
	var out, central []byte
	le := binary.LittleEndian
	for _, e := range entries {
		crc := crc32.ChecksumIEEE(e.data)
		offset := uint32(len(out))
		out = le.AppendUint32(out, 0x04034b50)
		out = le.AppendUint16(out, 20)
		out = le.AppendUint16(out, 0) // flags
		out = le.AppendUint16(out, 0) // stored
		out = le.AppendUint16(out, 0)
		out = le.AppendUint16(out, 0x21)
		out = le.AppendUint32(out, crc)
		out = le.AppendUint32(out, uint32(len(e.data)))
		out = le.AppendUint32(out, uint32(len(e.data)))
		out = le.AppendUint16(out, uint16(len(e.name)))
		out = le.AppendUint16(out, uint16(len(e.localExtra)))
		out = append(append(append(out, e.name...), e.localExtra...), e.data...)
		central = le.AppendUint32(central, 0x02014b50)
		central = le.AppendUint16(central, 20)
		central = le.AppendUint16(central, 20)
		central = le.AppendUint16(central, 0)
		central = le.AppendUint16(central, 0)
		central = le.AppendUint16(central, 0)
		central = le.AppendUint16(central, 0x21)
		central = le.AppendUint32(central, crc)
		central = le.AppendUint32(central, uint32(len(e.data)))
		central = le.AppendUint32(central, uint32(len(e.data)))
		central = le.AppendUint16(central, uint16(len(e.name)))
		central = append(central, make([]byte, 12)...) // extra, comment, disk, attributes
		central = le.AppendUint32(central, offset)
		central = append(central, e.name...)
	}
	start := uint32(len(out))
	out = append(out, central...)
	out = le.AppendUint32(out, 0x06054b50)
	out = le.AppendUint32(out, 0) // disks
	out = le.AppendUint16(out, uint16(len(entries)))
	out = le.AppendUint16(out, uint16(len(entries)))
	out = le.AppendUint32(out, uint32(len(central)))
	out = le.AppendUint32(out, start)
	return le.AppendUint16(out, 0)
}

// A ZIP64 extra field only in an entry's local header is refused as well,
// whether the entry comes first or second; nothing is imported. Another
// extra field in the local header is ignored.
func TestImportZIP64InLocalHeaderRefused(t *testing.T) {
	ctx := context.Background()
	zip64 := binary.LittleEndian.AppendUint64(binary.LittleEndian.AppendUint64([]byte{1, 0, 16, 0}, 1), 1)
	other := []byte{0x75, 0x78, 4, 0, 0, 0, 0, 0}
	for _, tc := range []struct {
		name    string
		entries []rawZIPEntry
		refused bool
	}{
		{"first", []rawZIPEntry{{name: []byte("f"), data: []byte("x"), localExtra: zip64}}, true},
		{"second", []rawZIPEntry{{name: []byte("a"), data: []byte("aa")}, {name: []byte("f"), data: []byte("x"), localExtra: zip64}}, true},
		{"another extra field", []rawZIPEntry{{name: []byte("f"), data: []byte("x"), localExtra: other}}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			c := exchangeContainer(t, dir, "c.amqhora")
			path := filepath.Join(dir, "a.zip")
			check(t, os.WriteFile(path, rawZIP(tc.entries...), 0o644))
			_, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID)
			children := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID))
			if !tc.refused {
				check(t, err)
				if len(children) != 1 || string(must[[]byte](t)(c.Read(ctx, children[0].ID))) != "x" {
					t.Fatalf("imported %v", children)
				}
				return
			}
			if !errors.Is(err, amqhora.ErrDamagedArchive) || !strings.Contains(err.Error(), "ZIP64") {
				t.Fatalf("got %v", err)
			}
			if len(children) != 0 {
				t.Fatalf("imported %v", children)
			}
		})
	}
}

// One ZIP layout only, as in Dart: data in front of the archive, or an end
// record whose comment does not reach the end of the file, is damaged.
func TestImportZIPLayout(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	c := exchangeContainer(t, dir, "c.amqhora")
	good := rawZIP(rawZIPEntry{name: []byte("a.txt"), data: []byte("x")})
	short := append([]byte(nil), good...)
	short[len(short)-2] = 5
	for name, data := range map[string][]byte{
		"front.zip":   append(make([]byte, 100), good...),
		"comment.zip": short,
	} {
		path := filepath.Join(dir, name)
		check(t, os.WriteFile(path, data, 0o644))
		if _, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID); !errors.Is(err, amqhora.ErrDamagedArchive) {
			t.Errorf("%s: got %v", name, err)
		}
	}
	path := filepath.Join(dir, "good.zip")
	check(t, os.WriteFile(path, good, 0o644))
	if n, err := c.Import(ctx, path, amqhora.ArchiveZIP, amqhora.RootID); err != nil || n != 1 {
		t.Fatalf("good: %d, %v", n, err)
	}
}

// PortableName and PortableNameKey give what Rust's portable_name and
// portable_name_key give.
func TestPortableName(t *testing.T) {
	for name, want := range map[string]bool{
		"a.txt": true, "Read me": true, "über": true, ".hidden": true,
		"a:b": false, "a\\b": false, "what?": false, "star*": false, "q\"": false, "<": false, ">": false,
		"pipe|": false, "dot.": false, "space ": false,
		// names Windows reserves, also with an extension
		"CON": false, "nul.txt": false, "Com1": false, "lpt¹.x": false, "aux.": false, "con.a\nb": false,
		"COM": true, "com10": true, "console": true, "x.con": true, "com": true, "lpt0": false, "lpt¹²": true,
	} {
		if got := amqhora.PortableName(name); got != want {
			t.Errorf("PortableName(%q) = %v, want %v", name, got, want)
		}
	}
}

// Folder export compares names by the simple lowercase mapping of each
// character (decision D4).
func TestPortableNameKey(t *testing.T) {
	for name, want := range map[string]string{
		"ABC":     "abc",
		"İ":       "i",    // İ: one character, not two
		"ΟΔΟΣ":    "οδοσ", // no final sigma
		"ς":       "ς",
		"ẞ":       "ß",
		"Read.ME": "read.me",
	} {
		if got := amqhora.PortableNameKey(name); got != want {
			t.Errorf("PortableNameKey(%q) = %q, want %q", name, got, want)
		}
	}
	if amqhora.PortableNameKey("ß") == amqhora.PortableNameKey("ss") {
		t.Error("ß and ss have one key")
	}
}
