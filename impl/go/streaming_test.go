package amqhora_test

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"strings"
	"testing"
	"testing/iotest"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

var streamText = []byte("0123456789abcdefghij!") // 21 bytes, 6 chunks of 4

func newStreamingContainer(t *testing.T) *amqhora.Container {
	t.Helper()
	c := must[*amqhora.Container](t)(amqhora.Create(context.Background(), filepath.Join(t.TempDir(), "s.amqhora"),
		amqhora.WithChunkSize(4), amqhora.WithArgon2(8, 1)))
	t.Cleanup(func() { c.Close() })
	return c
}

func readAll(t *testing.T, c *amqhora.Container, file amqhora.ID, opts ...amqhora.ReadOption) ([]byte, error) {
	t.Helper()
	r, err := c.OpenReader(context.Background(), file, opts...)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	return io.ReadAll(r)
}

// countingReader counts the Reads of the chunks it returns.
type countingReader struct {
	r     io.Reader
	reads int
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	if n > 0 {
		c.reads++
	}
	return n, err
}

func TestReadAllOrPartAcrossChunks(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, streamText, "text/plain"))
	if got := must[[]byte](t)(readAll(t, c, f)); !bytes.Equal(got, streamText) {
		t.Fatalf("read %q", got)
	}
	// one Read per chunk
	r := must[io.ReadCloser](t)(c.OpenReader(ctx, f))
	counter := &countingReader{r: r}
	must[[]byte](t)(io.ReadAll(counter))
	check(t, r.Close())
	if counter.reads != 6 {
		t.Fatalf("%d reads, want 6", counter.reads)
	}
	for _, tc := range []struct {
		opt  amqhora.ReadOption
		want string
	}{
		{amqhora.ByteRange(3, 9), "345678"},
		{amqhora.StartAt(20), "!"},
		{amqhora.StartAt(21), ""},
		{amqhora.ByteRange(4, 8), "4567"},
		{amqhora.ByteRange(5, 5), ""},
	} {
		if got := must[[]byte](t)(readAll(t, c, f, tc.opt)); string(got) != tc.want {
			t.Fatalf("read %q, want %q", got, tc.want)
		}
	}
	for _, opt := range []amqhora.ReadOption{amqhora.StartAt(22), amqhora.StartAt(-1), amqhora.ByteRange(5, 4), amqhora.ByteRange(0, 22)} {
		_, err := c.OpenReader(ctx, f, opt)
		var e *amqhora.Error
		if err == nil || errors.As(err, &e) {
			t.Fatalf("out of range: %v", err)
		}
	}
	empty := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "empty"))
	if got := must[[]byte](t)(readAll(t, c, empty)); len(got) != 0 {
		t.Fatalf("read %q", got)
	}
	folder := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "folder"))
	if _, err := c.OpenReader(ctx, folder); !errors.Is(err, amqhora.ErrNotAFile) {
		t.Fatalf("folder: %v", err)
	}
	if _, err := c.OpenReader(ctx, f, amqhora.OfVersion(amqhora.RootID)); !errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("version: %v", err)
	}
}

func TestReaderOfAnOlderVersion(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	check(t, c.SetKeepCopies(ctx, f, amqhora.KeepAll))
	v1 := must[amqhora.ID](t)(c.Write(ctx, f, []byte("first"), "text/plain"))
	must[amqhora.ID](t)(c.Write(ctx, f, []byte("second"), "text/plain"))
	if got := must[[]byte](t)(readAll(t, c, f, amqhora.OfVersion(v1), amqhora.StartAt(1))); string(got) != "irst" {
		t.Fatalf("read %q", got)
	}
}

func TestWholeReadChecksTheHash(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "h.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path, amqhora.WithChunkSize(4)))
	defer c.Close()
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, streamText, "text/plain"))
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
	if _, err := readAll(t, c, f); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("whole read: %v", err)
	}
	// a part is not checked against the hash
	if got := must[[]byte](t)(readAll(t, c, f, amqhora.ByteRange(0, 4))); string(got) != "HELL" {
		t.Fatalf("read %q", got)
	}
	rawSQL(t, path, "DELETE FROM blob_chunks WHERE seq = 2")
	if _, err := readAll(t, c, f, amqhora.StartAt(4)); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("missing chunk: %v", err)
	}
}

