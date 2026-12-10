package amqhora

import (
	"bytes"
	"compress/zlib"
	"context"
	"crypto/sha256"
	"database/sql"
	"io"
	"path/filepath"
	"runtime"
	"testing"
)

// An SQLite Archive entry is read piece by piece: reading a 64 MiB entry,
// stored or compressed, allocates far less than its size, and yields the same
// bytes.
func TestSQLarEntryIsReadInPieces(t *testing.T) {
	if testing.Short() {
		t.Skip("writes a 64 MiB archive")
	}
	ctx := context.Background()
	const size = 64 << 20
	content := make([]byte, size)
	// hardly compressible, so that the compressed entry is about as long
	x := uint64(1)
	for i := range content {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		content[i] = byte(x)
	}
	want := sha256.Sum256(content)
	var packed bytes.Buffer
	zw := zlib.NewWriter(&packed)
	_ = get[int](t)(zw.Write(content))
	ok(t, zw.Close())

	path := filepath.Join(t.TempDir(), "big.sqlar")
	db := get[*sql.DB](t)(sql.Open("sqlite", path))
	_ = get[sql.Result](t)(db.Exec("CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)"))
	_ = get[sql.Result](t)(db.Exec("INSERT INTO sqlar VALUES ('packed', 33188, 0, ?, ?), ('stored', 33188, 0, ?, ?)",
		size, packed.Bytes(), size, content))
	ok(t, db.Close())
	content = nil
	packed = bytes.Buffer{}

	items, closer, err := sqlarSource(ctx, path)
	ok(t, err)
	defer closer()
	if len(items) != 2 {
		t.Fatalf("listed %v", items)
	}
	buf := make([]byte, 32<<10)
	for _, item := range items {
		runtime.GC()
		var before, after runtime.MemStats
		runtime.ReadMemStats(&before)
		r := get[io.ReadCloser](t)(item.open())
		h := sha256.New()
		n, err := io.CopyBuffer(h, struct{ io.Reader }{r}, buf)
		ok(t, err)
		ok(t, r.Close())
		runtime.ReadMemStats(&after)
		if n != size || !bytes.Equal(h.Sum(nil), want[:]) {
			t.Fatalf("%s: read %d bytes, not the content", item.path, n)
		}
		if grew := after.TotalAlloc - before.TotalAlloc; grew > 4<<20 {
			t.Errorf("%s: reading allocated %d bytes", item.path, grew)
		}
	}
}
