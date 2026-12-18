// The runner of conformance/exchange.json: import and export steps.
package amqhora_test

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

// exchangeState holds where a case's archives go and what its last export
// wrote.
type exchangeState struct {
	t          *testing.T
	dir        string
	count      int
	lastExport string
	container  string // the container's file, for sql steps
}

var archiveFormats = map[string]amqhora.Archive{
	"zip": amqhora.ArchiveZIP, "sqlar": amqhora.ArchiveSQLar, "folder": amqhora.ArchiveFolder,
}

func (x *exchangeState) next(format string) string {
	x.count++
	return filepath.Join(x.dir, fmt.Sprintf("archive-%d.%s", x.count, format))
}

// importStep writes the step's archive to a file (or takes the last export)
// and imports it.
func (x *exchangeState) importStep(ctx context.Context, c *amqhora.Container, s step) error {
	t := x.t
	var path string
	switch {
	case string(s.Archive) == "null":
		path = x.lastExport
	case s.Format == "folder":
		path = x.next("folder")
		x.makeFolder(path, s.Archive)
	case s.Format == "zip":
		var archive string
		check(t, json.Unmarshal(s.Archive, &archive))
		path = x.next("zip")
		check(t, os.WriteFile(path, unhexOrPanic(archive), 0o600))
	default:
		var statements []string
		check(t, json.Unmarshal(s.Archive, &statements))
		path = x.next("sqlar")
		db := must[*sql.DB](t)(sql.Open("sqlite", path))
		for _, q := range statements {
			_, err := db.Exec(q)
			check(t, err)
		}
		check(t, db.Close())
	}
	var opts []amqhora.ImportOption
	if s.Sealed {
		opts = append(opts, amqhora.ImportSealed())
	}
	if s.UpdateExisting {
		opts = append(opts, amqhora.ImportUpdatingExisting())
	}
	switch s.Sealing {
	case "sealed":
		opts = append(opts, amqhora.ImportWithSealing(amqhora.SealingSealed))
	case "plain":
		opts = append(opts, amqhora.ImportWithSealing(amqhora.SealingPlain))
	case "", "like_current":
	default:
		t.Fatalf("unknown sealing %q", s.Sealing)
	}
	if s.Comment != nil {
		opts = append(opts, amqhora.ImportWithComment(*s.Comment))
	}
	if s.CreatedBy != nil {
		opts = append(opts, amqhora.ImportWithAuthor(*s.CreatedBy))
	}
	if s.MediaType != "" {
		opts = append(opts, amqhora.WithMediaTypeOf(func(string) string { return s.MediaType }))
	}
	files, err := c.Import(ctx, path, archiveFormats[s.Format], amqhora.MustParseID(s.Into), opts...)
	if err == nil && (s.Files == nil || files != *s.Files) {
		t.Fatalf("imported %d files, want %v", files, s.Files)
	}
	return err
}

// makeFolder makes the folder an import step describes: its entries in
// order, each a folder, a file with content or a symbolic link.
func (x *exchangeState) makeFolder(path string, archive json.RawMessage) {
	t := x.t
	var entries []struct {
		Path    string  `json:"path"`
		Folder  bool    `json:"folder"`
		Content *string `json:"content"`
		Link    *string `json:"link"`
	}
	check(t, json.Unmarshal(archive, &entries))
	check(t, os.Mkdir(path, 0o755))
	for _, e := range entries {
		at := filepath.Join(path, filepath.FromSlash(e.Path))
		switch {
		case e.Folder:
			check(t, os.Mkdir(at, 0o755))
		case e.Link != nil:
			check(t, os.Symlink(*e.Link, at))
		default:
			check(t, os.WriteFile(at, []byte(*e.Content), 0o644))
		}
	}
}

// sqlStep runs the step's statement on a connection of its own to the
// container's file, as another program could.
func (x *exchangeState) sqlStep(s step) {
	db := must[*sql.DB](x.t)(sql.Open("sqlite", x.container))
	defer db.Close()
	_, err := db.Exec(s.SQL)
	check(x.t, err)
}