func TestWriteFromStoresWhatWriteStores(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	a := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	b := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "b"))
	va := must[amqhora.ID](t)(c.Write(ctx, a, streamText, "text/plain", amqhora.WithComment("c")))
	source := io.MultiReader(bytes.NewReader(streamText[:1]), bytes.NewReader(streamText[1:10]),
		bytes.NewReader(nil), iotest.OneByteReader(bytes.NewReader(streamText[10:])))
	vb := must[amqhora.ID](t)(c.WriteFrom(ctx, b, source, "text/plain", amqhora.WithComment("c")))
	if must[amqhora.Version](t)(c.Version(ctx, vb)).Hash != must[amqhora.Version](t)(c.Version(ctx, va)).Hash {
		t.Fatal("hashes differ")
	}
	if got := must[[]byte](t)(c.Read(ctx, b)); !bytes.Equal(got, streamText) {
		t.Fatalf("read %q", got)
	}
	if n := len(must[amqhora.Dump](t)(c.Maintenance().Dump(ctx)).Blobs); n != 1 {
		t.Fatalf("%d blobs", n)
	}
	// new content in its own blob, with chunks like Write's
	other := must[amqhora.ID](t)(c.WriteFrom(ctx, a, bytes.NewReader([]byte("streamed content")), "text/plain"))
	if got := must[[]byte](t)(c.ReadVersion(ctx, a, other)); string(got) != "streamed content" {
		t.Fatalf("read %q", got)
	}
	e := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "e"))
	empty := must[amqhora.ID](t)(c.WriteFrom(ctx, e, bytes.NewReader(nil), "text/plain"))
	if v := must[amqhora.Version](t)(c.Version(ctx, empty)); v.Size != 0 {
		t.Fatalf("size %d", v.Size)
	}
	// the reader's error is returned and nothing is written
	broken := errors.New("broken")
	if _, err := c.WriteFrom(ctx, e, iotest.ErrReader(broken), "text/plain"); !errors.Is(err, broken) {
		t.Fatalf("got %v", err)
	}
	if n := len(must[[]amqhora.Version](t)(c.Versions(ctx, e))); n != 1 {
		t.Fatalf("%d versions", n)
	}
}

// unreadable fails the test if it is read.
type unreadable struct{ t *testing.T }

func (u unreadable) Read([]byte) (int, error) {
	u.t.Fatal("the reader was read")
	return 0, io.EOF
}

func TestWriteFromFailsBeforeReading(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	check(t, c.SetWritable(ctx, f, false))
	if _, err := c.WriteFrom(ctx, f, unreadable{t}, "text/plain"); !errors.Is(err, amqhora.ErrNotWritable) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.WriteFrom(ctx, f, unreadable{t}, "nope"); !errors.Is(err, amqhora.ErrInvalidMediaType) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.WriteFrom(ctx, f, unreadable{t}, "text/plain", amqhora.Sealed()); !errors.Is(err, amqhora.ErrNotWritable) {
		t.Fatalf("got %v", err)
	}
	g := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "g"))
	if _, err := c.WriteFrom(ctx, g, unreadable{t}, "text/plain", amqhora.Sealed()); !errors.Is(err, amqhora.ErrNotEncrypted) {
		t.Fatalf("got %v", err)
	}
}

// meddler calls change after its first Read.
type meddler struct {
	r      io.Reader
	change func()
}

func (m *meddler) Read(p []byte) (int, error) {
	n, err := m.r.Read(p)
	if m.change != nil {
		m.change()
		m.change = nil
	}
	return n, err
}

