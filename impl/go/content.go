package amqhora

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// Version is one version of a file. Once written, only DeletedAt can change.
type Version struct {
	ID        ID
	File      ID
	Parent    *ID    // the version this one was written on top of; nil for the first
	Label     string // generated, like RCS: "1", "2", "2.1.1", …
	Hash      string // SHA-256 of the content, 64 lowercase hex digits
	Size      int64
	MediaType string // e.g. "text/plain; charset=utf-8"
	Comment   string // empty if none
	CreatedBy string // who wrote it, e.g. "Jane Doe <jane@example.com>"; empty if none
	CreatedAt time.Time
	DeletedAt time.Time // zero unless the version is in the trash
}

// IsDeleted reports whether the version is in the trash.
func (v Version) IsDeleted() bool { return !v.DeletedAt.IsZero() }

// VersionOption sets optional fields of a new version.
type VersionOption func(*versionNote)

type versionNote struct{ comment, createdBy string }

// WithComment sets a new version's Comment (at most 64 KiB; empty means
// none).
func WithComment(s string) VersionOption { return func(n *versionNote) { n.comment = s } }

// WithAuthor sets who wrote a new version, its CreatedBy (at most 1 KiB;
// empty means none), e.g. "Jane Doe <jane@example.com>".
func WithAuthor(s string) VersionOption { return func(n *versionNote) { n.createdBy = s } }

func buildNote(opts []VersionOption) versionNote {
	var n versionNote
	for _, opt := range opts {
		opt(&n)
	}
	return n
}

func (n versionNote) check() error {
	if len(n.comment) > maxCommentBytes || len(n.createdBy) > maxCreatedByBytes ||
		!utf8.ValidString(n.comment) || !utf8.ValidString(n.createdBy) {
		return fail(CodeInvalidText, "comment or author too long or not valid UTF-8")
	}
	return nil
}

// Write stores new content as a new version on top of the file's current one,
// which it becomes, and returns the new version's ID.
func (c *Container) Write(ctx context.Context, file ID, content []byte, mediaType string, opts ...VersionOption) (ID, error) {
	note := buildNote(opts)
	sum := sha256.Sum256(content) // outside the lock: hashing takes time
	return c.insertNew(ctx, func(vid ID, now int64) error {
		if !ValidMediaType(mediaType) {
			return fail(CodeInvalidMediaType, "invalid media type %q", mediaType)
		}
		if err := note.check(); err != nil {
			return err
		}
		n, err := c.file(ctx, file)
		if err != nil {
			return err
		}
		if err := c.checkWritable(ctx, n); err != nil {
			return err
		}
		label, err := c.nextLabel(ctx, n)
		if err != nil {
			return err
		}
		if err := c.storeBlob(ctx, sum[:], content); err != nil {
			return err
		}
		return c.addVersion(ctx, n, vid, label, sum[:], mediaType, note, now)
	})
}

// SetHead makes an older version the current one; the next Write starts a
// branch from it. Nothing changes if it already is the current one.
func (c *Container) SetHead(ctx context.Context, file, to ID) error {
	return c.change(ctx, func(now int64) error {
		n, err := c.file(ctx, file)
		if err != nil {
			return err
		}
		if _, err := c.versionOf(ctx, n, to); err != nil {
			return err
		}
		if err := c.checkWritable(ctx, n); err != nil {
			return err
		}
		if n.Head != nil && *n.Head == to {
			return nil
		}
		return c.modify(ctx, file, "head_version_id = ?, updated_at = ?", to[:], now)
	})
}

// Revert writes the content and media type of the old version to again, as a
// new version on top of the current one, and returns the new version's ID.
func (c *Container) Revert(ctx context.Context, file, to ID, opts ...VersionOption) (ID, error) {
	note := buildNote(opts)
	return c.insertNew(ctx, func(vid ID, now int64) error {
		if err := note.check(); err != nil {
			return err
		}
		n, err := c.file(ctx, file)
		if err != nil {
			return err
		}
		old, err := c.versionOf(ctx, n, to)
		if err != nil {
			return err
		}
		if err := c.checkWritable(ctx, n); err != nil {
			return err
		}
		label, err := c.nextLabel(ctx, n)
		if err != nil {
			return err
		}
		hash, err := hex.DecodeString(old.Hash)
		if err != nil {
			return err
		}
		return c.addVersion(ctx, n, vid, label, hash, old.MediaType, note, now)
	})
}

