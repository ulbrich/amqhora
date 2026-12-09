package amqhora

import (
	"archive/zip"
	"bytes"
	"compress/flate"
	"compress/zlib"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	gohash "hash"
	"hash/crc32"
	"io"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

// Archive is a format of Export and Import.
type Archive int

const (
	// ArchiveFolder is a folder of the file system.
	ArchiveFolder Archive = iota
	// ArchiveZIP is a ZIP file: stored or deflated entries, UTF-8 names,
	// without ZIP64. Export sets the UTF-8 flag. On import a name without
	// the flag is UTF-8 if it is valid, else Latin-1; a name with the flag
	// that is not valid UTF-8 is damage.
	ArchiveZIP
	// ArchiveSQLar is an SQLite Archive (sqlar), as "sqlite3 -A" reads and
	// writes it.
	ArchiveSQLar
)

func (a Archive) String() string {
	switch a {
	case ArchiveFolder:
		return "folder"
	case ArchiveZIP:
		return "zip"
	case ArchiveSQLar:
		return "sqlar"
	}
	return fmt.Sprintf("Archive(%d)", int(a))
}

// ErrDamagedArchive is wrapped by the errors of Import for an archive that is
// damaged or not supported: an entry that inflates to more or less than it
// declares, a ZIP file this package cannot read (encrypted or ZIP64 entries,
// a name with the UTF-8 flag that is not UTF-8), an SQLite Archive whose sqlar
// is not a table or holds values of the wrong type.
var ErrDamagedArchive = errors.New("amqhora: damaged or unsupported archive")

// ErrUnportableName is wrapped by the error of Export to a folder when a name
// is not a portable file name, or two names in one folder differ only in case.
var ErrUnportableName = errors.New("amqhora: not a portable file name")

// ErrTooLargeForZIP is wrapped by the error of Export to a ZIP file that
// would need ZIP64, which this package does not write: 65,535 entries or
// more, an entry of 4 GiB or more, or a file that grows beyond 4 GiB. Entry
// count and sizes are checked before anything is written.
var ErrTooLargeForZIP = errors.New("amqhora: the export is too large for a ZIP file without ZIP64")

// The Unix modes "sqlite3 -A" writes for directories and files.
const sqlarDirectory, sqlarFile = 0o40755, 0o100644

// exportItem is one entry of an export, a folder before what is inside it: a
// folder if content is nil.
type exportItem struct {
	id       ID
	path     string // "/" between the parts
	modified time.Time
	size     int64 // of the content
	content  func() ([]byte, error)
}

// importItem is one entry of an import: a folder if open is nil, else a file
// of size bytes that open reads, each time it is called.
type importItem struct {
	path string
	size int64
	open func() (io.ReadCloser, error)
}

func mustNotExist(path string) error {
	if _, err := os.Lstat(path); err == nil {
		return &fs.PathError{Op: "export", Path: path, Err: fs.ErrExist}
	} else if !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}

// ---------------------------------------------------------------------------
// Clean copies

// ExportCleanCopy writes a copy of the container to path without what should
// not travel with a shared file (README R11): the trash, soft-deleted
// versions, tombstones, unused content, container signatures and, unless
// history, every version but the current one of each file. The copy gets a new
// container ID from the ID source: it was never shared, so it has nothing to
// merge with. Deleted content is overwritten and the copy is vacuumed, so its
// free pages hold nothing. Sealed values stay sealed with the same keys.
//
// It returns an error matching fs.ErrExist if path exists, without taking an
// ID. The copy is built under a temporary name next to path, which holds an
// empty file meanwhile, and renamed into place at the end. On failure nothing
// is left behind.
func (c *Container) ExportCleanCopy(ctx context.Context, path string, history bool) (err error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	placeholder, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o666) // the name is ours from now on
	if err != nil {
		return err
	}
	if err := placeholder.Close(); err != nil {
		os.Remove(path)
		return err
	}
	var suffix [8]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		os.Remove(path)
		return err
	}
	temporary := path + "." + hex.EncodeToString(suffix[:]) + ".tmp"
	var cleanCopy *Container
	defer func() {
		if err != nil {
			if cleanCopy != nil {
				cleanCopy.Close()
			}
			removeDatabaseFiles(temporary)
			os.Remove(path)
		}
	}()
	if _, err := c.conn.ExecContext(ctx, "VACUUM INTO ?", temporary); err != nil {
		return err
	}
	// foreign_keys and secure_delete are on, as for every container
	if cleanCopy, err = connect(ctx, temporary, openOptions{clock: c.clock, ids: c.ids, random: c.random,
		argonMemory: c.argonMemory, argonPasses: c.argonPasses}); err != nil {
		return err
	}
	if err := cleanCopy.transaction(ctx, true, func() error { return cleanCopy.clean(ctx, history) }); err != nil {
		return err
	}
	if _, err := cleanCopy.conn.ExecContext(ctx, "VACUUM"); err != nil {
		return err
	}
	closing := cleanCopy
	cleanCopy = nil
	if err := closing.Close(); err != nil {
		return err
	}
	return os.Rename(temporary, path)
}