func TestWriteFromChecksAgainAtTheEnd(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	source := &meddler{r: bytes.NewReader(streamText), change: func() { check(t, c.SetWritable(ctx, f, false)) }}
	if _, err := c.WriteFrom(ctx, f, source, "text/plain"); !errors.Is(err, amqhora.ErrNotWritable) {
		t.Fatalf("got %v", err)
	}
	if n := len(must[[]amqhora.Version](t)(c.Versions(ctx, f))); n != 0 {
		t.Fatalf("%d versions", n)
	}
	if n := len(must[amqhora.Dump](t)(c.Maintenance().Dump(ctx)).Blobs); n != 0 {
		t.Fatalf("%d blobs", n)
	}
}

func TestSealedContentStreamsBothWays(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.WriteFrom(ctx, f, bytes.NewReader(streamText), "text/plain", amqhora.Sealed()))
	if got := must[[]byte](t)(readAll(t, c, f, amqhora.ByteRange(2, 6))); !bytes.Equal(got, streamText[2:6]) {
		t.Fatalf("read %q", got)
	}
	if got := must[[]byte](t)(readAll(t, c, f)); !bytes.Equal(got, streamText) {
		t.Fatalf("read %q", got)
	}
	if got := must[[]byte](t)(c.Read(ctx, f)); !bytes.Equal(got, streamText) {
		t.Fatalf("read %q", got)
	}
	c.Encryption().Lock()
	if _, err := c.OpenReader(ctx, f); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.WriteFrom(ctx, f, unreadable{t}, "text/plain", amqhora.Sealed()); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("got %v", err)
	}
	// locked while streaming
	check(t, c.Encryption().Unlock(ctx, "pw"))
	source := &meddler{r: bytes.NewReader(streamText), change: c.Encryption().Lock}
	if _, err := c.WriteFrom(ctx, f, source, "text/plain", amqhora.Sealed()); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("got %v", err)
	}
}

// countingRandom gives 0, 1, 2, … and counts what it gave.
type countingRandom struct{ n int }

func (c *countingRandom) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = byte(c.n)
		c.n++
	}
	return len(p), nil
}

// WriteFrom stages without the container's random source: it draws what
// Write draws for the same content, so results stay reproducible.
func TestWriteFromDrawsWhatWriteDraws(t *testing.T) {
	ctx := context.Background()
	var drawn [2]int
	for i, stream := range []bool{false, true} {
		random := &countingRandom{}
		c := must[*amqhora.Container](t)(amqhora.Create(ctx, filepath.Join(t.TempDir(), "c.amqhora"),
			amqhora.WithChunkSize(4), amqhora.WithArgon2(8, 1), amqhora.WithRandom(random)))
		must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
		before := random.n
		if stream {
			must[amqhora.ID](t)(c.WriteFrom(ctx, f, bytes.NewReader(streamText), "text/plain", amqhora.Sealed()))
		} else {
			must[amqhora.ID](t)(c.Write(ctx, f, streamText, "text/plain", amqhora.Sealed()))
		}
		drawn[i] = random.n - before
		if got := must[[]byte](t)(c.Read(ctx, f)); !bytes.Equal(got, streamText) {
			t.Fatalf("stream %v: read %q", stream, got)
		}
		check(t, c.Close())
	}
	if drawn[0] != drawn[1] {
		t.Fatalf("Write drew %d random bytes, WriteFrom %d", drawn[0], drawn[1])
	}
}

// lockingReader locks the container (and unlocks it again) during a
// WriteFrom.
type lockingReader struct {
	r      io.Reader
	c      *amqhora.Container
	n      int
	unlock bool
}

func (l *lockingReader) Read(p []byte) (int, error) {
	l.n++
	if l.n == 2 {
		l.c.Encryption().Lock()
		if l.unlock {
			if err := l.c.Encryption().Unlock(context.Background(), "pw"); err != nil {
				return 0, err
			}
		}
	}
	return l.r.Read(p[:min(len(p), 3)])
}

