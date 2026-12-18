package amqhora

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"strconv"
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
	// Sealed: content, comment and author are encrypted. Hash is then an
	// HMAC; Comment and CreatedBy read as empty while the container is locked.
	Sealed bool

	hasText bool // a comment or author, also while locked
}

// IsDeleted reports whether the version is in the trash.
func (v Version) IsDeleted() bool { return !v.DeletedAt.IsZero() }

// VersionOption sets optional fields of a new version.
type VersionOption func(*versionNote)

type versionNote struct {
	comment, createdBy string
	sealed             bool
}

// Sealed seals a new version's content, comment and author, and the file's
// previews (SPECIFICATION 2.11). It needs the container unlocked: ErrNotEncrypted
// without any key, ErrLocked. Only for Write: Revert copies whether the old
// version is sealed.
func Sealed() VersionOption { return func(n *versionNote) { n.sealed = true } }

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
	src := c.contentSource(content, note) // outside the lock: hashing takes time
	return c.insertNew(ctx, func(vid ID, now int64) error {
		p, err := c.checkWrite(ctx, vid, file, nil, mediaType, note, &src, now)
		if err != nil {
			return err
		}
		return c.applyWrite(ctx, p)
	})
}

// FileOption sets how CreateFileWithContent makes the file and its first
// version: a NodeOption (SealedName) or a VersionOption (Sealed, WithComment,
// WithAuthor).
type FileOption interface {
	applyFile(*nodeOptions, *versionNote)
}

func (o NodeOption) applyFile(n *nodeOptions, _ *versionNote)    { o(n) }
func (o VersionOption) applyFile(_ *nodeOptions, v *versionNote) { o(v) }

// CreateFileWithContent creates a file in parent with content as its first
// version, in one transaction, and returns the file's ID. It creates and
// writes as CreateFile and Write would, at the same time, with their checks
// in that order: if either fails, nothing changes.
func (c *Container) CreateFileWithContent(ctx context.Context, parent ID, name string, content []byte, mediaType string,
	opts ...FileOption) (ID, error) {
	var o nodeOptions
	var note versionNote
	for _, opt := range opts {
		opt.applyFile(&o, &note)
	}
	src := c.contentSource(content, note) // outside the lock: hashing takes time
	unlock, err := c.lock(ctx)
	if err != nil {
		return ID{}, err
	}
	defer unlock()
	id, vid, now := c.ids.NextID(), c.ids.NextID(), c.now()
	err = c.transaction(ctx, true, func() error {
		p, err := c.checkCreateWithContent(ctx, id, vid, parent, name, o.sealed, mediaType, note, &src, now)
		if err != nil {
			return err
		}
		return c.applyCreateWithContent(ctx, p)
	})
	if err != nil {
		return ID{}, err
	}
	return id, nil
}

// createWithContentPlan is a checked CreateFileWithContent or
// CreateFileFrom.
type createWithContentPlan struct {
	create createPlan
	write  writePlan
}

// checkCreateWithContent runs the checks of CreateFileWithContent: those of
// CreateFile, then those of Write for the new file. src is nil for checks
// before the content is known. Order: SPECIFICATION 3.3, create_file, then
// write.
func (c *Container) checkCreateWithContent(ctx context.Context, id, vid, parent ID, name string, sealedName bool,
	mediaType string, note versionNote, src *contentSource, now int64) (createWithContentPlan, error) {
	create, err := c.checkCreate(ctx, id, KindFile, parent, name, sealedName, now)
	if err != nil {
		return createWithContentPlan{}, err
	}
	// the new file: outside the trash (as its parent), writable, no versions
	file := Node{ID: id, Kind: KindFile, Parent: &parent, IsWritable: true}
	write, err := c.checkWrite(ctx, vid, id, &file, mediaType, note, src, now)
	if err != nil {
		return createWithContentPlan{}, err
	}
	return createWithContentPlan{create: create, write: write}, nil
}

func (c *Container) applyCreateWithContent(ctx context.Context, p createWithContentPlan) error {
	if err := c.applyCreate(ctx, p.create); err != nil {
		return err
	}
	return c.applyWrite(ctx, p.write)
}

// contentSource is new content for a version: its size, how to get its hash
// (keyed with the data key if sealed) and its chunks.
type contentSource struct {
	size int64
	// hash returns the hash of the plain content, keyed if sealed; a check
	// of a write right after requireKey. It may fail with ErrLocked (staged
	// content whose data key changed).
	hash func() ([]byte, error)
	// chunks emits the content in chunks of the container's chunk size;
	// called only if the content is not stored yet.
	chunks func(emit func([]byte) error) error
}

