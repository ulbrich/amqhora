package amqhora_test

import (
	"bytes"
	"context"
	"errors"
	"path/filepath"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

func png(tag string) []byte { return append([]byte("\x89PNG\r\n\x1a\n"), tag...) }

func TestPreviewForASize(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	if _, ok, err := c.Previews().Get(ctx, file, 64); ok || err != nil {
		t.Fatalf("a new file has a preview: %v %v", ok, err)
	}
	for _, px := range []int{256, 32, 1024} {
		check(t, c.Previews().Set(ctx, file, png(string(rune('a'+px%26))), px))
	}
	for minPx, want := range map[int]int{1: 32, 32: 32, 33: 256, 256: 256, 1000: 1024, 4096: 1024} {
		p, ok, err := c.Previews().Get(ctx, file, minPx)
		if err != nil || !ok || p.MaxPx != want || p.MediaType != "image/png" {
			t.Errorf("Preview(%d) = %d %v %v, want %d", minPx, p.MaxPx, ok, err, want)
		}
	}
	var sizes []int
	for _, p := range must[[]amqhora.Preview](t)(c.Previews().All(ctx, file)) {
		sizes = append(sizes, p.MaxPx)
	}
	if len(sizes) != 3 || sizes[0] != 32 || sizes[2] != 1024 {
		t.Fatalf("got %v", sizes)
	}
	if _, _, err := c.Previews().Get(ctx, amqhora.MustParseID("0000000000000000000000000000abcd"), 1); !errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("got %v", err)
	}
}

func TestContainerPreview(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	check(t, c.Previews().SetContainer(ctx, png("cover"), 128))
	p, ok, err := c.Previews().Container(ctx, 512)
	if err != nil || !ok || !bytes.Equal(p.Image, png("cover")) || p.Node != amqhora.RootID {
		t.Fatalf("got %+v %v %v", p, ok, err)
	}
	if err := c.Previews().SetContainer(ctx, []byte("GIF89a"), 128); !errors.Is(err, amqhora.ErrInvalidPreview) {
		t.Fatalf("got %v", err)
	}
}

func TestSealedPreviewsNeedTheKey(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "x.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	check(t, c.Previews().SetContainer(ctx, png("cover"), 128))
	check(t, c.Close())
	rawSQL(t, path, "UPDATE previews SET encryption = 'xchacha20poly1305'")
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	if _, _, err := c.Previews().Container(ctx, 1); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("got %v", err)
	}
}