// exportStep exports, compares the entries of the archive with the step's,
// and checks that a failed export leaves nothing behind.
func (x *exchangeState) exportStep(ctx context.Context, c *amqhora.Container, s step) error {
	t := x.t
	path := x.next(s.Format)
	files, err := c.Export(ctx, path, archiveFormats[s.Format], amqhora.MustParseID(s.From))
	if err != nil {
		if _, statErr := os.Lstat(path); !os.IsNotExist(statErr) {
			t.Fatalf("a failed export left %s behind", path)
		}
		return err
	}
	if s.Files == nil || files != *s.Files {
		t.Fatalf("exported %d files, want %v", files, s.Files)
	}
	var want []map[string]any
	decoder := json.NewDecoder(bytes.NewReader(s.Entries))
	decoder.UseNumber() // exact integers
	check(t, decoder.Decode(&want))
	if want != nil {
		var got []map[string]any
		switch s.Format {
		case "zip":
			got = zipEntries(t, must[[]byte](t)(os.ReadFile(path)))
		case "sqlar":
			got = sqlarEntries(t, path)
		}
		if len(got) != len(want) {
			t.Fatalf("%d entries, want %d: %v", len(got), len(want), got)
		}
		for i, w := range want {
			for k, v := range w {
				if v != nil && fmt.Sprint(got[i][k]) != fmt.Sprint(v) {
					t.Fatalf("entry %d (%v): %s is %v, want %v", i+1, got[i]["name"], k, got[i][k], v)
				}
			}
		}
	}
	x.lastExport = path
	return nil
}

// zipEntries reads a ZIP file's central directory (no comment, no ZIP64);
// a name that is not plain ASCII must have the UTF-8 flag.
func zipEntries(t *testing.T, zip []byte) []map[string]any {
	le16 := func(at int) int { return int(binary.LittleEndian.Uint16(zip[at:])) }
	le32 := func(at int) int64 { return int64(binary.LittleEndian.Uint32(zip[at:])) }
	end := len(zip) - 22
	if le32(end) != 0x06054b50 {
		t.Fatal("the end record does not end the file")
	}
	var entries []map[string]any
	at := int(le32(end + 16))
	for i := 0; i < le16(end+10); i++ {
		if le32(at) != 0x02014b50 {
			t.Fatal("damaged directory")
		}
		nameLength, extraLength := le16(at+28), le16(at+30)
		name := zip[at+46 : at+46+nameLength]
		for _, b := range name {
			if b >= 0x80 && le16(at+8)&0x800 == 0 {
				t.Fatalf("%q lacks the UTF-8 flag", name)
			}
		}
		var unix any
		extra := zip[at+46+nameLength : at+46+nameLength+extraLength]
		for len(extra) >= 4 {
			tag, size := binary.LittleEndian.Uint16(extra), int(binary.LittleEndian.Uint16(extra[2:]))
			if tag == 0x5455 && size >= 5 {
				unix = int64(binary.LittleEndian.Uint32(extra[5:]))
			}
			extra = extra[min(4+size, len(extra)):]
		}
		entries = append(entries, map[string]any{
			"name": string(name), "folder": len(name) > 0 && name[len(name)-1] == '/',
			"size": le32(at + 24), "crc32": le32(at + 16), "dos_date": le16(at + 14), "dos_time": le16(at + 12),
			"unix_time": unix,
		})
		at += 46 + nameLength + extraLength + le16(at+32)
	}
	return entries
}

// sqlarEntries reads the rows of an SQLite Archive by name.
func sqlarEntries(t *testing.T, path string) []map[string]any {
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	rows := must[*sql.Rows](t)(db.Query("SELECT name, mode, mtime, sz FROM sqlar ORDER BY name"))
	defer rows.Close()
	var entries []map[string]any
	for rows.Next() {
		var name string
		var mode, mtime, size int64
		check(t, rows.Scan(&name, &mode, &mtime, &size))
		entries = append(entries, map[string]any{"name": name, "folder": mode&0xf000 == 0x4000, "size": size, "mtime": mtime})
	}
	check(t, rows.Err())
	return entries
}
