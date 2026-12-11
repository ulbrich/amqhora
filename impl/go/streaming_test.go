package amqhora_test

import (
	"bytes"
	"context"
	"errors"
	"io"
	"path/filepath"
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