// clean removes from a copy what a clean copy leaves out and gives it a new
// container ID; the caller runs the transaction.
func (c *Container) clean(ctx context.Context, history bool) error {
	db := c.conn
	// the trash goes as a whole, also what was protected inside it
	protected, err := c.selectIDs(ctx, "SELECT id FROM nodes WHERE is_deletable = 0")
	if err != nil {
		return err
	}
	if _, err := db.ExecContext(ctx, "UPDATE nodes SET is_deletable = 1 WHERE is_deletable = 0"); err != nil {
		return err
	}
	if _, err := db.ExecContext(ctx, "DELETE FROM nodes WHERE deleted_at IS NOT NULL"); err != nil {
		return err
	}
	for _, id := range protected {
		if _, err := db.ExecContext(ctx, "UPDATE nodes SET is_deletable = 0 WHERE id = ?", id[:]); err != nil {
			return err
		}
	}
	files, err := c.selectIDs(ctx, "SELECT id FROM nodes WHERE type = 'file'")
	if err != nil {
		return err
	}
	for _, file := range files {
		gone, err := c.selectIDs(ctx, "SELECT v.id FROM versions v JOIN nodes n ON n.id = v.node_id "+
			"WHERE v.node_id = ? AND (v.deleted_at IS NOT NULL OR (? AND v.id IS NOT n.head_version_id))",
			file[:], !history)
		if err != nil {
			return err
		}
		if err := c.removeVersions(ctx, file, gone); err != nil {
			return err
		}
	}
	for _, q := range []string{
		"DELETE FROM signatures WHERE scope = 'container'",
		"DELETE FROM tombstones",
		"DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)",
	} {
		if _, err := db.ExecContext(ctx, q); err != nil {
			return err
		}
	}
	_, err = db.ExecContext(ctx, "UPDATE meta SET value = ? WHERE key = 'container_id'", c.ids.NextID().String())
	return err
}

// ---------------------------------------------------------------------------
// Export

