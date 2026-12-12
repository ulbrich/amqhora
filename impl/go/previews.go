package amqhora

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"time"
)

// Previews are the preview images of nodes and of the container. Get them
// with Container.Previews; the view holds no state of its own.
type Previews struct{ c *Container }

// Previews returns the container's previews group.
func (c *Container) Previews() Previews { return Previews{c} }

// Sizes of a preview's longest side, in pixels.
const (
	MinPreviewPx = 16
	MaxPreviewPx = 4096
)

// Preview is an image of a node that file managers and apps can show without
// opening the app. The root's previews stand for the container.
type Preview struct {
	Node      ID
	MaxPx     int    // the longest side in pixels, as the app said
	MediaType string // image/png, image/jpeg or image/webp
	Image     []byte
	CreatedAt time.Time
	Sealed    bool // stored encrypted, as every preview of a file with sealed content
}

// PreviewMediaType returns the media type of an image from its magic number:
// image/png, image/jpeg or image/webp, or "" for anything else. Images are
// never decoded.
func PreviewMediaType(image []byte) string {
	switch {
	case bytes.HasPrefix(image, []byte("\x89PNG\r\n\x1a\n")):
		return "image/png"
	case bytes.HasPrefix(image, []byte{0xFF, 0xD8, 0xFF}):
		return "image/jpeg"
	case len(image) >= 12 && bytes.HasPrefix(image, []byte("RIFF")) && string(image[8:12]) == "WEBP":
		return "image/webp"
	}
	return ""
}

// Set stores an image of a node whose longest side is maxPx pixels
// (16 to 4,096), replacing the one of that size. The image must be PNG, JPEG
// or WebP; otherwise, or for another size, it returns ErrInvalidPreview. The
// app decides what gets a preview and renders it; this package never decodes
// images. Previews are not part of the trash or of a file's versions: a node
// in the trash or a read-only file can get them too. A file with sealed content
// gets sealed previews, which needs the container unlocked.
func (g Previews) Set(ctx context.Context, node ID, image []byte, maxPx int) error {
	c := g.c
	return c.change(ctx, func(now int64) error {
		p, err := c.checkSetPreview(ctx, node, image, maxPx)
		if err != nil || p.same {
			return err
		}
		return c.insertPreview(ctx, node, maxPx, p.mediaType, image, p.sealed, now)
	})
}

// previewPlan is a checked Previews.Set.
type previewPlan struct {
	mediaType    string
	sealed, same bool // same: the preview is stored already
}

// checkSetPreview runs the checks of Previews.Set. Order: SPECIFICATION
// 3.3, set_preview.
func (c *Container) checkSetPreview(ctx context.Context, node ID, image []byte, maxPx int) (previewPlan, error) {
	var p previewPlan
	if _, err := c.existing(ctx, node); err != nil { // NOT_FOUND
		return p, err
	}
	if err := ensure(maxPx >= MinPreviewPx && maxPx <= MaxPreviewPx, CodeInvalidPreview,
		"a preview has %d to %d pixels, not %d", MinPreviewPx, MaxPreviewPx, maxPx); err != nil {
		return p, err
	}
	p.mediaType = PreviewMediaType(image)
	if err := ensure(p.mediaType != "", CodeInvalidPreview, "a preview is a PNG, JPEG or WebP image"); err != nil {
		return p, err
	}
	var err error
	if p.sealed, err = c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash "+
		"WHERE v.node_id = ? AND b.encryption IS NOT NULL)", node[:]); err != nil {
		return p, err
	}
	if p.sealed {
		if err := c.requireKey(ctx); err != nil { // NOT_ENCRYPTED, LOCKED
			return p, err
		}
	}
	stored, err := c.previewRows(ctx, node)
	if err != nil {
		return p, err
	}
	for _, q := range stored {
		if q.MaxPx == maxPx && q.Sealed == p.sealed {
			plain, err := c.previewImage(q) // CORRUPT
			if err != nil {
				return p, err
			}
			p.same = bytes.Equal(plain, image)
		}
	}
	return p, nil
}

// SetContainer is Set for the container: the root's preview.
func (g Previews) SetContainer(ctx context.Context, image []byte, maxPx int) error {
	return g.Set(ctx, RootID, image, maxPx)
}

