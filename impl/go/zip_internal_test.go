package amqhora

import (
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

// manyEntries is a ZIP file of count empty stored entries named by number,
// and between the directory and the end record.
func manyEntries(count int, between []byte) []byte {
	var out, directory []byte
	for i := 0; i < count; i++ {
		name := []byte(strconv.Itoa(i))
		offset := uint32(len(out))
		out = binary.LittleEndian.AppendUint32(out, 0x04034b50)
		out = append(out, 20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0)
		out = append(out, make([]byte, 12)...)
		out = binary.LittleEndian.AppendUint16(out, uint16(len(name)))
		out = append(out, 0, 0)
		out = append(out, name...)
		directory = binary.LittleEndian.AppendUint32(directory, 0x02014b50)
		directory = append(directory, 20, 3, 20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0)
		directory = append(directory, make([]byte, 12)...)
		directory = binary.LittleEndian.AppendUint16(directory, uint16(len(name)))
		directory = append(directory, make([]byte, 8)...)
		directory = binary.LittleEndian.AppendUint32(directory, 0o100644<<16)
		directory = binary.LittleEndian.AppendUint32(directory, offset)
		directory = append(directory, name...)
	}
	start := uint32(len(out))
	out = append(out, directory...)
	out = append(out, between...)
	out = binary.LittleEndian.AppendUint32(out, 0x06054b50)
	out = append(out, 0, 0, 0, 0)
	out = binary.LittleEndian.AppendUint16(out, uint16(count))
	out = binary.LittleEndian.AppendUint16(out, uint16(count))
	out = binary.LittleEndian.AppendUint32(out, uint32(len(directory)))
	out = binary.LittleEndian.AppendUint32(out, start)
	return append(out, 0, 0)
}

// An end record that counts 65,535 entries holds that many when no ZIP64
// records come before it; with them, the file is refused.
func TestZIPOf65535Entries(t *testing.T) {
	path := filepath.Join(t.TempDir(), "a.zip")
	if err := os.WriteFile(path, manyEntries(zipMaxEntries, nil), 0o600); err != nil {
		t.Fatal(err)
	}
	items, closeFile, _, err := zipSource(path)
	if err != nil {
		t.Fatalf("65,535 entries: %v", err)
	}
	closeFile()
	if len(items) != zipMaxEntries {
		t.Fatalf("got %d entries, want %d", len(items), zipMaxEntries)
	}
	zip64 := binary.LittleEndian.AppendUint32(nil, 0x06064b50)
	zip64 = append(zip64, make([]byte, 52)...)
	zip64 = binary.LittleEndian.AppendUint32(zip64, 0x07064b50)
	zip64 = append(zip64, make([]byte, 16)...)
	if err := os.WriteFile(path, manyEntries(zipMaxEntries, zip64), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := zipSource(path); !errors.Is(err, ErrDamagedArchive) {
		t.Fatalf("with ZIP64 records: got %v, want ErrDamagedArchive", err)
	}
}