// Read returns the content of a file's current version. It returns nil if the
// file has no content yet, and an empty, non-nil slice for empty content.
func (c *Container) Read(ctx context.Context, file ID) ([]byte, error) {
	return c.read(ctx, file, nil)
}

// ReadVersion returns the content of one version of a file.
func (c *Container) ReadVersion(ctx context.Context, file, version ID) ([]byte, error) {
	return c.read(ctx, file, &version)
}

func (c *Container) read(ctx context.Context, file ID, version *ID) (content []byte, err error) {
	err = c.view(ctx, func() error {
		n, err := c.file(ctx, file)
		if err != nil {
			return err
		}
		if version == nil {
			version = n.Head
		}
		if version == nil {
			return nil
		}
		v, err := c.versionOf(ctx, n, *version)
		if err != nil {
			return err
		}
		content, err = c.readBlob(ctx, v)
		return err
	})
	return content, err
}

// Version returns one version, or ErrNotFound.
func (c *Container) Version(ctx context.Context, id ID) (Version, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.version(ctx, id)
}

// Versions returns all versions of a file, oldest first.
//
// Versions made in the same millisecond are in the order of their IDs, which
// is the order they were made in with the default ID source.
func (c *Container) Versions(ctx context.Context, file ID) (found []Version, err error) {
	err = c.view(ctx, func() error {
		if _, err := c.file(ctx, file); err != nil {
			return err
		}
		found, err = c.versions(ctx, versionSelect+" WHERE v.node_id = ? ORDER BY v.created_at, v.id", file[:])
		return err
	})
	return found, err
}

// ---------------------------------------------------------------------------
// Helpers in the order of the specification's checks; the caller holds c.mu.

// file runs the first checks of every content operation: the node exists and
// is a file.
func (c *Container) file(ctx context.Context, id ID) (Node, error) {
	n, err := c.existing(ctx, id)
	if err == nil && !n.IsFile() {
		err = fail(CodeNotAFile, "%q is not a file", n.Name)
	}
	return n, err
}

// versionOf returns the version id of the file n.
func (c *Container) versionOf(ctx context.Context, n Node, id ID) (Version, error) {
	v, err := c.version(ctx, id)
	if err == nil && v.File != n.ID {
		err = fail(CodeNotFound, "no version %s of %q", id, n.Name)
	}
	return v, err
}

// checkWritable runs the last checks of every content change: outside the
// trash and writable.
func (c *Container) checkWritable(ctx context.Context, n Node) error {
	if t, err := c.inTrash(ctx, n.ID); err != nil || t {
		return or(err, fail(CodeInTrash, "the file is in the trash"))
	}
	if !n.IsWritable {
		return fail(CodeNotWritable, "%q is read-only", n.Name)
	}
	return nil
}

func (c *Container) version(ctx context.Context, id ID) (Version, error) {
	found, err := c.versions(ctx, versionSelect+" WHERE v.id = ?", id[:])
	if err != nil {
		return Version{}, err
	}
	if len(found) == 0 {
		return Version{}, fail(CodeNotFound, "no version %s", id)
	}
	return found[0], nil
}

// storeBlob stores content once per hash, split into chunks of the
// container's chunk size.
func (c *Container) storeBlob(ctx context.Context, hash, content []byte) error {
	if exists, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", hash); err != nil || exists {
		return err
	}
	if _, err := c.conn.ExecContext(ctx, "INSERT INTO blobs (hash, size) VALUES (?, ?)", hash, len(content)); err != nil {
		return err
	}
	insert, err := c.conn.PrepareContext(ctx, "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)")
	if err != nil {
		return err
	}
	defer insert.Close()
	size := c.info.ChunkSize
	for seq, off := 0, 0; off < len(content); seq, off = seq+1, off+size {
		chunk := content[off:min(off+size, len(content))]
		if _, err := insert.ExecContext(ctx, hash, seq, len(chunk), chunk); err != nil {
			return err
		}
	}
	return nil
}