func TestLockDuringWriteFrom(t *testing.T) {
	ctx := context.Background()
	for _, unlock := range []bool{false, true} {
		c := newStreamingContainer(t)
		must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
		_, err := c.WriteFrom(ctx, f, &lockingReader{r: bytes.NewReader(streamText), c: c, unlock: unlock},
			"text/plain", amqhora.Sealed())
		if !unlock {
			if !errors.Is(err, amqhora.ErrLocked) {
				t.Fatalf("locked during WriteFrom: got %v", err)
			}
			continue
		}
		check(t, err)
		if got := must[[]byte](t)(c.Read(ctx, f)); !bytes.Equal(got, streamText) {
			t.Fatalf("got %q", got)
		}
	}
}

// Content that goes while a reader reads it (here: Seal replaces it) ends
// the reader with ErrContentChanged, not ErrCorrupt.
func TestReaderOfContentThatGoes(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, streamText, "text/plain"))
	r := must[io.ReadCloser](t)(c.OpenReader(ctx, f))
	defer r.Close()
	must[int](t)(io.ReadFull(r, make([]byte, 4)))
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	check(t, c.Encryption().Seal(ctx, amqhora.RootID))
	_, err := io.ReadAll(r)
	var e *amqhora.Error
	if !errors.Is(err, amqhora.ErrContentChanged) || errors.As(err, &e) {
		t.Fatalf("got %v", err)
	}
}

func TestCreateFileFromStoresWhatCreateFileWithContentStores(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	a := must[amqhora.ID](t)(c.CreateFileWithContent(ctx, amqhora.RootID, "a", streamText, "text/plain"))
	source := io.MultiReader(bytes.NewReader(streamText[:1]), bytes.NewReader(streamText[1:10]),
		bytes.NewReader(nil), iotest.OneByteReader(bytes.NewReader(streamText[10:])))
	b := must[amqhora.ID](t)(c.CreateFileFrom(ctx, amqhora.RootID, "b", source, "text/plain", amqhora.WithComment("c")))
	nb := must[amqhora.Node](t)(c.Node(ctx, b))
	if nb.Head == nil || must[amqhora.Version](t)(c.Version(ctx, *nb.Head)).Label != "1" {
		t.Fatal("no version 1")
	}
	if got := must[[]byte](t)(c.Read(ctx, b)); !bytes.Equal(got, streamText) {
		t.Fatalf("read %q", got)
	}
	if n := len(must[amqhora.Dump](t)(c.Maintenance().Dump(ctx)).Blobs); n != 1 {
		t.Fatalf("%d blobs", n)
	}
	na := must[amqhora.Node](t)(c.Node(ctx, a))
	if must[amqhora.Version](t)(c.Version(ctx, *na.Head)).Hash != must[amqhora.Version](t)(c.Version(ctx, *nb.Head)).Hash {
		t.Fatal("hashes differ")
	}
	// the checks of CreateFileWithContent run before the first byte is read
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "a", unreadable{t}, "text/plain"); !errors.Is(err, amqhora.ErrNameTaken) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "", unreadable{t}, "nope"); !errors.Is(err, amqhora.ErrInvalidName) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "c", unreadable{t}, "nope"); !errors.Is(err, amqhora.ErrInvalidMediaType) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "c", unreadable{t}, "text/plain", amqhora.Sealed()); !errors.Is(err, amqhora.ErrNotEncrypted) {
		t.Fatalf("got %v", err)
	}
	if n := len(must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID))); n != 2 {
		t.Fatalf("%d files", n)
	}
}

func TestCreateFileFromLeavesNoFileWhenTheReaderFails(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	broken := errors.New("broken")
	source := io.MultiReader(bytes.NewReader(streamText), iotest.ErrReader(broken))
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "a", source, "text/plain"); !errors.Is(err, broken) {
		t.Fatalf("got %v", err)
	}
	d := must[amqhora.Dump](t)(c.Maintenance().Dump(ctx))
	if len(d.Nodes) != 1 || len(d.Blobs) != 0 {
		t.Fatalf("%d nodes, %d blobs", len(d.Nodes), len(d.Blobs))
	}
	// the name is still free
	must[amqhora.ID](t)(c.CreateFileFrom(ctx, amqhora.RootID, "a", bytes.NewReader(streamText), "text/plain"))
}

