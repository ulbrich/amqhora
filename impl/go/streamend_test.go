package amqhora_test

import (
	"archive/zip"
	"bytes"
	"compress/flate"
	"context"
	"encoding/binary"
	"errors"
	"hash/adler32"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

// flushedDeflate returns a deflate stream of content that yields all of it
// before its final block (a sync flush, then the final empty block).
func flushedDeflate(t *testing.T, content []byte) (stream []byte, final int) {
	t.Helper()
	var buf bytes.Buffer
	w := must[*flate.Writer](t)(flate.NewWriter(&buf, flate.DefaultCompression))
	must[int](t)(w.Write(content))
	check(t, w.Flush())
	final = buf.Len()
	check(t, w.Close())
	return buf.Bytes(), final
}

// SPECIFICATION 2.13: a deflated entry whose stream ends early, even after all its
// content with the right size and CRC-32, or that has data after its end, is
// damaged; in a ZIP file and in an SQLite Archive.
func TestDeflateStreamMustEndExactly(t *testing.T) {
	ctx := context.Background()
	content := bytes.Repeat([]byte("abcdefgh"), 500)
	stream, final := flushedDeflate(t, content)
	// the cut stream still yields all the content
	got, err := io.ReadAll(flate.NewReader(bytes.NewReader(stream[:len(stream)-1])))
	if !bytes.Equal(got, content) || !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("the cut stream: %d bytes, %v", len(got), err)
	}
	adler := binary.BigEndian.AppendUint32(nil, adler32.Checksum(content))
	zlibOf := func(deflate []byte) []byte {
		return append(append([]byte{0x78, 0x9c}, deflate...), adler...)
	}
	for _, c := range []struct {
		what        string
		deflate     []byte
		zlib        []byte
		wantDamaged bool
	}{
		{"whole", stream, zlibOf(stream), false},
		{"cut by one byte", stream[:len(stream)-1], zlibOf(stream)[:len(zlibOf(stream))-1], true},
		{"without its final block", stream[:final], zlibOf(stream[:final]), true},
		{"with data after its end", append(bytes.Clone(stream), "junk"...), append(zlibOf(stream), "junk"...), true},
	} {
		dir := t.TempDir()
		into := must[*amqhora.Container](t)(amqhora.Create(ctx, filepath.Join(dir, "c.amqhora")))

		zipPath := filepath.Join(dir, "a.zip")
		var buf bytes.Buffer
		zw := zip.NewWriter(&buf)
		h := &zip.FileHeader{Name: "f", Method: zip.Deflate, CRC32: crc32.ChecksumIEEE(content),
			UncompressedSize64: uint64(len(content)), CompressedSize64: uint64(len(c.deflate))}
		must[int](t)(must[io.Writer](t)(zw.CreateRaw(h)).Write(c.deflate))
		check(t, zw.Close())
		check(t, os.WriteFile(zipPath, buf.Bytes(), 0o644))
		_, err := into.Import(ctx, zipPath, amqhora.ArchiveZIP, amqhora.RootID)
		if damaged := errors.Is(err, amqhora.ErrDamagedArchive); damaged != c.wantDamaged {
			t.Errorf("ZIP, %s: %v", c.what, err)
		}

		sqlarPath := filepath.Join(dir, "a.sqlar")
		newSQLar(t, sqlarPath, []any{"g", 0o100644, 0, len(content), c.zlib})
		_, err = into.Import(ctx, sqlarPath, amqhora.ArchiveSQLar, amqhora.RootID)
		if damaged := errors.Is(err, amqhora.ErrDamagedArchive); damaged != c.wantDamaged {
			t.Errorf("SQLite Archive, %s: %v", c.what, err)
		}
		check(t, into.Close())
	}
}