// contentSource returns the source of content in memory; it hashes content
// now, so call it before taking the lock.
func (c *Container) contentSource(content []byte, note versionNote) contentSource {
	sum := sha256.Sum256(content)
	return contentSource{
		size: int64(len(content)),
		hash: func() ([]byte, error) {
			if note.sealed {
				return mac(c.key.content, content), nil
			}
			return sum[:], nil
		},
		chunks: func(emit func([]byte) error) error {
			size := c.info.ChunkSize
			for off := 0; off < len(content); off += size {
				if err := emit(content[off:min(off+size, len(content))]); err != nil {
					return err
				}
			}
			return nil
		},
	}
}

// writePlan is a checked Write: what the version is made of.
type writePlan struct {
	vid       ID
	file      Node
	label     string
	hash      []byte
	mediaType string
	note      versionNote
	src       *contentSource
	previews  []Preview // the file's previews, to seal with sealed content
	now       int64
}

// checkWrite runs the checks of Write with the new version's ID; newFile is
// the file CreateFileWithContent makes in the same transaction, else nil.
// src is nil for the checks before streamed content is read: the hash is
// then not known. Order: SPECIFICATION 3.3, write.
func (c *Container) checkWrite(ctx context.Context, vid, file ID, newFile *Node, mediaType string, note versionNote,
	src *contentSource, now int64) (writePlan, error) {
	p := writePlan{vid: vid, mediaType: mediaType, note: note, src: src, now: now}
	if err := c.checkNewID(ctx, vid); err != nil { // ID_TAKEN, HARD_DELETED
		return p, err
	}
	if newFile != nil {
		if err := ensure(vid != newFile.ID, CodeIDTaken, "ID %s is in use", vid); err != nil {
			return p, err
		}
	}
	return c.checkWriteContent(ctx, p, file, newFile)
}

// checkWriteContent runs the checks of Write after the new ID's, for the
// plan p with its ID, media type, note and source set.
func (c *Container) checkWriteContent(ctx context.Context, p writePlan, file ID, newFile *Node) (writePlan, error) {
	mediaType, note, src := p.mediaType, p.note, p.src
	if err := ensure(ValidMediaType(mediaType), CodeInvalidMediaType, "invalid media type %q", mediaType); err != nil {
		return p, err
	}
	if err := note.check(); err != nil { // INVALID_TEXT
		return p, err
	}
	if newFile != nil {
		p.file = *newFile
	} else {
		var err error
		if p.file, err = c.file(ctx, file); err != nil { // NOT_FOUND, NOT_A_FILE
			return p, err
		}
		if err := c.checkWritable(ctx, p.file); err != nil { // IN_TRASH, NOT_WRITABLE
			return p, err
		}
	}
	if note.sealed {
		if err := c.requireKey(ctx); err != nil { // NOT_ENCRYPTED, LOCKED
			return p, err
		}
	}
	var err error
	if src != nil {
		// LOCKED if the data key changed while staging: part of the key
		// check, so before VERSION_TOO_LONG (SPECIFICATION 3.3)
		if p.hash, err = src.hash(); err != nil {
			return p, err
		}
	}
	if p.label, err = c.nextLabel(ctx, p.file); err != nil { // VERSION_TOO_LONG
		return p, err
	}
	if note.sealed && newFile == nil {
		if p.previews, err = c.previewRows(ctx, file); err != nil {
			return p, err
		}
	}
	return p, nil
}

// applyWrite makes the version of a checked Write and prunes.
func (c *Container) applyWrite(ctx context.Context, p writePlan) error {
	if err := c.storeBlob(ctx, p.hash, p.src.size, p.src.chunks, p.note.sealed); err != nil {
		return err
	}
	if err := c.addVersion(ctx, p.file, p.vid, p.label, p.hash, p.mediaType, p.note, p.previews, p.now); err != nil {
		return err
	}
	return c.prune(ctx, p.file.ID)
}

// SetHead makes an older version the current one; the next Write starts a
// branch from it. A version in the trash cannot become the current one
// (ErrInTrash). Nothing changes if it already is the current one.
func (c *Container) SetHead(ctx context.Context, file, to ID) error {
	return c.change(ctx, func(now int64) error {
		p, err := c.checkSetHead(ctx, file, to, now)
		if err != nil {
			return err
		}
		return c.applyNodeChange(ctx, p)
	})
}