func TestCreateFileFromStopsWhenTheContextIsCanceled(t *testing.T) {
	c := newStreamingContainer(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	source := &meddler{r: bytes.NewReader(streamText), change: cancel}
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "a", source, "text/plain"); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
	d := must[amqhora.Dump](t)(c.Maintenance().Dump(context.Background()))
	if len(d.Nodes) != 1 || len(d.Blobs) != 0 {
		t.Fatalf("%d nodes, %d blobs", len(d.Nodes), len(d.Blobs))
	}
	// canceled before the call: nothing is read
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "a", unreadable{t}, "text/plain"); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
}

func TestCreateFileFromChecksAgainAtTheEnd(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	source := &meddler{r: bytes.NewReader(streamText), change: func() {
		must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	}}
	if _, err := c.CreateFileFrom(ctx, amqhora.RootID, "a", source, "text/plain"); !errors.Is(err, amqhora.ErrNameTaken) {
		t.Fatalf("got %v", err)
	}
	if n := len(must[amqhora.Dump](t)(c.Maintenance().Dump(ctx)).Blobs); n != 0 {
		t.Fatalf("%d blobs", n)
	}
}

// The checks before reading seal nothing for good, so CreateFileFrom draws
// what CreateFileWithContent draws for the same content.
func TestCreateFileFromDrawsWhatCreateFileWithContentDraws(t *testing.T) {
	ctx := context.Background()
	drawn := func(stream bool) int {
		random := &countingRandom{}
		c := must[*amqhora.Container](t)(amqhora.Create(ctx, filepath.Join(t.TempDir(), "s.amqhora"),
			amqhora.WithChunkSize(4), amqhora.WithArgon2(8, 1), amqhora.WithRandom(random)))
		defer c.Close()
		must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
		before := random.n
		if stream {
			must[amqhora.ID](t)(c.CreateFileFrom(ctx, amqhora.RootID, "s", bytes.NewReader(streamText), "text/plain",
				amqhora.SealedName(), amqhora.Sealed()))
		} else {
			must[amqhora.ID](t)(c.CreateFileWithContent(ctx, amqhora.RootID, "s", streamText, "text/plain",
				amqhora.SealedName(), amqhora.Sealed()))
		}
		return random.n - before
	}
	if a, b := drawn(false), drawn(true); a != b || a == 0 {
		t.Fatalf("CreateFileWithContent draws %d bytes, CreateFileFrom %d", a, b)
	}
}

// newStreamingContainerAt is newStreamingContainer with the path of its file.
func newStreamingContainerAt(t *testing.T) (*amqhora.Container, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "s.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(context.Background(), path, amqhora.WithChunkSize(4),
		amqhora.WithArgon2(8, 1)))
	t.Cleanup(func() { c.Close() })
	return c, path
}

// chunks returns what NextChunk gives until io.EOF.
func chunks(t *testing.T, r *amqhora.ContentReader) ([][]byte, error) {
	t.Helper()
	var out [][]byte
	for {
		part, err := r.NextChunk()
		if err == io.EOF {
			return out, nil
		}
		if err != nil {
			return out, err
		}
		if len(part) == 0 {
			t.Fatal("an empty part")
		}
		out = append(out, part)
	}
}

