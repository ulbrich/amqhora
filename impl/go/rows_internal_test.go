package amqhora

import (
	"context"
	"crypto/ed25519"
	"testing"
	"unicode/utf8"

	idump "github.com/ulbrich/amqhora/impl/go/internal/dump"
)

// Text that is not UTF-8 shows one U+FFFD for each maximal subpart of an
// invalid sequence (SPECIFICATION R10), as Dart and Rust show it.
func TestLossyUTF8ReplacesEachMaximalSubpart(t *testing.T) {
	const r = "�"
	for _, tc := range []struct {
		in   string
		want string
	}{
		{"\xff", r},
		{"\xe2\x82A", r + "A"},
		{"\xf0\x9f\x98", r},
		{"\xed\xa0\x80", r + r + r},
		{"\xc0\xaf", r + r},
		{"\xf4\x90\x80\x80", r + r + r + r},
		{"a\x80b", "a" + r + "b"},
		{"\xe0\x80\x80", r + r + r},
		{"\xf0\x9f\x98\x80\xff", "\U0001F600" + r},
		{"ok ✓", "ok ✓"},
		{"", ""},
	} {
		if got := lossyUTF8([]byte(tc.in)); got != tc.want {
			t.Errorf("% x: %q, want %q", tc.in, got, tc.want)
		}
	}
	// every byte string decodes to valid UTF-8
	for b := range 256 {
		for c := range 256 {
			if got := lossyUTF8([]byte{byte(b), byte(c), 0x80}); !utf8.ValidString(got) {
				t.Fatalf("%x %x: %q", b, c, got)
			}
		}
	}
}

// The dump shows a signature payload that is not UTF-8 that way.
func TestDumpShowsAPayloadThatIsNotUTF8ByMaximalSubparts(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	v := get[ID](t)(c.Write(ctx, f, Bytes([]byte("abc")), WithMediaType("text/plain")))
	get[ID](t)(c.Signatures().SignVersion(ctx, f, v, ed25519.NewKeyFromSeed(make([]byte, 32)), ""))
	_, err := c.conn.ExecContext(ctx, "UPDATE signatures SET payload = x'e28241eda080'")
	ok(t, err)
	d := get[idump.Dump](t)(c.dumpView(ctx))
	if got := d.Signatures[0].Payload; got != "�A���" {
		t.Fatalf("payload %q", got)
	}
}
