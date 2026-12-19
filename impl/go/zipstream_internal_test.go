package amqhora

import (
	"archive/zip"
	"bytes"
	"compress/flate"
	"hash/crc32"
	"io/fs"
	"math/rand/v2"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// addZIPEntryReference is addZIPEntry as it was: the whole content and its
// deflated copy in memory.
func addZIPEntryReference(t *testing.T, w *zip.Writer, item exportItem) {
	h := &zip.FileHeader{Name: item.path, Method: zip.Store, Extra: timestampExtra(item.modified),
		ReaderVersion: zipVersionNeeded, CreatorVersion: zipVersionMadeBy}
	h.ModifiedDate, h.ModifiedTime = dosTime(item.modified)
	if !isASCII(item.path) {
		h.Flags |= zipUTF8Flag
	}
	var data []byte
	if item.chunks == nil {
		h.Name += "/"
		h.SetMode(fs.ModeDir | 0o755)
	} else {
		h.SetMode(0o644)
		content := get[[]byte](t)(item.content())
		h.CRC32 = crc32.ChecksumIEEE(content)
		h.UncompressedSize64 = uint64(len(content))
		data = content
		if len(content) > 0 {
			var buf bytes.Buffer
			fw := get[*flate.Writer](t)(flate.NewWriter(&buf, flate.DefaultCompression))
			get[int](t)(fw.Write(content))
			ok(t, fw.Close())
			if buf.Len() < len(content) {
				h.Method, data = zip.Deflate, buf.Bytes()
			}
		}
		h.CompressedSize64 = uint64(len(data))
	}
	out := get[ioWriter](t)(w.CreateRaw(h))
	get[int](t)(out.Write(data))
}

type ioWriter = interface{ Write([]byte) (int, error) }

// A ZIP export reads and deflates content a chunk at a time and writes the
// same bytes as when it held it whole: stored, deflated with the output kept
// from the first pass, and deflated again in the second (more than
// zipKeptDeflated bytes deflated).
func TestZIPExportStreamsTheSameBytes(t *testing.T) {
	rng := rand.New(rand.NewPCG(5, 6))
	noise := make([]byte, 3<<20)
	for i := range noise {
		noise[i] = byte(rng.Uint32())
	}
	text := bytes.Repeat([]byte("the quick brown fox jumps over the lazy dog\n"), 60000)
	when := time.Date(2024, 5, 6, 7, 8, 9, 0, time.UTC)
	pieces := func(content []byte, size int) func(func([]byte) error) error {
		return func(f func([]byte) error) error {
			content := content
			for len(content) > 0 {
				n := min(size, len(content))
				if err := f(content[:n]); err != nil {
					return err
				}
				content = content[n:]
			}
			return nil
		}
	}
	var items []exportItem
	add := func(path string, content []byte, chunk int) {
		item := exportItem{path: path, modified: when, size: int64(len(content))}
		if content != nil {
			item.chunks = pieces(content, chunk)
		}
		items = append(items, item)
	}
	add("d", nil, 0)
	add("d/empty", []byte{}, 1)
	add("d/one", []byte{'x'}, 1)
	add("d/noise", noise[:300<<10], 64<<10)
	add("d/text é", text, 64<<10)
	add("d/text odd chunks", text, 1000)
	big := append(append([]byte{}, noise[:2<<20]...), text...)
	add("d/big", big, 64<<10)
	add("d/big odd chunks", big, 77777)

	var want bytes.Buffer
	w := zip.NewWriter(&want)
	for _, item := range items {
		addZIPEntryReference(t, w, item)
		ok(t, w.Flush())
	}
	ok(t, w.Close())

	path := filepath.Join(t.TempDir(), "x.zip")
	ok(t, exportZIP(path, items))
	got := get[[]byte](t)(os.ReadFile(path))
	if !bytes.Equal(got, want.Bytes()) {
		t.Fatalf("the export differs: %d bytes, want %d", len(got), len(want.Bytes()))
	}
}