// readBlob reads the content of v and checks it against its size and hash.
func (c *Container) readBlob(ctx context.Context, v Version) ([]byte, error) {
	if v.Size < 0 {
		return nil, fail(CodeCorrupt, "content %s has a negative size", v.Hash)
	}
	hash, err := hex.DecodeString(v.Hash)
	if err != nil {
		return nil, err
	}
	plain, err := c.flag(ctx, "SELECT compression IS NULL AND encryption IS NULL FROM blobs WHERE hash = ?", hash)
	if err != nil {
		return nil, err
	}
	if !plain {
		return nil, fail(CodeUnsupportedVersion, "compressed or sealed content needs a newer version of this package")
	}
	rows, err := c.conn.QueryContext(ctx, "SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	// Reserve at most one maximal chunk up front: the stored size may be damaged.
	out := make([]byte, 0, min(v.Size, MaxChunkSize))
	for i := 0; rows.Next(); i++ {
		var seq, size int
		var data []byte
		if err := rows.Scan(&seq, &size, &data); err != nil {
			return nil, err
		}
		if seq != i || len(data) != size {
			return nil, fail(CodeCorrupt, "chunk %d of %s is damaged", i, v.Hash)
		}
		out = append(out, data...)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if sum := sha256.Sum256(out); int64(len(out)) != v.Size || hex.EncodeToString(sum[:]) != v.Hash {
		return nil, fail(CodeCorrupt, "content %s does not match its hash", v.Hash)
	}
	return out, nil
}

// addVersion adds the version label on top of the file's head and makes it the head.
func (c *Container) addVersion(ctx context.Context, file Node, vid ID, label string, hash []byte, mediaType string, note versionNote, now int64) error {
	var parent []byte
	if file.Head != nil {
		parent = file.Head[:]
	}
	_, err := c.conn.ExecContext(ctx,
		"INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, created_at) "+
			"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
		vid[:], file.ID[:], parent, label, hash, mediaType, nullIfEmpty(note.comment), nullIfEmpty(note.createdBy), now)
	if err != nil {
		return err
	}
	return c.modify(ctx, file.ID, "head_version_id = ?, updated_at = ?", vid[:], now)
}

// nextLabel returns the version string of a new version on top of the file's
// head, or ErrVersionTooLong if it would not fit in 255 bytes.
func (c *Container) nextLabel(ctx context.Context, file Node) (string, error) {
	label, err := c.nextLabelOf(ctx, file)
	if err == nil && len(label) > maxVersionBytes {
		return "", fail(CodeVersionTooLong, "version string longer than %d bytes", maxVersionBytes)
	}
	return label, err
}

// nextLabelOf returns the head's string with its last number incremented if
// that is free and the head has no child yet, else a new branch "head.b.1"
// with the smallest b no string starts with.
func (c *Container) nextLabelOf(ctx context.Context, file Node) (string, error) {
	if file.Head == nil {
		return "1", nil
	}
	rows, err := c.conn.QueryContext(ctx, "SELECT id, parent_id, version FROM versions WHERE node_id = ?", file.ID[:])
	if err != nil {
		return "", err
	}
	defer rows.Close()
	head := *file.Head
	used := map[string]bool{}
	var parentLabel string
	hasChild := false
	for rows.Next() {
		var id, parent []byte
		var label string
		if err := rows.Scan(&id, &parent, &label); err != nil {
			return "", err
		}
		used[label] = true
		if string(id) == string(head[:]) {
			parentLabel = label
		}
		if string(parent) == string(head[:]) {
			hasChild = true
		}
	}
	if err := rows.Err(); err != nil {
		return "", err
	}
	parts := strings.Split(parentLabel, ".")
	last, err := strconv.Atoi(parts[len(parts)-1])
	if err != nil {
		return "", fail(CodeCorrupt, "invalid version string %q", parentLabel)
	}
	parts[len(parts)-1] = strconv.Itoa(last + 1)
	if next := strings.Join(parts, "."); !hasChild && !used[next] {
		return next, nil
	}
	for b := 1; ; b++ {
		prefix := parentLabel + "." + strconv.Itoa(b) + "."
		taken := false
		for u := range used {
			if strings.HasPrefix(u, prefix) {
				taken = true
				break
			}
		}
		if !taken {
			return prefix + "1", nil
		}
	}
}

func nullIfEmpty(s string) any {
	if s == "" {
		return nil
	}
	return s
}
