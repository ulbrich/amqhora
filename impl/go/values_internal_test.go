package amqhora

import (
	"bytes"
	"testing"
)

// Every implementation must bind a value to the same bytes.
func TestValueContext(t *testing.T) {
	row := []keyPart{{keyBlob, []byte{7, 8}}, {keyInteger, int64(-2)}, {keyText, "é"}}
	want := append([]byte("x_acme_notes.body\x00"),
		4, 0, 0, 0, 0, 0, 0, 0, 2, 7, 8,
		1, 0, 0, 0, 0, 0, 0, 0, 8, 255, 255, 255, 255, 255, 255, 255, 254,
		3, 0, 0, 0, 0, 0, 0, 0, 2, 0xc3, 0xa9)
	if got := valueContext("x_acme_notes", "body", row); !bytes.Equal(got, want) {
		t.Fatalf("got %x, want %x", got, want)
	}
}