// Export writes the current content of everything in the folder from (RootID
// for all) to path: a folder with files and subfolders, a ZIP file or an
// SQLite Archive. A file without content becomes an empty file; times are
// those of the current versions. Sealed names and content need the key
// (ErrLocked). It returns the number of files written.
//
// from and what is exported must not be in the trash: ErrInTrash if from is,
// and what is inside a folder in the trash is left out.
//
// It returns an error matching fs.ErrExist if path exists. For a folder it
// returns one matching ErrUnportableName, before anything is written, if a
// name is not a portable file name (one of \ : * ? " < > |, a dot or space at
// the end, a name Windows reserves such as CON or nul.txt) or two names in
// one folder differ only in case. For a ZIP file it returns one matching
// ErrTooLargeForZIP if the export would need ZIP64. The folder is filled under
// a temporary name
// next to path and renamed at the end; ZIP and SQLite Archive files are
// created only if path does not exist. On failure nothing is left at path,
// and nothing that was there before is touched.
func (c *Container) Export(ctx context.Context, path string, format Archive, from ID) (files int, err error) {
	err = c.view(ctx, func() error {
		folder, err := c.existing(ctx, from)
		if err != nil {
			return err
		}
		if folder.IsFile() {
			return fail(CodeNotAFolder, "node %s is a file", folder.ID)
		}
		if t, err := c.inTrash(ctx, folder.ID); err != nil || t {
			return or(err, fail(CodeInTrash, "node %s is in the trash", folder.ID))
		}
		items, err := c.exportItems(ctx, folder.ID, "")
		if err != nil {
			return err
		}
		if err := mustNotExist(path); err != nil {
			return err
		}
		switch format {
		case ArchiveFolder:
			err = exportFolder(path, items)
		case ArchiveZIP:
			err = exportZIP(path, items)
		case ArchiveSQLar:
			err = exportSQLar(ctx, path, items)
		default:
			err = fmt.Errorf("amqhora: unknown archive format %d", int(format))
		}
		if err != nil {
			return err
		}
		for _, item := range items {
			if item.content != nil {
				files++
			}
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return files, nil
}

// exportItems returns what Export writes of folder, a folder before what is
// inside it, in the order of Children.
func (c *Container) exportItems(ctx context.Context, folder ID, prefix string) ([]exportItem, error) {
	children, err := c.sortedChildren(ctx, folder, " AND deleted_at IS NULL")
	if err != nil {
		return nil, err
	}
	var items []exportItem
	for _, n := range children {
		if n.NameSealed && c.key == nil {
			return nil, fail(CodeLocked, "a name is sealed")
		}
		item := exportItem{id: n.ID, path: prefix + n.Name, modified: n.UpdatedAt}
		if n.Head != nil {
			v, err := c.version(ctx, *n.Head)
			if err != nil {
				return nil, err
			}
			item.modified, item.size = v.CreatedAt, v.Size
			item.content = func() ([]byte, error) { return c.readBlob(ctx, v) }
		} else if n.IsFile() {
			item.content = func() ([]byte, error) { return []byte{}, nil }
		}
		items = append(items, item)
		if !n.IsFile() {
			below, err := c.exportItems(ctx, n.ID, prefix+n.Name+"/")
			if err != nil {
				return nil, err
			}
			items = append(items, below...)
		}
	}
	return items, nil
}

var (
	// names Windows reserves, also with an extension: "CON", "nul.txt"
	reservedName = regexp.MustCompile(`(?i)^(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(\..*)?$`)
	unportable   = regexp.MustCompile(`[\\:*?"<>|]`)
)

// exportFolder writes items to a new folder at path: built in a temporary
// folder next to it first, then renamed. Only the temporary folder is ever
// deleted, and it always is.
func exportFolder(path string, items []exportItem) (err error) {
	seen := map[string]bool{}
	for _, item := range items {
		name := item.path[strings.LastIndex(item.path, "/")+1:]
		if unportable.MatchString(name) || strings.HasSuffix(name, ".") || strings.HasSuffix(name, " ") ||
			reservedName.MatchString(name) {
			return &fs.PathError{Op: "export", Path: path,
				Err: fmt.Errorf("%w: the name of node %s", ErrUnportableName, item.id)}
		}
		// the parent's path is checked already, so a clash is between siblings
		lower := strings.ToLower(item.path)
		if seen[lower] {
			return &fs.PathError{Op: "export", Path: path,
				Err: fmt.Errorf("%w: the name of node %s differs from another only in case", ErrUnportableName, item.id)}
		}
		seen[lower] = true
	}
	// MkdirTemp makes a private folder (0700); the export is built in a folder
	// made as usual inside it, so it gets the usual permissions
	temporary, err := os.MkdirTemp(filepath.Dir(path), ".amqhora-export-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(temporary)
	out := filepath.Join(temporary, "out")
	if err := os.Mkdir(out, 0o777); err != nil {
		return err
	}
	for _, item := range items {
		target := filepath.Join(out, filepath.FromSlash(item.path))
		// a file system that folds case or normalises names otherwise
		if _, err := os.Lstat(target); err == nil {
			return &fs.PathError{Op: "export", Path: path,
				Err: fmt.Errorf("%w: the name of node %s clashes with another in the file system", ErrUnportableName, item.id)}
		}
		if item.content == nil {
			if err := os.Mkdir(target, 0o777); err != nil {
				return err
			}
			continue
		}
		if err := writeNewFile(target, item); err != nil {
			return err
		}
	}
	if err := mustNotExist(path); err != nil {
		return err
	}
	return os.Rename(out, path)
}

func writeNewFile(target string, item exportItem) error {
	content, err := item.content()
	if err != nil {
		return err
	}
	f, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	_, err = f.Write(content)
	if err == nil {
		err = f.Sync()
	}
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	return os.Chtimes(target, time.Time{}, item.modified)
}

// exportZIP writes a new ZIP file; on failure it removes it. It fails with
// ErrTooLargeForZIP where archive/zip would write ZIP64.
func exportZIP(path string, items []exportItem) (err error) {
	// archive/zip writes ZIP64 from uint16max records and uint32max bytes
	if len(items) >= zipMaxEntries {
		return fmt.Errorf("%w: %d entries", ErrTooLargeForZIP, len(items))
	}
	directory := int64(0) // the size of the central directory
	for _, item := range items {
		if item.size >= zipMaxSize {
			return fmt.Errorf("%w: node %s has %d bytes", ErrTooLargeForZIP, item.id, item.size)
		}
		directory += 46 + int64(len(item.path)) + 1 + int64(len(timestampExtra(item.modified)))
	}
	if directory >= zipMaxSize {
		return fmt.Errorf("%w: the directory is too large", ErrTooLargeForZIP)
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o666) // fails if the file exists
	if err != nil {
		return err
	}
	defer func() {
		err = errors.Join(err, f.Close())
		if err != nil {
			os.Remove(path)
		}
	}()
	out := &countingWriter{w: f}
	w := zip.NewWriter(out)
	for _, item := range items {
		// the offset of every entry, and of the directory, fits in 32 bits
		if out.n >= zipMaxSize {
			return fmt.Errorf("%w: the file grows beyond 4 GiB", ErrTooLargeForZIP)
		}
		if err := addZIPEntry(w, item); err != nil {
			return err
		}
		if err := w.Flush(); err != nil {
			return err
		}
	}
	if out.n >= zipMaxSize {
		return fmt.Errorf("%w: the file grows beyond 4 GiB", ErrTooLargeForZIP)
	}
	if err := w.Close(); err != nil {
		return err
	}
	return f.Sync()
}

// countingWriter counts the bytes written through it.
type countingWriter struct {
	w io.Writer
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	return n, err
}

// addZIPEntry adds a file, deflated when that makes it smaller, or a
// directory.
func addZIPEntry(w *zip.Writer, item exportItem) error {
	// CreateRaw leaves the times to us: MS-DOS time in UTC and the extended
	// timestamp with the Unix time, as CreateHeader writes them
	h := &zip.FileHeader{Name: item.path, Method: zip.Store, Extra: timestampExtra(item.modified)}
	h.ModifiedDate, h.ModifiedTime = dosTime(item.modified)
	var data []byte
	if item.content == nil {
		h.Name += "/"
		h.SetMode(fs.ModeDir | 0o755)
	} else {
		h.SetMode(0o644)
		content, err := item.content()
		if err != nil {
			return err
		}
		h.CRC32 = crc32.ChecksumIEEE(content)
		h.UncompressedSize64 = uint64(len(content))
		data = content
		if len(content) > 0 {
			var buf bytes.Buffer
			fw, err := flate.NewWriter(&buf, flate.DefaultCompression)
			if err != nil {
				return err
			}
			if _, err := fw.Write(content); err != nil {
				return err
			}
			if err := fw.Close(); err != nil {
				return err
			}
			if buf.Len() < len(content) {
				h.Method, data = zip.Deflate, buf.Bytes()
			}
		}
		h.CompressedSize64 = uint64(len(data))
	}
	out, err := w.CreateRaw(h)
	if err != nil {
		return err
	}
	_, err = out.Write(data)
	return err
}

// dosTime returns the MS-DOS date and time of t in UTC; MS-DOS cannot hold
// times before 1980.
func dosTime(t time.Time) (date, clock uint16) {
	u := t.UTC()
	if u.Year() < 1980 {
		return 1<<5 | 1, 0
	}
	return uint16((u.Year()-1980)<<9 | int(u.Month())<<5 | u.Day()),
		uint16(u.Hour()<<11 | u.Minute()<<5 | u.Second()/2)
}

// timestampExtra is the "extended timestamp" extra field (0x5455) with the
// Unix time.
func timestampExtra(t time.Time) []byte {
	b := []byte{0x55, 0x54, 5, 0, 1, 0, 0, 0, 0}
	binary.LittleEndian.PutUint32(b[5:], uint32(t.Unix()))
	return b
}

// exportSQLar writes a new SQLite Archive; on failure it removes it.
func exportSQLar(ctx context.Context, path string, items []exportItem) (err error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			removeDatabaseFiles(path)
		}
	}()
	if err := f.Close(); err != nil {
		return err
	}
	db, conn, err := openSQLite(ctx, path, "rw")
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, conn.Close(), db.Close()) }()
	if _, err := conn.ExecContext(ctx, "CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)"); err != nil {
		return err
	}
	tx, err := conn.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	insert, err := tx.PrepareContext(ctx, "INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, ?, ?, ?, ?)")
	if err != nil {
		return err
	}
	defer insert.Close()
	for _, item := range items {
		mode, size, data := sqlarDirectory, 0, []byte(nil)
		if item.content != nil {
			content, err := item.content()
			if err != nil {
				return err
			}
			mode, size, data = sqlarFile, len(content), content
			// stored as is when compressing does not make it smaller
			if len(content) > 0 {
				var buf bytes.Buffer
				zw := zlib.NewWriter(&buf)
				if _, err := zw.Write(content); err != nil {
					return err
				}
				if err := zw.Close(); err != nil {
					return err
				}
				if buf.Len() < len(content) {
					data = buf.Bytes()
				}
			}
		}
		if _, err := insert.ExecContext(ctx, item.path, mode, item.modified.Unix(), size, data); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// ---------------------------------------------------------------------------
// Import

// ImportOption configures Import.
type ImportOption func(*importOptions)

type importOptions struct {
	sealed      bool
	mediaTypeOf func(path string) string
}

// ImportSealed seals the names and content of everything Import creates; it
// needs the container unlocked.
func ImportSealed() ImportOption { return func(o *importOptions) { o.sealed = true } }

// WithMediaTypeOf sets the media type of each imported file from its path
// inside the archive ("/" between the parts); without it every file is
// "application/octet-stream". The result is used as it is: an empty or
// otherwise invalid media type fails the import with ErrInvalidMediaType.
// Import calls f for every file before it takes the container's lock and
// starts its transaction, so f may call the container but sees it as it was
// before the import.
func WithMediaTypeOf(f func(path string) string) ImportOption {
	return func(o *importOptions) { o.mediaTypeOf = f }
}

// Import imports a folder of the file system, a ZIP file or an SQLite Archive
// into the folder into (RootID for the root), in one transaction: all of it or
// nothing. Folders that exist already are reused; a file whose name is taken
// fails with ErrNameTaken, a name that breaks the rules (README 2.2) with
// ErrInvalidName. Every file gets one version with its content. Symbolic links
// are skipped. It returns the number of files.
//
// Archives are untrusted: content is read, inflated and stored one piece at a
// time, so a large entry never has to fit in memory. A damaged archive, an
// entry that inflates to more or less than it declares, and an SQLite Archive
// whose sqlar is not a table or holds values of the wrong type give an error
// matching ErrDamagedArchive.
func (c *Container) Import(ctx context.Context, path string, format Archive, into ID, opts ...ImportOption) (files int, err error) {
	var o importOptions
	for _, opt := range opts {
		opt(&o)
	}
	var items []importItem
	closeSource := func() error { return nil }
	switch format {
	case ArchiveFolder:
		items, err = folderSource(path)
	case ArchiveZIP:
		items, closeSource, err = zipSource(path)
	case ArchiveSQLar:
		items, closeSource, err = sqlarSource(ctx, path)
	default:
		err = fmt.Errorf("amqhora: unknown archive format %d", int(format))
	}
	if err != nil {
		return 0, err
	}
	defer func() { err = errors.Join(err, closeSource()) }()
	// before the lock: the callback may call the container
	mediaTypes := make([]string, len(items))
	for i, item := range items {
		if item.open == nil {
			continue
		}
		mediaTypes[i] = "application/octet-stream"
		if o.mediaTypeOf != nil {
			mediaTypes[i] = o.mediaTypeOf(item.path)
		}
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	err = c.transaction(ctx, true, func() error {
		top, err := c.existing(ctx, into)
		if err != nil {
			return err
		}
		if top.IsFile() {
			return fail(CodeNotAFolder, "node %s is a file", top.ID)
		}
		folders := map[string]ID{"": top.ID}
		var folderAt func(parts []string) (ID, error)
		folderAt = func(parts []string) (ID, error) {
			key := strings.Join(parts, "/")
			if known, ok := folders[key]; ok {
				return known, nil
			}
			parent, err := folderAt(parts[:len(parts)-1])
			if err != nil {
				return ID{}, err
			}
			name := parts[len(parts)-1]
			existing, err := c.selectIDs(ctx, "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'folder' "+
				"AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)", parent[:], name, c.nameMac(name))
			if err != nil {
				return ID{}, err
			}
			var id ID
			if len(existing) > 0 {
				id = existing[0]
			} else if id, err = c.insertNewIn(ctx, c.createBody(ctx, KindFolder, parent, name, o.sealed)); err != nil {
				return ID{}, err
			}
			folders[key] = id
			return id, nil
		}
		for i, item := range items {
			parts := strings.Split(item.path, "/")
			if item.open == nil {
				if _, err := folderAt(parts); err != nil {
					return err
				}
				continue
			}
			parent, err := folderAt(parts[:len(parts)-1])
			if err != nil {
				return err
			}
			file, err := c.insertNewIn(ctx, c.createBody(ctx, KindFile, parent, parts[len(parts)-1], o.sealed))
			if err != nil {
				return err
			}
			if err := c.writeItem(ctx, file, item, mediaTypes[i], o.sealed); err != nil {
				return err
			}
			files++
		}
		return nil
	})
	if err != nil {
		return 0, err
	}
	return files, nil
}

var errEntryChanged = fmt.Errorf("%w: content changed or is not as long as declared", ErrDamagedArchive)

// writeItem is Write for an item's content, inside the caller's transaction.
// Content larger than a chunk is read twice: once for the hash, once to store
// it chunk by chunk. The second pass hashes again and fails with
// errEntryChanged unless it read what the first hashed, which rolls back
// what it stored.
func (c *Container) writeItem(ctx context.Context, file ID, item importItem, mediaType string, sealed bool) error {
	note := versionNote{sealed: sealed}
	chunkSize := c.info.ChunkSize
	var hash func() ([]byte, error)
	var chunks func(emit func([]byte) error) error
	if item.size <= int64(chunkSize) {
		var content []byte
		if err := eachPiece(item, chunkSize, func(piece []byte) error {
			content = append(content, piece...)
			return nil
		}); err != nil {
			return err
		}
		if content == nil {
			content = []byte{}
		}
		hash, chunks = c.contentSource(content, sha256.Sum256(content), note)
	} else {
		// the hash of the pieces that pass to emit
		hashed := func(emit func([]byte) error) ([]byte, error) {
			var hashing gohash.Hash
			if sealed {
				hashing = hmac.New(sha256.New, c.key.content)
			} else {
				hashing = sha256.New()
			}
			if err := eachPiece(item, chunkSize, func(piece []byte) error {
				hashing.Write(piece)
				return emit(piece)
			}); err != nil {
				return nil, err
			}
			return hashing.Sum(nil), nil
		}
		var first []byte
		hash = func() (h []byte, err error) {
			first, err = hashed(func([]byte) error { return nil })
			return first, err
		}
		chunks = func(emit func([]byte) error) error {
			second, err := hashed(emit)
			if err == nil && !hmac.Equal(second, first) {
				err = errEntryChanged
			}
			return err
		}
	}
	_, err := c.insertNewIn(ctx, c.writeBody(ctx, file, item.size, mediaType, note, hash, chunks))
	return err
}

// eachPiece reads an item's content in pieces of size bytes (the last may be
// shorter) and fails once it is longer, or at the end shorter, than declared.
func eachPiece(item importItem, size int, f func([]byte) error) (err error) {
	r, err := item.open()
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, r.Close()) }()
	buf := make([]byte, min(int64(size), item.size+1))
	if len(buf) == 0 {
		buf = make([]byte, 1)
	}
	var total int64
	for eof := false; !eof; {
		var n int
		if n, eof, err = fill(r, buf); err != nil {
			return err
		}
		total += int64(n)
		if total > item.size {
			return errEntryChanged
		}
		if n > 0 {
			if err := f(buf[:n]); err != nil {
				return err
			}
		}
	}
	if total != item.size {
		return errEntryChanged
	}
	return nil
}

// fill reads from r until buf is full or r ends (eof), so that pieces have
// the full size except the last. io.ReadFull would take an
// io.ErrUnexpectedEOF from r for the end.
func fill(r io.Reader, buf []byte) (n int, eof bool, err error) {
	for n < len(buf) && !eof {
		m, err := r.Read(buf[n:])
		n += m
		if errors.Is(err, io.EOF) {
			eof = true
		} else if err != nil {
			return n, eof, err
		}
	}
	return n, eof, nil
}

// folderSource returns the entries of a folder of the file system, without
// following links; files are read when they are imported.
func folderSource(root string) ([]importItem, error) {
	info, err := os.Stat(root)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, &fs.PathError{Op: "import", Path: root, Err: errors.New("not a folder")}
	}
	// the root itself may be a link
	base, err := filepath.EvalSymlinks(root)
	if err != nil {
		return nil, err
	}
	var items []importItem
	err = filepath.WalkDir(base, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if p == base {
			return nil
		}
		rel, err := filepath.Rel(base, p)
		if err != nil {
			return err
		}
		item := importItem{path: filepath.ToSlash(rel)}
		switch {
		case d.IsDir():
		case d.Type().IsRegular():
			info, err := d.Info()
			if err != nil {
				return err
			}
			item.size = info.Size()
			item.open = func() (io.ReadCloser, error) { return os.Open(p) }
		default: // links and special files
			return nil
		}
		items = append(items, item)
		return nil
	})
	return items, err
}

