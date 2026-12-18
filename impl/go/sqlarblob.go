package amqhora

import (
	"database/sql"
	"fmt"
	"io"
	"reflect"
	"unsafe"

	"modernc.org/libc"
	sqlite3 "modernc.org/sqlite/lib"
)

// sqlarChunk is the most an sqlarBlob reads from SQLite at a time.
const sqlarChunk = 64 << 10

// sqlarBlob reads the data of one row of an SQLite Archive piece by piece,
// through SQLite's incremental BLOB I/O (sqlite3_blob_open), so that an entry
// never has to fit in memory. The driver does not export that API; the
// connection's handle and thread state are read from its connection type, and
// openSQLarBlob returns nil when that is not possible, so that the caller reads
// the data whole.
type sqlarBlob struct {
	conn *sql.Conn
	tls  *libc.TLS
	blob uintptr // sqlite3_blob*, 0 once closed
	buf  uintptr // sqlarChunk bytes from sqlite3_malloc
	size int64
	off  int64
}

// driverHandle returns the sqlite3* handle and the thread state of the
// driver's connection dc, or ok false for another type.
func driverHandle(dc any) (db uintptr, tls *libc.TLS, ok bool) {
	v := reflect.ValueOf(dc)
	if v.Kind() != reflect.Pointer || v.Elem().Kind() != reflect.Struct {
		return 0, nil, false
	}
	dbField, tlsField := v.Elem().FieldByName("db"), v.Elem().FieldByName("tls")
	if !dbField.IsValid() || dbField.Kind() != reflect.Uintptr || dbField.Uint() == 0 ||
		!tlsField.IsValid() || tlsField.Type() != reflect.TypeFor[*libc.TLS]() || tlsField.IsNil() {
		return 0, nil, false
	}
	return uintptr(dbField.Uint()), (*libc.TLS)(tlsField.UnsafePointer()), true
}

// openSQLarBlob opens the column data of the row of sqlar with the given
// rowid for reading; nil if it cannot (no such row, a value that is not a
// BLOB or TEXT, a driver whose connection it cannot reach, or a connection
// that is closed).
func openSQLarBlob(conn *sql.Conn, rowid int64) *sqlarBlob {
	var b *sqlarBlob
	// b is set last, when nothing can fail any more: an error of Raw leaves
	// it nil
	_ = conn.Raw(func(dc any) error {
		db, tls, ok := driverHandle(dc)
		if !ok {
			return nil
		}
		var names [3]uintptr
		defer func() {
			for _, p := range names {
				if p != 0 {
					libc.Xfree(tls, p)
				}
			}
		}()
		for i, s := range []string{"main", "sqlar", "data"} {
			p, err := libc.CString(s)
			if err != nil {
				return err
			}
			names[i] = p
		}
		out := tls.Alloc(int(unsafe.Sizeof(uintptr(0))))
		defer tls.Free(int(unsafe.Sizeof(uintptr(0))))
		*(*uintptr)(cMemory(out)) = 0
		rc := sqlite3.Xsqlite3_blob_open(tls, db, names[0], names[1], names[2], rowid, 0, out)
		blob := *(*uintptr)(cMemory(out))
		if rc != sqlite3.SQLITE_OK {
			if blob != 0 {
				sqlite3.Xsqlite3_blob_close(tls, blob)
			}
			return nil
		}
		buf := sqlite3.Xsqlite3_malloc(tls, sqlarChunk)
		if buf == 0 {
			sqlite3.Xsqlite3_blob_close(tls, blob)
			return nil
		}
		b = &sqlarBlob{conn: conn, tls: tls, blob: blob, buf: buf,
			size: int64(sqlite3.Xsqlite3_blob_bytes(tls, blob))}
		return nil
	})
	return b
}

func (b *sqlarBlob) Read(p []byte) (int, error) {
	if b.blob == 0 {
		return 0, fmt.Errorf("%w: read after close", ErrDamagedArchive)
	}
	if b.off >= b.size {
		return 0, io.EOF
	}
	n := int(min(int64(len(p)), sqlarChunk, b.size-b.off))
	if n == 0 {
		return 0, nil
	}
	var rc int32
	if err := b.conn.Raw(func(any) error {
		rc = sqlite3.Xsqlite3_blob_read(b.tls, b.blob, b.buf, int32(n), int32(b.off))
		return nil
	}); err != nil {
		return 0, err
	}
	if rc != sqlite3.SQLITE_OK {
		return 0, fmt.Errorf("%w: reading an archive entry failed (SQLite code %d)", ErrDamagedArchive, rc)
	}
	// buf is C memory that SQLite does not move or free while b is open
	copy(p, unsafe.Slice((*byte)(cMemory(b.buf)), n))
	b.off += int64(n)
	return n, nil
}

// Close closes the BLOB handle, which ends the read transaction it holds.
func (b *sqlarBlob) Close() error {
	if b.blob == 0 {
		return nil
	}
	return b.conn.Raw(func(any) error {
		sqlite3.Xsqlite3_blob_close(b.tls, b.blob)
		sqlite3.Xsqlite3_free(b.tls, b.buf)
		b.blob, b.buf = 0, 0
		return nil
	})
}

// cMemory is the address p of memory from SQLite's or libc's allocator, which
// the Go garbage collector neither moves nor frees, as a pointer.
func cMemory(p uintptr) unsafe.Pointer { return *(*unsafe.Pointer)(unsafe.Pointer(&p)) }