// checkSetHead runs the checks of SetHead. Order: SPECIFICATION 3.3,
// set_head.
func (c *Container) checkSetHead(ctx context.Context, file, to ID, now int64) (nodeChange, error) {
	n, err := c.file(ctx, file) // NOT_FOUND, NOT_A_FILE
	if err != nil {
		return nodeChange{}, err
	}
	v, err := c.versionOf(ctx, n, to) // NOT_FOUND
	if err != nil {
		return nodeChange{}, err
	}
	if err := c.checkWritable(ctx, n); err != nil { // IN_TRASH, NOT_WRITABLE
		return nodeChange{}, err
	}
	if err := ensure(!v.IsDeleted(), CodeInTrash, "version %s is in the trash", to); err != nil {
		return nodeChange{}, err
	}
	if n.Head != nil && *n.Head == to {
		return nodeChange{}, nil
	}
	return nodeChange{id: file, assignments: "head_version_id = ?, updated_at = ?", args: []any{to[:], now}}, nil
}

// Revert writes the content and media type of the old version to again, as a
// new version on top of the current one, and returns the new version's ID. The
// old version may be in the trash. The copy of a sealed version is sealed, which
// needs the container unlocked.
func (c *Container) Revert(ctx context.Context, file, to ID, opts ...VersionOption) (ID, error) {
	note := buildNote(opts)
	return c.insertNew(ctx, func(vid ID, now int64) error {
		p, err := c.checkRevert(ctx, vid, file, to, note, now)
		if err != nil {
			return err
		}
		return c.applyRevert(ctx, p)
	})
}

// applyRevert makes the version of a checked Revert, of content that is
// stored, and prunes.
func (c *Container) applyRevert(ctx context.Context, p writePlan) error {
	if err := c.addVersion(ctx, p.file, p.vid, p.label, p.hash, p.mediaType, p.note, p.previews, p.now); err != nil {
		return err
	}
	return c.prune(ctx, p.file.ID)
}