// ZIP without ZIP64: what the 16-bit and 32-bit fields of a ZIP file hold.
// A field at its maximum means "see ZIP64".
const (
	zipMaxEntries = 0xffff
	zipMaxSize    = 0xffffffff
	zipUTF8Flag   = 0x800
)

// usesZIP64 reports whether an entry needs ZIP64: a size field at its maximum
// or a ZIP64 extra field (which also holds an offset beyond 4 GiB).
func usesZIP64(f *zip.File) bool {
	if f.CompressedSize == zipMaxSize || f.UncompressedSize == zipMaxSize {
		return true
	}
	return hasZIP64Extra(f.Extra)
}

// hasZIP64Extra reports whether an extra field holds a ZIP64 record (tag
// 0x0001).
func hasZIP64Extra(extra []byte) bool {
	for len(extra) >= 4 {
		tag, size := binary.LittleEndian.Uint16(extra), int(binary.LittleEndian.Uint16(extra[2:]))
		if tag == 0x0001 {
			return true
		}
		extra = extra[min(4+size, len(extra)):]
	}
	return false
}

// damaged marks the errors of an archive's content as ErrDamagedArchive.
type damaged struct{ io.ReadCloser }

func (d damaged) Read(p []byte) (int, error) {
	n, err := d.ReadCloser.Read(p)
	if err != nil && !errors.Is(err, io.EOF) {
		err = fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	return n, err
}

// zipSource returns the entries of a ZIP file. Content is checked against its
// size and CRC-32 while it is read.
// checkZIPLayout allows one layout only, as Dart's reader does, so that every
// reader sees the same entries: the end record (the last one in the file) has
// a comment that reaches the end of the file, the directory ends where the end
// record starts, and the first entry starts the file. archive/zip would
// otherwise shift every offset when data is put in front of the archive.
func checkZIPLayout(file io.ReaderAt, size int64) error {
	damaged := func(what string) error { return fmt.Errorf("%w: %s", ErrDamagedArchive, what) }
	tailLength := min(size, 22+0xffff)
	tail := make([]byte, tailLength)
	if _, err := file.ReadAt(tail, size-tailLength); err != nil && err != io.EOF {
		return err
	}
	end := -1
	for i := len(tail) - 22; i >= 0; i-- {
		if binary.LittleEndian.Uint32(tail[i:]) == 0x06054b50 {
			end = i
			break
		}
	}
	if end < 0 {
		return damaged("not a ZIP file")
	}
	count := int(binary.LittleEndian.Uint16(tail[end+10:]))
	dirSize := int64(binary.LittleEndian.Uint32(tail[end+12:]))
	dirStart := int64(binary.LittleEndian.Uint32(tail[end+16:]))
	comment := int(binary.LittleEndian.Uint16(tail[end+20:]))
	if end+22+comment != len(tail) {
		return damaged("damaged ZIP end record")
	}
	if dirStart+dirSize != size-tailLength+int64(end) {
		return damaged("the ZIP directory is out of range")
	}
	dir := make([]byte, dirSize)
	if _, err := file.ReadAt(dir, dirStart); err != nil {
		return damaged("the ZIP directory is out of range")
	}
	first, at := dirStart, 0
	for i := 0; i < count; i++ {
		if at+46 > len(dir) || binary.LittleEndian.Uint32(dir[at:]) != 0x02014b50 {
			return damaged("damaged ZIP directory")
		}
		first = min(first, int64(binary.LittleEndian.Uint32(dir[at+42:])))
		at += 46 + int(binary.LittleEndian.Uint16(dir[at+28:])) + int(binary.LittleEndian.Uint16(dir[at+30:])) +
			int(binary.LittleEndian.Uint16(dir[at+32:]))
	}
	if at > len(dir) {
		return damaged("damaged ZIP directory")
	}
	if count > 0 && first != 0 {
		return damaged("the ZIP file has data before its first entry")
	}
	return nil
}

func zipSource(path string) ([]importItem, func() error, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	info, err := file.Stat()
	if err != nil {
		file.Close()
		return nil, nil, err
	}
	if err := checkZIPLayout(file, info.Size()); err != nil {
		file.Close()
		return nil, nil, err
	}
	at := &readRecorder{ReaderAt: file}
	r, err := zip.NewReader(at, info.Size())
	// names like "../x" are refused when they are created, as INVALID_NAME
	if err != nil && !(errors.Is(err, zip.ErrInsecurePath) && r != nil) {
		file.Close()
		return nil, nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	if len(r.File) > zipMaxEntries {
		file.Close()
		return nil, nil, fmt.Errorf("%w: ZIP64 is not supported", ErrDamagedArchive)
	}
	var items []importItem
	for _, f := range r.File {
		if f.Flags&1 != 0 {
			file.Close()
			return nil, nil, fmt.Errorf("%w: encrypted ZIP entries are not supported", ErrDamagedArchive)
		}
		if usesZIP64(f) {
			file.Close()
			return nil, nil, fmt.Errorf("%w: ZIP64 is not supported", ErrDamagedArchive)
		}
		name := f.Name
		if !utf8.ValidString(name) {
			if f.Flags&zipUTF8Flag != 0 {
				file.Close()
				return nil, nil, fmt.Errorf("%w: a ZIP entry name is not valid UTF-8 despite its flag", ErrDamagedArchive)
			}
			// without the flag: UTF-8 if it is valid (many tools omit the
			// flag), else Latin-1
			runes := make([]rune, len(name))
			for i := 0; i < len(name); i++ {
				runes[i] = rune(name[i])
			}
			name = string(runes)
		}
		if strings.HasSuffix(name, "/") {
			items = append(items, importItem{path: strings.TrimSuffix(name, "/")})
			continue
		}
		// what the entry declares is checked before anything is read
		if f.Method != zip.Store && f.Method != zip.Deflate {
			file.Close()
			return nil, nil, fmt.Errorf("%w: ZIP compression method %d is not supported", ErrDamagedArchive, f.Method)
		}
		if f.UncompressedSize64 > 1<<62 {
			file.Close()
			return nil, nil, fmt.Errorf("%w: the ZIP entry %q is too large", ErrDamagedArchive, name)
		}
		items = append(items, importItem{path: name, size: int64(f.UncompressedSize64),
			open: func() (io.ReadCloser, error) {
				if err := checkLocalHeader(at, f); err != nil {
					return nil, err
				}
				rc, err := f.Open()
				if err != nil {
					return nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
				}
				return damaged{rc}, nil
			}})
	}
	return items, file.Close, nil
}

// readRecorder remembers the offset of the last read.
type readRecorder struct {
	io.ReaderAt
	last int64
}

func (r *readRecorder) ReadAt(p []byte, off int64) (int, error) {
	r.last = off
	return r.ReaderAt.ReadAt(p, off)
}

// checkLocalHeader refuses an entry whose local header has a ZIP64 extra
// field, which archive/zip reads past: its central directory record may lack
// it. archive/zip does not export where the local header is, but DataOffset
// reads it there, in its last read. Import opens one entry at a time, so no
// other read comes in between.
func checkLocalHeader(at *readRecorder, f *zip.File) error {
	at.last = -1
	data, err := f.DataOffset()
	header := at.last
	if err != nil {
		return fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	var fixed [30]byte
	if header < 0 {
		return fmt.Errorf("%w: the local header of a ZIP entry was not found", ErrDamagedArchive)
	}
	if _, err := at.ReaderAt.ReadAt(fixed[:], header); err != nil {
		return fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	nameLength, extraLength := int64(binary.LittleEndian.Uint16(fixed[26:])), int64(binary.LittleEndian.Uint16(fixed[28:]))
	if binary.LittleEndian.Uint32(fixed[:]) != 0x04034b50 || header+30+nameLength+extraLength != data {
		return fmt.Errorf("%w: the local header of a ZIP entry was not found", ErrDamagedArchive)
	}
	extra := make([]byte, extraLength)
	if _, err := at.ReaderAt.ReadAt(extra, header+30+nameLength); err != nil {
		return fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	if hasZIP64Extra(extra) {
		return fmt.Errorf("%w: ZIP64 is not supported", ErrDamagedArchive)
	}
	return nil
}

// sqlarSource returns the directories and regular files of an SQLite Archive,
// opened read-only and without trusting its schema; the content of one row is
// read at a time, inflated piece by piece.
func sqlarSource(ctx context.Context, path string) (items []importItem, closer func() error, err error) {
	if _, err := os.Stat(path); err != nil {
		return nil, nil, err
	}
	db, conn, err := openSQLite(ctx, path, "ro")
	if err != nil {
		return nil, nil, err
	}
	closeArchive := func() error { return errors.Join(conn.Close(), db.Close()) }
	defer func() {
		if err != nil {
			closeArchive()
			if !errors.Is(err, ErrDamagedArchive) {
				err = fmt.Errorf("%w: not an SQLite Archive: %w", ErrDamagedArchive, err)
			}
		}
	}()
	if _, err := conn.ExecContext(ctx, "PRAGMA trusted_schema = OFF"); err != nil {
		return nil, nil, err
	}
	var kind string
	if err := conn.QueryRowContext(ctx, "SELECT type FROM sqlite_schema WHERE name = 'sqlar' COLLATE NOCASE").
		Scan(&kind); err != nil || kind != "table" {
		return nil, nil, fmt.Errorf("%w: not an SQLite Archive: no table sqlar", ErrDamagedArchive)
	}
	rows, err := conn.QueryContext(ctx, "SELECT name, mode, mtime, sz, typeof(data) FROM sqlar ORDER BY name")
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var name, mode, mtime, size any
		var dataType string
		if err := rows.Scan(&name, &mode, &mtime, &size, &dataType); err != nil {
			return nil, nil, err
		}
		item, ok, err := sqlarItem(ctx, conn, name, mode, mtime, size, dataType)
		if err != nil {
			return nil, nil, err
		}
		if ok {
			items = append(items, item)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, nil, err
	}
	return items, closeArchive, nil
}

// sqlarItem is one row of sqlar as an item, not ok for a link; an error for a
// value of the wrong type.
func sqlarItem(ctx context.Context, conn *sql.Conn, rawName, rawMode, rawMtime, rawSize any, dataType string) (importItem, bool, error) {
	name, okName := rawName.(string)
	mode, okMode := rawMode.(int64)
	mtime, okMtime := rawMtime.(int64)
	size, okSize := rawSize.(int64)
	if !okName || !okMode || !okMtime || !okSize || size < 0 {
		return importItem{}, false, fmt.Errorf("%w: an SQLite Archive row has a value of the wrong type", ErrDamagedArchive)
	}
	if dataType != "blob" && dataType != "null" {
		return importItem{}, false, fmt.Errorf("%w: the archive entry %q is not a BLOB", ErrDamagedArchive, name)
	}
	// the range of times the Dart implementation can hold: ±8.64e15 ms
	if mtime > 8640000000000 || mtime < -8640000000000 {
		return importItem{}, false, fmt.Errorf("%w: the archive entry %q has an invalid time", ErrDamagedArchive, name)
	}
	switch mode & 0xf000 {
	case 0x4000:
		return importItem{path: name}, true, nil
	case 0x8000:
	default:
		return importItem{}, false, nil
	}
	return importItem{path: name, size: size, open: func() (io.ReadCloser, error) {
		var data any
		if err := conn.QueryRowContext(ctx, "SELECT data FROM sqlar WHERE name = ?", name).Scan(&data); err != nil {
			return nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
		}
		stored, ok := data.([]byte)
		if !ok && data != nil {
			return nil, fmt.Errorf("%w: the archive entry %q is not a BLOB", ErrDamagedArchive, name)
		}
		// zlib-compressed unless it is as long as the file
		if int64(len(stored)) == size {
			return io.NopCloser(bytes.NewReader(stored)), nil
		}
		zr, err := zlib.NewReader(bytes.NewReader(stored))
		if err != nil {
			return nil, fmt.Errorf("%w: the archive entry %q is damaged: %w", ErrDamagedArchive, name, err)
		}
		return damaged{zr}, nil
	}}, true, nil
}

// openSQLite opens a plain SQLite database (not a container) on one
// connection; mode is "rw" or "ro".
func openSQLite(ctx context.Context, path, mode string) (*sql.DB, *sql.Conn, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, nil, err
	}
	u, err := url.Parse(fileURI(abs))
	if err != nil {
		return nil, nil, err
	}
	u.RawQuery = "mode=" + mode
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		return nil, nil, err
	}
	db.SetMaxOpenConns(1)
	conn, err := db.Conn(ctx)
	if err != nil {
		db.Close()
		return nil, nil, err
	}
	return db, conn, nil
}

// removeDatabaseFiles removes an SQLite file and its journals.
func removeDatabaseFiles(path string) {
	for _, f := range []string{path, path + "-journal", path + "-wal", path + "-shm"} {
		os.Remove(f)
	}
}