// UseAsContainer makes a node's previews the container's: the root's
// previews become copies of them (none, if the node has none). It returns
// ErrIsRoot for the root. Sealed previews stay sealed, which needs the
// container unlocked.
func (g Previews) UseAsContainer(ctx context.Context, node ID) error {
	c := g.c
	return c.change(ctx, func(now int64) error {
		theirs, same, err := c.checkUseAsContainer(ctx, node)
		if err != nil || same {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "DELETE FROM previews WHERE node_id = ?", RootID[:]); err != nil {
			return err
		}
		for _, p := range theirs {
			if err := c.insertPreview(ctx, RootID, p.MaxPx, p.MediaType, p.Image, p.Sealed, now); err != nil {
				return err
			}
		}
		return nil
	})
}

// checkUseAsContainer runs the checks of Previews.UseAsContainer and
// returns the node's previews with their images opened; same is true if
// the root has them already. Order: SPECIFICATION 3.3, use_as_container_preview.
func (c *Container) checkUseAsContainer(ctx context.Context, node ID) (theirs []Preview, same bool, err error) {
	n, err := c.existing(ctx, node) // NOT_FOUND
	if err != nil {
		return nil, false, err
	}
	if err := ensure(!n.IsRoot(), CodeIsRoot, "the root's previews are the container's already"); err != nil {
		return nil, false, err
	}
	if theirs, err = c.previewRows(ctx, node); err != nil {
		return nil, false, err
	}
	for _, p := range theirs {
		if p.Sealed {
			if err := c.requireKey(ctx); err != nil { // NOT_ENCRYPTED, LOCKED
				return nil, false, err
			}
			break
		}
	}
	ours, err := c.previewRows(ctx, RootID)
	if err != nil {
		return nil, false, err
	}
	if same, err = c.samePreviews(theirs, ours); err != nil || same { // CORRUPT
		return nil, same, err
	}
	for i := range theirs {
		if theirs[i].Image, err = c.previewImage(theirs[i]); err != nil { // CORRUPT
			return nil, false, err
		}
	}
	return theirs, false, nil
}

// samePreviews reports whether two nodes' previews have the same images at the
// same sizes, sealed alike; both are sorted by size.
func (c *Container) samePreviews(a, b []Preview) (bool, error) {
	if len(a) != len(b) {
		return false, nil
	}
	for i := range a {
		if a[i].MaxPx != b[i].MaxPx || a[i].Sealed != b[i].Sealed {
			return false, nil
		}
		x, err := c.previewImage(a[i])
		if err != nil {
			return false, err
		}
		y, err := c.previewImage(b[i])
		if err != nil || !bytes.Equal(x, y) {
			return false, err
		}
	}
	return true, nil
}

// Get returns the preview of a node to show at minPx pixels: the smallest
// one at least that large, else the largest there is. ok is false if the node
// has none.
func (g Previews) Get(ctx context.Context, node ID, minPx int) (p Preview, ok bool, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		all, err := c.nodePreviews(ctx, node)
		if err != nil || len(all) == 0 {
			return err
		}
		ok = true
		p = all[len(all)-1]
		for _, q := range all {
			if q.MaxPx >= minPx {
				p = q
				break
			}
		}
		return nil
	})
	return p, ok, err
}

// Container is Get for the container: the root's preview.
func (g Previews) Container(ctx context.Context, minPx int) (Preview, bool, error) {
	return g.Get(ctx, RootID, minPx)
}

// All returns the previews of a node, smallest first. Sealed previews
// need the container unlocked (ErrLocked).
func (g Previews) All(ctx context.Context, node ID) (found []Preview, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		found, err = c.nodePreviews(ctx, node)
		return err
	})
	return found, err
}

// Remove removes every preview of a node.
func (g Previews) Remove(ctx context.Context, node ID) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		if _, err := c.existing(ctx, node); err != nil { // NOT_FOUND: SPECIFICATION 3.3, remove_previews
			return err
		}
		_, err := c.conn.ExecContext(ctx, "DELETE FROM previews WHERE node_id = ?", node[:])
		return err
	})
}

// ---------------------------------------------------------------------------
// Helpers; the caller holds the lock.

func (c *Container) nodePreviews(ctx context.Context, node ID) ([]Preview, error) {
	if _, err := c.existing(ctx, node); err != nil {
		return nil, err
	}
	found, err := c.previewRows(ctx, node)
	if err != nil {
		return nil, err
	}
	for i := range found {
		if found[i].Image, err = c.previewImage(found[i]); err != nil {
			return nil, err
		}
	}
	return found, nil
}