func TestNextChunkGivesTheChunksWithinTheRange(t *testing.T) {
	ctx := context.Background()
	c, path := newStreamingContainerAt(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, streamText, "text/plain"))
	r := must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	parts := must[[][]byte](t)(chunks(t, r))
	var sizes []int
	for _, p := range parts {
		sizes = append(sizes, len(p))
	}
	if fmt.Sprint(sizes) != "[4 4 4 4 4 1]" || !bytes.Equal(bytes.Join(parts, nil), streamText) {
		t.Fatalf("parts %q", parts)
	}
	if part, err := r.NextChunk(); part != nil || err != io.EOF {
		t.Fatalf("the end again: %q, %v", part, err)
	}
	r = must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f, amqhora.ByteRange(3, 9)))
	if parts := must[[][]byte](t)(chunks(t, r)); fmt.Sprintf("%q", parts) != `["3" "4567" "8"]` {
		t.Fatalf("parts %q", parts)
	}
	// mixed with Read: what is left of the chunk, then the next
	r = must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	two := make([]byte, 2)
	must[int](t)(io.ReadFull(r, two))
	if string(two) != "01" {
		t.Fatalf("read %q", two)
	}
	for _, want := range []string{"23", "4567"} {
		if part := must[[]byte](t)(r.NextChunk()); string(part) != want {
			t.Fatalf("part %q, want %q", part, want)
		}
	}
	// the hash check at the end, and the same error after it
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
	r = must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	if _, err := chunks(t, r); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
	if _, err := r.NextChunk(); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("again: %v", err)
	}
}

func TestTakeCheckMovesTheHashCheckToTheCaller(t *testing.T) {
	ctx := context.Background()
	c, path := newStreamingContainerAt(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, streamText, "text/plain"))
	r := must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	sum := r.TakeCheck()
	if sum == nil || r.TakeCheck() != nil {
		t.Fatal("taken once")
	}
	for _, part := range must[[][]byte](t)(chunks(t, r)) {
		must[int](t)(sum.Write(part))
	}
	check(t, sum.Finish())
	// only before the first read, and only for the whole content
	r = must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	must[[]byte](t)(r.NextChunk())
	if r.TakeCheck() != nil {
		t.Fatal("after a read")
	}
	if must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f, amqhora.ByteRange(0, 4))).TakeCheck() != nil {
		t.Fatal("a range")
	}
	empty := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "empty"))
	if must[*amqhora.ContentReader](t)(c.OpenReader(ctx, empty)).TakeCheck() != nil {
		t.Fatal("no content")
	}
	// too little, or other bytes, is CORRUPT
	r = must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	sum = r.TakeCheck()
	must[int](t)(sum.Write(streamText[:20]))
	if err := sum.Finish(); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("too little: %v", err)
	}
	// damaged content: the reader no longer notices, the check does
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
	r = must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	sum = r.TakeCheck()
	for _, part := range must[[][]byte](t)(chunks(t, r)) {
		must[int](t)(sum.Write(part))
	}
	if err := sum.Finish(); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("damaged: %v", err)
	}
}

func TestTakeCheckOfSealedContent(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, streamText, "text/plain", amqhora.Sealed()))
	r := must[*amqhora.ContentReader](t)(c.OpenReader(ctx, f))
	sum := r.TakeCheck()
	parts := must[[][]byte](t)(chunks(t, r))
	if !bytes.Equal(bytes.Join(parts, nil), streamText) {
		t.Fatalf("parts %q", parts)
	}
	for _, part := range parts {
		must[int](t)(sum.Write(part))
	}
	check(t, sum.Finish())
}