// checkRevert runs the checks of Revert with the new version's ID; the plan
// is that of a write of content that is stored. Order: SPECIFICATION 3.3,
// revert.
func (c *Container) checkRevert(ctx context.Context, vid, file, to ID, note versionNote, now int64) (writePlan, error) {
	p := writePlan{vid: vid, now: now}
	if err := c.checkNewID(ctx, vid); err != nil { // ID_TAKEN, HARD_DELETED
		return p, err
	}
	if err := note.check(); err != nil { // INVALID_TEXT
		return p, err
	}
	var err error
	if p.file, err = c.file(ctx, file); err != nil { // NOT_FOUND, NOT_A_FILE
		return p, err
	}
	old, err := c.versionOf(ctx, p.file, to) // NOT_FOUND
	if err != nil {
		return p, err
	}
	if err := c.checkWritable(ctx, p.file); err != nil { // IN_TRASH, NOT_WRITABLE
		return p, err
	}
	if note.sealed = old.Sealed; old.Sealed {
		if err := c.requireKey(ctx); err != nil { // NOT_ENCRYPTED, LOCKED
			return p, err
		}
	}
	if p.label, err = c.nextLabel(ctx, p.file); err != nil { // VERSION_TOO_LONG
		return p, err
	}
	if p.hash, err = hex.DecodeString(old.Hash); err != nil {
		return p, err
	}
	if note.sealed {
		if p.previews, err = c.previewRows(ctx, file); err != nil {
			return p, err
		}
	}
	p.note, p.mediaType = note, old.MediaType
	return p, nil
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
func (c *Container) Version(ctx context.Context, id ID) (v Version, err error) {
	// in a transaction: the check for a stale key and the opening of sealed
	// comments and authors see the same wrappings
	err = c.view(ctx, func() error {
		v, err = c.version(ctx, id)
		return err
	})
	return v, err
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
// Helpers in the order of the specification's checks; the caller holds the lock.

// file runs the first checks of every content operation: the node exists and
// is a file.
func (c *Container) file(ctx context.Context, id ID) (Node, error) {
	n, err := c.existing(ctx, id)
	if err == nil && !n.IsFile() {
		err = fail(CodeNotAFile, "node %s is not a file", n.ID)
	}
	return n, err
}

// versionOf returns the version id of the file n.
func (c *Container) versionOf(ctx context.Context, n Node, id ID) (Version, error) {
	v, err := c.version(ctx, id)
	if err == nil && v.File != n.ID {
		err = fail(CodeNotFound, "no version %s of %s", id, n.ID)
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
		return fail(CodeNotWritable, "file %s is read-only", n.ID)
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

// storeBlob stores content of size bytes once per hash, from chunks of the
// container's chunk size, each sealed on its own if sealed.
func (c *Container) storeBlob(ctx context.Context, hash []byte, size int64, chunks func(emit func([]byte) error) error, sealed bool) error {
	if exists, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", hash); err != nil || exists {
		return err
	}
	var encryption any
	if sealed {
		encryption = "xchacha20poly1305"
	}
	if _, err := c.conn.ExecContext(ctx, "INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)",
		hash, size, encryption); err != nil {
		return err
	}
	seq := 0
	return chunks(func(chunk []byte) error {
		data := chunk
		if sealed {
			var err error
			if data, err = c.seal(c.random, sealContext("blob_chunks.data", hash, be64(int64(seq))), chunk); err != nil {
				return err
			}
		}
		_, err := c.conn.ExecContext(ctx, "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)",
			hash, seq, len(chunk), data)
		seq++
		return err
	})
}

// blobOf runs the checks of every read of v's content and returns the hash
// of its blob and whether it is sealed: a size that is not negative, content
// this package can read (ErrUnsupportedVersion), and the key for sealed
// content (ErrLocked).
func (c *Container) blobOf(ctx context.Context, v Version) (hash []byte, sealed bool, err error) {
	if v.Size < 0 {
		return nil, false, fail(CodeCorrupt, "content %s has a negative size", v.Hash)
	}
	if hash, err = hex.DecodeString(v.Hash); err != nil {
		return nil, false, err
	}
	var compressed bool
	if err := c.conn.QueryRowContext(ctx, "SELECT compression IS NOT NULL, encryption IS NOT NULL FROM blobs WHERE hash = ?",
		hash).Scan(&compressed, &sealed); err != nil {
		if errors.Is(err, sql.ErrNoRows) { // the version was read in this transaction (its LEFT JOIN already reports a missing row)
			err = fail(CodeCorrupt, "the content of version %s is missing", v.ID)
		}
		return nil, false, err
	}
	if compressed {
		return nil, false, fail(CodeUnsupportedVersion, "compressed content needs a newer version of this package")
	}
	if sealed && c.key == nil {
		return nil, false, fail(CodeLocked, "the content is sealed and the container locked")
	}
	return hash, sealed, nil
}

// chunkData returns the stored data of chunk seq of the blob hash; found is
// false if there is no such chunk.
func (c *Container) chunkData(ctx context.Context, hash []byte, seq int64) (data []byte, found bool, err error) {
	err = c.conn.QueryRowContext(ctx, "SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", hash, seq).Scan(&data)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, false, nil
	}
	return data, err == nil, err
}

// openChunk returns the content of chunk seq of the blob hash from its stored
// data: as it is for plain content (key nil), else opened with key; errSealed
// if it does not open.
func openChunk(key *dataKey, hash []byte, seq int64, data []byte) ([]byte, error) {
	if key == nil {
		return data, nil
	}
	return openWith(key.seal, key.id, sealContext("blob_chunks.data", hash, be64(seq)), data)
}

// openChunkOrCorrupt is openChunk with ErrCorrupt for a chunk that does not
// open.
func openChunkOrCorrupt(key *dataKey, hash []byte, seq int64, data []byte) ([]byte, error) {
	plain, err := openChunk(key, hash, seq, data)
	if errors.Is(err, errSealed) {
		return nil, fail(CodeCorrupt, "chunk %d of %x does not open", seq, hash)
	}
	return plain, err
}

// readBlob reads the content of v and checks it against its size and hash.
func (c *Container) readBlob(ctx context.Context, v Version) ([]byte, error) {
	// Reserve at most one maximal chunk up front: the stored size may be damaged.
	out := make([]byte, 0, min(v.Size, MaxChunkSize))
	err := c.eachChunk(ctx, v, func(data []byte) error {
		out = append(out, data...)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// eachChunk calls f with each chunk of the content of v, in order, and then
// checks the content against its size and hash: f sees the content before
// it is known to be intact. The caller holds the lock; f must not use the
// connection.
func (c *Container) eachChunk(ctx context.Context, v Version, f func([]byte) error) error {
	hash, sealed, err := c.blobOf(ctx, v)
	if err != nil {
		return err
	}
	var key *dataKey
	h := sha256.New()
	if sealed {
		key = c.key
		h = hmac.New(sha256.New, c.key.content)
	}
	i, size := int64(0), int64(0)
	err = c.eachRow(ctx, "SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", []any{hash},
		func(rows *sql.Rows) error {
			var seq, chunkSize int64
			var data []byte
			if err := rows.Scan(&seq, &chunkSize, &data); err != nil {
				return err
			}
			data, err := openChunkOrCorrupt(key, hash, seq, data)
			if err != nil {
				return err
			}
			if seq != i || int64(len(data)) != chunkSize {
				return fail(CodeCorrupt, "chunk %d of %s is damaged", i, v.Hash)
			}
			h.Write(data)
			size += chunkSize
			i++
			return f(data)
		})
	if err != nil {
		return err
	}
	if size != v.Size || hex.EncodeToString(h.Sum(nil)) != v.Hash {
		return fail(CodeCorrupt, "content %s does not match its hash", v.Hash)
	}
	return nil
}

// addVersion adds the version label on top of the file's head and makes it
// the head; previews are the file's, sealed if the version is.
func (c *Container) addVersion(ctx context.Context, file Node, vid ID, label string, hash []byte, mediaType string,
	note versionNote, previews []Preview, now int64) error {
	var parent []byte
	if file.Head != nil {
		parent = file.Head[:]
	}
	comment, err := c.sealText(note.sealed, sealContext("versions.comment", vid[:]), note.comment)
	if err != nil {
		return err
	}
	createdBy, err := c.sealText(note.sealed, sealContext("versions.created_by", vid[:]), note.createdBy)
	if err != nil {
		return err
	}
	_, err = c.conn.ExecContext(ctx,
		"INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, created_at) "+
			"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
		vid[:], file.ID[:], parent, label, hash, mediaType, comment, createdBy, now)
	if err != nil {
		return err
	}
	if note.sealed {
		if err := c.sealPreviews(ctx, file.ID, previews); err != nil {
			return err
		}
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
// that was never used and the head has no child yet, else a new branch
// "head.b.1" with the smallest b no string starts with, counting the strings
// of hard-deleted versions too.
func (c *Container) nextLabelOf(ctx context.Context, file Node) (string, error) {
	if file.Head == nil {
		return "1", nil
	}
	// looks up only the strings that could collide, in SQLite: reading every
	// version and tombstone of the file slowed down each write. The
	// versions' strings are indexed; the tombstones' are not, so SQLite
	// still steps through the file's tombstones.
	head := *file.Head
	var parentLabel string
	err := c.conn.QueryRowContext(ctx, "SELECT version FROM versions WHERE id = ? AND node_id = ?", head[:], file.ID[:]).
		Scan(&parentLabel)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	hasChild, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM versions WHERE parent_id = ? AND node_id = ?)", head[:], file.ID[:])
	if err != nil {
		return "", err
	}
	// as digits: the schema allows numbers beyond int64
	next := incrementLabel(parentLabel)
	if !hasChild {
		// only next itself sorts from it to it with a NUL appended
		used, err := c.labelUsed(ctx, file.ID, next, next+"\x00")
		if err != nil || !used {
			return next, err
		}
	}
	for b := 1; ; b++ {
		// the strings that start with prefix sort from it to the same with
		// '/', the byte after '.', in its place
		prefix := parentLabel + "." + strconv.Itoa(b) + "."
		used, err := c.labelUsed(ctx, file.ID, prefix, parentLabel+"."+strconv.Itoa(b)+"/")
		if err != nil || !used {
			return prefix + "1", err
		}
	}
}

// labelUsed reports whether a version of file, or a hard-deleted one (whose
// strings are never used again), has a string from from up to, not
// including, to, compared byte by byte.
func (c *Container) labelUsed(ctx context.Context, file ID, from, to string) (bool, error) {
	return c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM versions WHERE node_id = ?1 AND version >= ?2 AND version < ?3) "+
		"OR EXISTS (SELECT 1 FROM tombstones WHERE node_id = ?1 AND version >= ?2 AND version < ?3)", file[:], from, to)
}

func nullIfEmpty(s string) any {
	if s == "" {
		return nil
	}
	return s
}