// previewImage is the image of a preview row: opened if sealed.
func (c *Container) previewImage(p Preview) ([]byte, error) {
	if !p.Sealed {
		return p.Image, nil
	}
	return c.open(sealContext("previews.data", p.Node[:], be32(p.MaxPx)), p.Image)
}

func (c *Container) insertPreview(ctx context.Context, node ID, maxPx int, mediaType string, image []byte, sealed bool,
	now int64) error {
	var encryption any
	if sealed {
		var err error
		if image, err = c.seal(c.random, sealContext("previews.data", node[:], be32(maxPx)), image); err != nil {
			return err
		}
		encryption = "xchacha20poly1305"
	}
	_, err := c.conn.ExecContext(ctx,
		"INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) VALUES (?, ?, ?, ?, ?, ?)",
		node[:], maxPx, mediaType, encryption, image, now)
	return err
}

// sealPreviews seals the previews of a node that are not sealed yet; stored
// are its previews (previewRows).
func (c *Container) sealPreviews(ctx context.Context, node ID, stored []Preview) error {
	for _, p := range stored {
		if p.Sealed {
			continue
		}
		data, err := c.seal(c.random, sealContext("previews.data", node[:], be32(p.MaxPx)), p.Image)
		if err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx,
			"UPDATE previews SET data = ?, encryption = 'xchacha20poly1305' WHERE node_id = ? AND max_px = ?",
			data, node[:], p.MaxPx); err != nil {
			return err
		}
	}
	return nil
}

// previewRows returns a node's previews as stored: sealed images sealed.
func (c *Container) previewRows(ctx context.Context, node ID) ([]Preview, error) {
	rows, err := c.conn.QueryContext(ctx,
		"SELECT max_px, media_type, encryption IS NOT NULL, data, created_at FROM previews WHERE node_id = ? ORDER BY max_px",
		node[:])
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var found []Preview
	for rows.Next() {
		p := Preview{Node: node}
		var created int64
		if err := rows.Scan(&p.MaxPx, &p.MediaType, &p.Sealed, &p.Image, &created); err != nil {
			return nil, err
		}
		if err := storedText(p.MediaType); err != nil {
			return nil, err
		}
		p.CreatedAt = millis(created)
		found = append(found, p)
	}
	return found, rows.Err()
}

// DumpPreview is one preview, with its image as SHA-256 (nil if sealed while
// locked) and size.
type DumpPreview struct {
	Node      string  `json:"node"`
	MaxPx     int     `json:"max_px"`
	MediaType string  `json:"media_type"`
	Hash      *string `json:"hash"`
	Size      int     `json:"size"`
	CreatedAt int64   `json:"created_at"`
	Sealed    bool    `json:"sealed"`
}

func (c *Container) dumpPreviews(ctx context.Context) ([]DumpPreview, error) {
	rows, err := c.conn.QueryContext(ctx,
		"SELECT node_id, max_px, media_type, encryption IS NOT NULL, data, created_at FROM previews ORDER BY node_id, max_px")
	if err != nil {
		return nil, err
	}
	var stored []Preview
	for rows.Next() {
		var p Preview
		var node []byte
		var created int64
		if err := rows.Scan(&node, &p.MaxPx, &p.MediaType, &p.Sealed, &p.Image, &created); err != nil {
			rows.Close()
			return nil, err
		}
		if p.Node, err = idFromBytes(node); err != nil {
			rows.Close()
			return nil, err
		}
		p.CreatedAt = millis(created)
		stored = append(stored, p)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return nil, err
	}
	found := []DumpPreview{}
	for _, p := range stored {
		d := DumpPreview{Node: p.Node.Hex(), MaxPx: p.MaxPx, MediaType: p.MediaType, CreatedAt: p.CreatedAt.UnixMilli(),
			Sealed: p.Sealed, Size: len(p.Image)}
		if p.Sealed {
			d.Size -= sealedOverhead
		}
		if !p.Sealed || c.key != nil {
			image, err := c.previewImage(p)
			if err != nil {
				return nil, err
			}
			sum := hex.EncodeToString(sha256Sum(image))
			d.Hash = &sum
		}
		found = append(found, d)
	}
	return found, nil
}

func sha256Sum(b []byte) []byte {
	sum := sha256.Sum256(b)
	return sum[:]
}