func TestWriteFromWithCommitsAppRowsWithTheVersion(t *testing.T) {
	ctx := context.Background()
	c := newStreamingContainer(t)
	db := must[*sql.DB](t)(c.OpenAppDB(ctx))
	defer db.Close()
	must[sql.Result](t)(db.ExecContext(ctx, "CREATE TABLE x_test_tags (version_id BLOB PRIMARY KEY "+
		"REFERENCES versions(id) ON DELETE CASCADE, tag TEXT)"))
	tags := func() string {
		rows := must[*sql.Rows](t)(db.QueryContext(ctx, "SELECT tag FROM x_test_tags ORDER BY tag"))
		defer rows.Close()
		var all []string
		for rows.Next() {
			var tag string
			check(t, rows.Scan(&tag))
			all = append(all, tag)
		}
		check(t, rows.Err())
		return strings.Join(all, " ")
	}
	var v amqhora.ID
	f := must[amqhora.ID](t)(c.CreateFileFromWith(ctx, amqhora.RootID, "a", bytes.NewReader(streamText), "text/plain",
		func(tx *amqhora.WriteTx, f, version amqhora.ID) error {
			v = version
			if err := tx.SetKeepCopies(ctx, f, amqhora.KeepAll); err != nil {
				return err
			}
			_, err := tx.Exec(ctx, "INSERT INTO x_test_tags VALUES (?, 'first')", version[:])
			return err
		}))
	if n := must[amqhora.Node](t)(c.Node(ctx, f)); n.Head == nil || *n.Head != v || n.KeepCopies != amqhora.KeepAll {
		t.Fatalf("node %+v", n)
	}
	var changed int64
	v2 := must[amqhora.ID](t)(c.WriteFromWith(ctx, f, strings.NewReader("more"), "text/plain",
		func(tx *amqhora.WriteTx, version amqhora.ID) error {
			var err error
			changed, err = tx.Exec(ctx, "INSERT INTO x_test_tags VALUES (?, 'second')", version[:])
			return err
		}))
	if n := must[amqhora.Node](t)(c.Node(ctx, f)); *n.Head != v2 || changed != 1 {
		t.Fatalf("head %v, %d rows", n.Head, changed)
	}
	if got := tags(); got != "first second" {
		t.Fatalf("tags %q", got)
	}
	// an error in the callback rolls the version back too
	no := errors.New("no")
	_, err := c.WriteFromWith(ctx, f, strings.NewReader("gone"), "text/plain",
		func(tx *amqhora.WriteTx, version amqhora.ID) error {
			if _, err := tx.Exec(ctx, "INSERT INTO x_test_tags VALUES (?, 'third')", version[:]); err != nil {
				return err
			}
			return no
		})
	if err != no {
		t.Fatalf("got %v", err)
	}
	if n := must[amqhora.Node](t)(c.Node(ctx, f)); *n.Head != v2 || tags() != "first second" {
		t.Fatalf("head %v, tags %q", n.Head, tags())
	}
	// the checks of SetKeepCopies, and only the app's tables
	other := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "folder"))
	_, err = c.WriteFromWith(ctx, f, strings.NewReader("x"), "text/plain", func(tx *amqhora.WriteTx, _ amqhora.ID) error {
		return tx.SetKeepCopies(ctx, other, 0)
	})
	if !errors.Is(err, amqhora.ErrNotAFile) {
		t.Fatalf("got %v", err)
	}
	for _, query := range []string{
		"UPDATE nodes SET name = 'b'",
		"DELETE FROM versions",
		"INSERT INTO container_properties VALUES ('k', 'v')",
		"CREATE TABLE x_test_more (a)",
		"DROP TABLE x_test_tags",
		"PRAGMA foreign_keys = OFF",
	} {
		_, err := c.WriteFromWith(ctx, f, strings.NewReader("x"), "text/plain", func(tx *amqhora.WriteTx, _ amqhora.ID) error {
			_, err := tx.Exec(ctx, query)
			return err
		})
		if !errors.Is(err, amqhora.ErrInvalidArgument) {
			t.Fatalf("%s: %v", query, err)
		}
	}
	if n := must[amqhora.Node](t)(c.Node(ctx, f)); *n.Head != v2 || n.Name != "a" {
		t.Fatalf("node %+v", n)
	}
	// reading any table, and the package's own statements afterwards
	must[amqhora.ID](t)(c.WriteFromWith(ctx, f, strings.NewReader("y"), "text/plain",
		func(tx *amqhora.WriteTx, _ amqhora.ID) error {
			changed, err = tx.Exec(ctx, "UPDATE x_test_tags SET tag = tag || '!' WHERE version_id IN (SELECT id FROM versions)")
			return err
		}))
	if changed != 2 {
		t.Fatalf("%d rows", changed)
	}
	check(t, c.Rename(ctx, f, "b"))
}
