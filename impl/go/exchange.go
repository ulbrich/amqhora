package amqhora

import (
	"archive/zip"
	"bufio"
	"bytes"
	"cmp"
	"compress/flate"
	"compress/zlib"
	"context"
	"crypto/rand"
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
	"slices"
	"strings"
	"syscall"
	"time"
	"unicode"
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
// a name with the UTF-8 flag that is not UTF-8), a readable file that is not
// an SQLite database, an SQLite Archive whose sqlar is not a table or holds
// values of the wrong type.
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
	// chunks calls f with each piece of the content, in order, then checks
	// the content; nil for a folder
	chunks func(f func([]byte) error) error
}

// content returns the whole content of a file.
func (item exportItem) content() ([]byte, error) {
	var out []byte
	err := item.chunks(func(b []byte) error {
		out = append(out, b...)
		return nil
	})
	if out == nil {
		out = []byte{}
	}
	return out, err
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

// CleanCopy writes a copy of the container to path without what should
// not travel with a shared file (SPECIFICATION R11): the trash, soft-deleted
// versions, tombstones, unused content, container signatures and, unless
// history, every version but the current one of each file, and every derived
// cache_ table such as the search index. The copy gets a new
// container ID from the ID source: it was never shared, so it has nothing to
// merge with. Deleted content is overwritten and the copy is vacuumed, so its
// free pages hold nothing. Sealed values stay sealed with the same keys.
//
// It returns an error matching fs.ErrExist if path exists, without taking an
// ID. The copy is built under a temporary name next to path, which holds an
// empty file meanwhile, and renamed into place at the end. On failure nothing
// is left behind.
func (g Maintenance) CleanCopy(ctx context.Context, path string, history bool) (err error) {
	c := g.c
	unlock, err := c.lock(ctx)
	if err != nil {
		return
	}
	defer unlock()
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
	cleanCopy.conn.forget()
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
	if err := c.dropDerivedTables(ctx); err != nil {
		return err
	}
	_, err = db.ExecContext(ctx, "UPDATE meta SET value = ? WHERE key = 'container_id'", c.ids.NextID().String())
	return err
}

// dropDerivedTables drops every cache_ table, the search index included:
// derived data may hold text of what a clean copy leaves out (rule R11).
// Virtual tables go first, with their shadow tables.
func (c *Container) dropDerivedTables(ctx context.Context) error {
	defer c.conn.forget()
	for {
		var name string
		err := c.conn.QueryRowContext(ctx, "SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE 'cache\\_%' ESCAPE '\\' "+
			"ORDER BY sql NOT LIKE 'CREATE VIRTUAL%', name LIMIT 1").Scan(&name)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "DROP TABLE \""+strings.ReplaceAll(name, "\"", "\"\"")+"\""); err != nil {
			return err
		}
	}
}

// ---------------------------------------------------------------------------
// Export

// Export writes the current content of everything in the folder from (RootID
// for all) to path: a folder with files and subfolders, a ZIP file or an
// SQLite Archive. A file without content becomes an empty file; times are
// those of the current versions. Sealed names and content need the key
// (ErrLocked). It returns the number of files written. A name that is not
// valid (SPECIFICATION 2.2) or a node more than 255 levels below the root, which only
// a damaged file can hold, is ErrCorrupt, and nothing is written.
//
// from and what is exported must not be in the trash: ErrInTrash if from is,
// and what is inside a folder in the trash is left out.
//
// It returns an error matching fs.ErrExist if path exists. For a folder it
// returns one matching ErrUnportableName, before anything is written, if a
// name is not a portable file name (one of \ : * ? " < > |, a dot or space at
// the end, a name Windows reserves such as CON or nul.txt) or two names in
// one folder differ only in case (compared after the Unicode simple lowercase
// mapping of each code point). Every file and folder is created exclusively,
// so a clash the file system sees and this rule misses fails too. For a ZIP
// file it returns one matching ErrTooLargeForZIP if the export would need
// ZIP64 or has a path longer than 65,535 bytes. The folder is filled under
// a temporary name
// next to path and renamed at the end; ZIP and SQLite Archive files are
// created only if path does not exist. On failure nothing is left at path,
// and nothing that was there before is touched.
func (c *Container) Export(ctx context.Context, path string, format Archive, from ID) (files int, err error) {
	written := false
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
		items, err := c.exportItems(ctx, folder.ID)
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
			err = invalidArgument("unknown archive format %d", int(format))
		}
		if err != nil {
			return err
		}
		written = true
		for _, item := range items {
			if item.chunks != nil {
				files++
			}
		}
		return nil
	})
	if err != nil {
		if written {
			// the read transaction failed to end: path is what this call
			// made, as it did not exist before
			_ = os.RemoveAll(path)
		}
		return 0, err
	}
	return files, nil
}

// exportItems returns what Export writes of folder, a folder before what is
// inside it, in the order of Children. It walks with a stack of its own, not
// by recursion. A node more than maxDepth levels below the root, which only a
// damaged file can hold, is ErrCorrupt: that bounds every path, so a tree of
// any depth costs neither the stack nor memory that grows with the square of
// its depth.
func (c *Container) exportItems(ctx context.Context, folder ID) ([]exportItem, error) {
	top, err := c.depth(ctx, folder)
	if err != nil {
		return nil, err
	}
	if top > maxDepth {
		return nil, fail(CodeCorrupt, "node %s is more than %d levels deep", folder, maxDepth)
	}
	children, err := c.sortedChildren(ctx, folder, " AND deleted_at IS NULL")
	if err != nil {
		return nil, err
	}
	if len(children) > 0 && top+1 > maxDepth {
		return nil, fail(CodeCorrupt, "node %s is more than %d levels deep", children[0].ID, maxDepth)
	}
	// per folder on the way down: its path and the children still to go; the
	// children of the last folder are len(stack) levels below folder
	type level struct {
		prefix   string
		children []Node
	}
	stack := []level{{"", children}}
	var items []exportItem
	for len(stack) > 0 {
		last := &stack[len(stack)-1]
		if len(last.children) == 0 {
			stack = stack[:len(stack)-1]
			continue
		}
		n := last.children[0]
		last.children = last.children[1:]
		if n.NameSealed && c.key == nil {
			return nil, fail(CodeLocked, "a name is sealed")
		}
		// names are checked when they are read; this keeps an export inside
		// its target even if one slipped through
		if !ValidName(n.Name) {
			return nil, fail(CodeCorrupt, "node %s has an invalid name", n.ID)
		}
		item := exportItem{id: n.ID, path: last.prefix + n.Name, modified: n.UpdatedAt}
		if n.Head != nil {
			v, err := c.version(ctx, *n.Head)
			if err != nil {
				return nil, err
			}
			item.modified, item.size = v.CreatedAt, v.Size
			item.chunks = func(f func([]byte) error) error { return c.eachChunk(ctx, v, f) }
		} else if n.IsFile() {
			item.chunks = func(func([]byte) error) error { return nil }
		}
		items = append(items, item)
		if !n.IsFile() {
			below, err := c.sortedChildren(ctx, n.ID, " AND deleted_at IS NULL")
			if err != nil {
				return nil, err
			}
			// n is top+len(stack) levels below the root
			if len(below) > 0 && top+len(stack)+1 > maxDepth {
				return nil, fail(CodeCorrupt, "node %s is more than %d levels deep", below[0].ID, maxDepth)
			}
			stack = append(stack, level{item.path + "/", below})
		}
	}
	return items, nil
}

// PortableName reports whether name can be a file name everywhere, as Export
// to a folder requires: none of \ : * ? " < > |, no dot or space at the end,
// not a name Windows reserves such as CON or nul.txt. The rule is the same
// on every platform. Two names in one folder must also differ in
// PortableNameKey.
func PortableName(name string) bool {
	return !unportable.MatchString(name) && !strings.HasSuffix(name, ".") && !strings.HasSuffix(name, " ") &&
		!reservedName.MatchString(name)
}

// PortableNameKey maps every character of name to its simple lowercase
// mapping (UnicodeData.txt, field 13): one character for one, without the
// rule for a final sigma, so U+0130 (İ) becomes i. Two names in one folder
// that map to the same key clash in an export to a folder. Go's Unicode
// tables may be older than the newest standard.
func PortableNameKey(name string) string {
	var b strings.Builder
	b.Grow(len(name))
	for _, r := range name {
		b.WriteRune(unicode.ToLower(r))
	}
	return b.String()
}

var (
	// names Windows reserves, also with an extension: "CON", "nul.txt"; s:
	// the extension may hold any character, a line feed too
	reservedName = regexp.MustCompile(`(?is)^(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(\..*)?$`)
	unportable   = regexp.MustCompile(`[\\:*?"<>|]`)
)

// exportFolder writes items to a new folder at path: built in a temporary
// folder next to it first, then renamed. Only the temporary folder is ever
// deleted, and it always is.
func exportFolder(path string, items []exportItem) (err error) {
	seen := map[string]bool{}
	for _, item := range items {
		name := item.path[strings.LastIndex(item.path, "/")+1:]
		if !PortableName(name) {
			return &fs.PathError{Op: "export", Path: path,
				Err: fmt.Errorf("%w: the name of node %s", ErrUnportableName, item.id)}
		}
		// the parent's path is checked already, so a clash is between siblings
		lower := PortableNameKey(item.path)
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
		local := filepath.FromSlash(item.path)
		if !filepath.IsLocal(local) {
			return fail(CodeCorrupt, "node %s has an invalid name", item.id)
		}
		target := filepath.Join(out, local)
		// a file system that folds case or normalises names otherwise
		if _, err := os.Lstat(target); err == nil {
			return &fs.PathError{Op: "export", Path: path,
				Err: fmt.Errorf("%w: the name of node %s clashes with another in the file system", ErrUnportableName, item.id)}
		}
		if item.chunks == nil {
			if err := os.Mkdir(target, 0o777); err != nil {
				return err
			}
			continue
		}
		if err := writeNewFile(target, item); err != nil {
			return err
		}
	}
	return renameNew(out, path)
}

// renameNew renames the folder from to to, which must not exist: atomically
// where the system can (renameat2 with RENAME_NOREPLACE on Linux, renamex_np
// with RENAME_EXCL on macOS), else checked first, so that an empty folder
// made at to in between would be replaced.
func renameNew(from, to string) error {
	err := renameNoReplace(from, to)
	switch {
	case err == nil:
		return nil
	case errors.Is(err, syscall.EEXIST) || errors.Is(err, syscall.ENOTEMPTY):
		return &fs.PathError{Op: "export", Path: to, Err: fs.ErrExist}
	case errors.Is(err, errors.ErrUnsupported) || errors.Is(err, syscall.ENOSYS) || errors.Is(err, syscall.EINVAL) ||
		errors.Is(err, syscall.ENOTSUP):
		if err := mustNotExist(to); err != nil {
			return err
		}
		return os.Rename(from, to)
	default:
		return &os.LinkError{Op: "rename", Old: from, New: to, Err: err}
	}
}

func writeNewFile(target string, item exportItem) error {
	f, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o666)
	if err != nil {
		return err
	}
	err = item.chunks(func(b []byte) error {
		_, err := f.Write(b)
		return err
	})
	if err == nil {
		err = syncFile(f)
	}
	if err = errors.Join(err, f.Close()); err != nil {
		return err
	}
	return setModTime(target, item.modified)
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
		// a name field has 16 bits; a folder's name ends with "/"
		if name := len(item.path); name > zipMaxNameBytes || item.chunks == nil && name+1 > zipMaxNameBytes {
			return fmt.Errorf("%w: the path of node %s is longer than %d bytes", ErrTooLargeForZIP, item.id, zipMaxNameBytes)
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

// The version fields of every entry: ZIP 2.0 to read it (deflate,
// directories), made by version 3.0 of the format on Unix.
const (
	zipVersionNeeded = 20
	zipVersionMadeBy = 3<<8 | 30
)

// addZIPEntry adds a file, deflated when that makes it smaller, or a
// directory.
func addZIPEntry(w *zip.Writer, item exportItem) error {
	// CreateRaw leaves the times to us: MS-DOS time in UTC and the extended
	// timestamp with the Unix time, as CreateHeader writes them
	// version needed 2.0 and made by Unix, version 3.0 (0x031e), as
	// CreateHeader and the other libraries write them; SetMode keeps the
	// version and sets the Unix part
	h := &zip.FileHeader{Name: item.path, Method: zip.Store, Extra: timestampExtra(item.modified),
		ReaderVersion: zipVersionNeeded, CreatorVersion: zipVersionMadeBy}
	h.ModifiedDate, h.ModifiedTime = dosTime(item.modified)
	if !isASCII(item.path) {
		h.Flags |= zipUTF8Flag
	}
	if item.chunks == nil {
		h.Name += "/"
		h.SetMode(fs.ModeDir | 0o755)
		_, err := w.CreateRaw(h)
		return err
	}
	h.SetMode(0o644)
	// The content is read twice, a chunk at a time: first for its CRC-32
	// and its deflated size, which the local header holds, then to write it.
	// Deflated output up to zipKeptDeflated bytes is kept from the first
	// pass; longer output is made again, the same bytes.
	crc := crc32.NewIEEE()
	size := int64(0)
	kept := &cappedBuffer{max: zipKeptDeflated}
	deflated := &countingWriter{w: kept}
	fw, err := flate.NewWriter(deflated, flate.DefaultCompression)
	if err != nil {
		return err
	}
	if err := item.chunks(func(b []byte) error {
		crc.Write(b)
		size += int64(len(b))
		_, err := fw.Write(b)
		return err
	}); err != nil {
		return err
	}
	if err := fw.Close(); err != nil {
		return err
	}
	h.CRC32, h.UncompressedSize64, h.CompressedSize64 = crc.Sum32(), uint64(size), uint64(size)
	// deflated when that makes it smaller
	deflate := size > 0 && deflated.n < size
	if deflate {
		h.Method, h.CompressedSize64 = zip.Deflate, uint64(deflated.n)
	}
	raw, err := w.CreateRaw(h)
	if err != nil {
		return err
	}
	out := &countingWriter{w: raw}
	switch {
	case deflate && !kept.over:
		_, err = out.Write(kept.Bytes())
	case deflate:
		if fw, err = flate.NewWriter(out, flate.DefaultCompression); err != nil {
			return err
		}
		if err = item.chunks(func(b []byte) error { _, err := fw.Write(b); return err }); err == nil {
			err = fw.Close()
		}
	default:
		err = item.chunks(func(b []byte) error { _, err := out.Write(b); return err })
	}
	if err == nil && uint64(out.n) != h.CompressedSize64 {
		err = fmt.Errorf("amqhora: entry %q changed while it was written", item.path)
	}
	return err
}

// zipKeptDeflated is the most deflated output of an entry that is kept in
// memory between the two passes over its content.
const zipKeptDeflated = 1 << 20

// cappedBuffer keeps what is written to it until it would hold more than
// max bytes; then it keeps nothing (over).
type cappedBuffer struct {
	bytes.Buffer
	max  int
	over bool
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	if !b.over && b.Len()+len(p) > b.max {
		b.over = true
		b.Buffer = bytes.Buffer{}
	}
	if b.over {
		return len(p), nil
	}
	return b.Buffer.Write(p)
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

// dosTime returns the MS-DOS date and time of t in UTC. MS-DOS holds the
// years 1980 to 2107 only, so earlier times are its first moment and later
// ones its last.
func dosTime(t time.Time) (date, clock uint16) {
	u := t.UTC()
	if u.Year() < 1980 {
		return 1<<5 | 1, 0
	}
	if u.Year() > 2107 {
		return 127<<9 | 12<<5 | 31, 23<<11 | 59<<5 | 29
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
		if item.chunks != nil {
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
	sealed         bool
	updateExisting bool
	sealing        Sealing
	comment        string
	author         string
	mediaTypeOf    func(path string) string
}

// ImportSealed seals the names of the folders and files Import creates and
// the content, comment and author of every version it writes; it needs the
// container unlocked. It takes precedence over ImportWithSealing.
func ImportSealed() ImportOption { return func(o *importOptions) { o.sealed = true } }

// ImportUpdatingExisting lets a file entry whose name a file in its folder
// holds (one not in the trash) give that file a new version instead of
// failing with ErrNameTaken: exactly what Write does with the import's
// sealing, comment, author and media type, with its checks (ErrNotWritable,
// ErrLocked for a sealed current version without the key, …) and pruning
// per the file's keep_copies. A file entry whose name a folder holds, and a
// folder entry whose name a file holds, still fail with ErrNameTaken. The
// updated file keeps its name as it is stored.
func ImportUpdatingExisting() ImportOption { return func(o *importOptions) { o.updateExisting = true } }

// ImportWithSealing sets how the content, comment and author of every
// version Import writes are sealed, as WithSealing does for Write; the
// default is SealingLikeCurrent, which writes a new file's version plain.
// Names stay plain: ImportSealed seals them, and every version, whatever s.
// SealingSealed needs the container unlocked; SealingPlain writes plain also
// over a sealed current version, without the key.
func ImportWithSealing(s Sealing) ImportOption { return func(o *importOptions) { o.sealing = s } }

// ImportWithComment sets the Comment of every version Import writes (at most
// 64 KiB, ErrInvalidText; empty means none), as WithComment does for Write.
func ImportWithComment(s string) ImportOption { return func(o *importOptions) { o.comment = s } }

// ImportWithAuthor sets the CreatedBy of every version Import writes (at
// most 1 KiB, ErrInvalidText; empty means none), as WithAuthor does for
// Write.
func ImportWithAuthor(s string) ImportOption { return func(o *importOptions) { o.author = s } }

// contentSealing is the sealing of every version the import writes.
func (o importOptions) contentSealing() Sealing {
	if o.sealed {
		return SealingSealed
	}
	return o.sealing
}

// WithMediaTypeOf sets the media type of the version each file entry writes
// from its path inside the archive ("/" between the parts), for a new file
// and an updated one alike; without it every version is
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
// nothing. On a container opened with ReadOnly it fails with the driver's
// error (SQLITE_READONLY) before it checks the target or reads the archive.
// Otherwise the target is checked first (ErrNotFound, ErrNotAFolder), then
// what the archive declares of its entries, then the entries are imported in
// order. Folders that exist already are reused; a file whose name is taken
// fails with ErrNameTaken (unless ImportUpdatingExisting lets the entry
// update that file), a name that breaks the rules (SPECIFICATION 2.2) with
// ErrInvalidName. Every file entry writes one version with its content, the
// media type of WithMediaTypeOf, and the comment and author of
// ImportWithComment and ImportWithAuthor, sealed as ImportSealed and
// ImportWithSealing say. Symbolic links are skipped. It returns the number
// of files created or updated.
//
// Archives are untrusted: content is read, inflated and staged one piece at
// a time, so a large entry never has to fit in memory. The archive is read
// before the write transaction, without the container's lock (but for each
// staged piece), so other callers go on meanwhile. A damaged archive, an
// entry that inflates to more or less than it declares, and an SQLite Archive
// that is not an SQLite database, or whose sqlar is not a table or holds
// values of the wrong type, give an error matching ErrDamagedArchive. An
// archive that cannot be read (no permission, a directory) fails with the
// file system's error, a ZIP file and an SQLite Archive alike; a folder to
// import that does not exist fails with an *fs.PathError matching
// fs.ErrNotExist, a path to it that is a file with one wrapping
// syscall.ENOTDIR.
func (c *Container) Import(ctx context.Context, path string, format Archive, into ID, opts ...ImportOption) (files int, err error) {
	if c.readOnly {
		// before the target's checks and before the archive is read
		return 0, c.refuseReadOnly(ctx)
	}
	var o importOptions
	for _, opt := range opts {
		opt(&o)
	}
	var items []importItem
	closeSource := func() error { return nil }
	checkSource := func() error { return nil }
	switch format {
	case ArchiveFolder:
		items, err = folderSource(path)
	case ArchiveZIP:
		items, closeSource, checkSource, err = zipSource(path)
	case ArchiveSQLar:
		items, closeSource, err = sqlarSource(ctx, path)
	default:
		err = invalidArgument("unknown archive format %d", int(format))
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
		mediaTypes[i] = octetStream
		if o.mediaTypeOf != nil {
			mediaTypes[i] = o.mediaTypeOf(item.path)
		}
	}
	// first pass: the target's checks, and the key that sealed content is
	// hashed with
	var key stagingKey
	sealing := o.contentSealing()
	if err = c.view(ctx, func() error {
		if _, err := c.importTarget(ctx, into); err != nil {
			return err
		}
		if c.key != nil && (sealing == SealingSealed || sealing == SealingLikeCurrent && o.updateExisting) {
			key = c.stagingKey(versionNote{sealed: true})
			// like the current version: an update may be sealed, a new
			// file is not, which only the write transaction tells
			key.both = sealing == SealingLikeCurrent
		}
		return nil
	}); err != nil {
		return 0, err
	}
	defer clear(key.mac)
	// the archive is read without the lock: what it declares, then the
	// content of every file into a staging table, up to the first entry
	// that cannot be read
	if err = checkSource(); err != nil {
		return 0, err
	}
	content, err := c.stageImport(ctx, items, key, !o.sealed || key.sealed)
	if err != nil {
		return 0, err
	}
	defer content.drop(ctx)

	err = c.writeTx(ctx, func() error {
		// order: SPECIFICATION 3.3, import; each entry then checks and
		// writes as CreateFolder, CreateFile and Write do. The archive's
		// own checks passed above.
		top, err := c.importTarget(ctx, into) // NOT_FOUND, NOT_A_FOLDER
		if err != nil {
			return err
		}
		note := versionNote{comment: o.comment, createdBy: o.author, sealing: sealing}
		// CreateFolder and CreateFile inside this transaction
		create := func(kind Kind, parent ID, name string) (ID, error) {
			id, now := c.ids.NextID(), c.now()
			p, err := c.checkCreate(ctx, id, kind, parent, name, o.sealed, now)
			if err != nil {
				return ID{}, err
			}
			return id, c.applyCreate(ctx, p)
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
			} else if id, err = create(KindFolder, parent, name); err != nil {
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
			name := parts[len(parts)-1]
			var file ID
			found := false
			if o.updateExisting {
				if file, found, err = c.importedFile(ctx, parent, name, o.sealed); err != nil {
					return err
				}
			}
			if !found {
				if file, err = create(KindFile, parent, name); err != nil {
					return err
				}
			}
			if err := c.writeItem(ctx, file, content.entries[i], mediaTypes[i], note); err != nil {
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

// importTarget checks the folder Import imports into. Order: SPECIFICATION
// 3.3, import.
func (c *Container) importTarget(ctx context.Context, into ID) (Node, error) {
	top, err := c.existing(ctx, into) // NOT_FOUND
	if err != nil {
		return Node{}, err
	}
	return top, ensure(!top.IsFile(), CodeNotAFolder, "node %s is a file", top.ID)
}

// importedFile looks up the file a file entry named name in parent updates
// with ImportUpdatingExisting: one not soft-deleted. It first runs the
// checks of CreateFile before its name check, without those of the new ID,
// as an update draws none: comparing a plain name with a sealed one needs
// the key. Order: SPECIFICATION 2.13, the checks of an import.
func (c *Container) importedFile(ctx context.Context, parent ID, name string, sealed bool) (ID, bool, error) {
	if err := checkName(name); err != nil { // INVALID_NAME
		return ID{}, false, err
	}
	folder, err := c.existing(ctx, parent) // NOT_FOUND
	if err != nil {
		return ID{}, false, err
	}
	if err := ensure(!folder.IsFile(), CodeNotAFolder, "node %s is a file", parent); err != nil {
		return ID{}, false, err
	}
	if err := refuse(CodeInTrash, "the parent is in the trash")(c.inTrash(ctx, parent)); err != nil {
		return ID{}, false, err
	}
	// no node is the root's sibling: nothing in parent is excepted
	if err := c.keyForName(ctx, sealed, parent, sealed, RootID); err != nil { // NOT_ENCRYPTED, LOCKED
		return ID{}, false, err
	}
	found, err := c.selectIDs(ctx, "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'file' "+
		"AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)", parent[:], name, c.nameMac(name))
	if err != nil || len(found) == 0 {
		return ID{}, false, err
	}
	return found[0], true, nil
}

// importContent is the content of an import's files, staged before its
// write transaction: by the index of the item, the staged content or the
// error reading it gave. Items after the first that failed are not read:
// the import fails at that one or before.
type importContent struct {
	table   *stagingTable
	entries []stagedItem
}

// stagedItem is one file's staged content (nil if not read: sealed while the
// container was locked) or the error reading it gave; small is true if the
// archive declares at most a chunk, which Import read before the checks of
// its Write, rather than as their last.
type stagedItem struct {
	st    *staged
	err   error
	small bool
}

func (ic *importContent) drop(ctx context.Context) {
	if ic.table != nil {
		ic.table.drop(ctx)
	}
}

// stageImport reads the content of every file of items into a staging table,
// without the lock (but for each statement), until an item fails. Sealed
// content is hashed with key. Unless read, nothing is read: sealed content
// while the container is locked, as the import then fails before it needs
// the content.
func (c *Container) stageImport(ctx context.Context, items []importItem, key stagingKey, read bool) (*importContent, error) {
	ic := &importContent{entries: make([]stagedItem, len(items))}
	done := false
	defer func() {
		// also if an entry's reader panics
		if !done {
			ic.drop(ctx)
		}
	}()
	for i, item := range items {
		if item.open == nil {
			continue
		}
		e := &ic.entries[i]
		e.small = item.size <= int64(c.info.ChunkSize)
		if !read {
			continue
		}
		if ic.table == nil {
			t, err := c.newStagingTable(ctx)
			if err != nil {
				return nil, err
			}
			ic.table = t
		}
		e.st, e.err = ic.table.stage(ctx, i, key, func(f func([]byte) error) error {
			return eachPiece(item, c.info.ChunkSize, f)
		})
		if e.err != nil {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			break
		}
	}
	done = true
	return ic, nil
}

// beforeImportRead, if set, runs before Import reads an entry's content; for
// tests.
var beforeImportRead func()

var errEntryChanged = fmt.Errorf("%w: content changed or is not as long as declared", ErrDamagedArchive)

// writeItem is Write of file, new or updated, with an item's staged content
// and note, inside the caller's transaction. An error reading it comes where
// Import read the content in its transaction: before the checks of the
// Write for content of at most a chunk, as their last (the hash) for larger
// content.
func (c *Container) writeItem(ctx context.Context, file ID, item stagedItem, mediaType string, note versionNote) error {
	if item.err != nil && item.small {
		return item.err
	}
	var src contentSource
	switch {
	case item.err != nil:
		src.hash = func(bool) ([]byte, error) { return nil, item.err }
	case item.st == nil: // sealed, not read: the container was locked
		src.hash = func(bool) ([]byte, error) { return nil, fail(CodeLocked, "the data key changed") }
	default:
		src = item.st.source(ctx)
	}
	vid, now := c.ids.NextID(), c.now()
	p, err := c.checkWrite(ctx, vid, file, nil, &mediaType, note, &src, now)
	if err != nil {
		return err
	}
	return c.applyWrite(ctx, p)
}

// eachPiece reads an item's content in pieces of size bytes (the last may be
// shorter) and fails once it is longer, or at the end shorter, than declared.
func eachPiece(item importItem, size int, f func([]byte) error) (err error) {
	if beforeImportRead != nil {
		beforeImportRead()
	}
	r, err := item.open()
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, r.Close()) }()
	// one byte more than declared shows content that is too long; the size
	// is untrusted and may be near the largest int64
	length := int64(size)
	if item.size < length {
		length = max(item.size, 0) + 1
	}
	buf := make([]byte, length)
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
		// the error of opening it as a folder, as other languages report it
		return nil, &fs.PathError{Op: "open", Path: root, Err: syscall.ENOTDIR}
	}
	// the root itself may be a link
	base, err := filepath.EvalSymlinks(root)
	if err != nil {
		return nil, err
	}
	baseInfo, err := os.Lstat(base)
	if err != nil {
		return nil, err
	}
	// the folders listed, by path, to open each file through them
	folders := map[string]*listedFolder{base: {path: base, info: baseInfo}}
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
		parent := folders[filepath.Dir(p)]
		switch {
		case d.IsDir():
			info, err := d.Info()
			if err != nil {
				return err
			}
			folders[p] = &listedFolder{parent: parent, path: p, info: info}
		case d.Type().IsRegular():
			info, err := d.Info()
			if err != nil {
				return err
			}
			item.size = info.Size()
			item.open = func() (io.ReadCloser, error) { return openListedIn(parent, p, info) }
		default: // links and special files
			return nil
		}
		items = append(items, item)
		return nil
	})
	return items, err
}

// listedFolder is a folder that a folder import listed: the root (parent nil)
// or a folder in it.
type listedFolder struct {
	parent *listedFolder
	path   string
	info   fs.FileInfo
}

// ZIP without ZIP64: what the 16-bit and 32-bit fields of a ZIP file hold.
// A field at its maximum means "see ZIP64".
const (
	zipMaxEntries = 0xffff
	// the longest name: its length has 16 bits
	zipMaxNameBytes = 0xffff
	zipMaxSize      = 0xffffffff
	zipUTF8Flag     = 0x800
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

// wholeStream reads a deflate (or zlib) stream from src, an io.ByteReader
// so that the decompressor reads no byte past the stream's end (SPECIFICATION
// 2.13): a stream that ends early fails (io.ErrUnexpectedEOF), and one
// followed by more data fails at its end.
type wholeStream struct {
	io.ReadCloser
	src io.ByteReader
}

var errDataAfterStream = fmt.Errorf("%w: data after the end of a compressed stream", ErrDamagedArchive)

func (w *wholeStream) Read(p []byte) (int, error) {
	n, err := w.ReadCloser.Read(p)
	if errors.Is(err, io.EOF) {
		if _, more := w.src.ReadByte(); !errors.Is(more, io.EOF) {
			return n, errDataAfterStream
		}
	}
	return n, err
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

// checkZIPLayout allows one layout only, as Dart's reader does, so that every
// reader sees the same entries: the end record (the last one in the file) has
// a comment that reaches the end of the file, the directory ends where the end
// record starts, and the first entry starts the file. archive/zip would
// otherwise shift every offset when data is put in front of the archive.
func checkZIPLayout(file io.ReaderAt, size int64) (directory int64, records []zipRecord, err error) {
	damaged := func(what string) (int64, []zipRecord, error) {
		return 0, nil, fmt.Errorf("%w: %s", ErrDamagedArchive, what)
	}
	tailLength := min(size, 22+0xffff)
	tail := make([]byte, tailLength)
	if _, err := file.ReadAt(tail, size-tailLength); err != nil && err != io.EOF {
		return 0, nil, err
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
		nameLength := int(binary.LittleEndian.Uint16(dir[at+28:]))
		next := at + 46 + nameLength + int(binary.LittleEndian.Uint16(dir[at+30:])) +
			int(binary.LittleEndian.Uint16(dir[at+32:]))
		if next > len(dir) {
			return damaged("damaged ZIP directory")
		}
		r := zipRecord{
			flags:      binary.LittleEndian.Uint16(dir[at+8:]),
			name:       dir[at+46 : at+46+nameLength],
			method:     binary.LittleEndian.Uint16(dir[at+10:]),
			crc:        binary.LittleEndian.Uint32(dir[at+16:]),
			compressed: int64(binary.LittleEndian.Uint32(dir[at+20:])),
			size:       int64(binary.LittleEndian.Uint32(dir[at+24:])),
			offset:     int64(binary.LittleEndian.Uint32(dir[at+42:])),
		}
		r.isDir = nameLength > 0 && dir[at+46+nameLength-1] == '/'
		// a folder holds no data, and no reader may see a method it lacks
		if r.isDir && (r.method != zip.Store && r.method != zip.Deflate || r.compressed != 0 || r.size != 0) {
			return damaged("a ZIP folder entry has data")
		}
		first = min(first, r.offset)
		records = append(records, r)
		at = next
	}
	// the directory holds exactly the entries the end record counts: a
	// reader that goes by the directory would see other entries
	if at != len(dir) {
		return damaged("the ZIP directory holds more than its entries")
	}
	if count > 0 && first != 0 {
		return damaged("the ZIP file has data before its first entry")
	}
	return dirStart, records, nil
}

// zipRecord is what a central directory record declares of an entry.
type zipRecord struct {
	isDir                    bool
	flags, method            uint16
	name                     []byte
	crc                      uint32
	compressed, size, offset int64
}

// checkZIPEntries checks what the directory declares of each entry, before an
// import writes anything and after it checked its target: a stored entry as
// long as its content, data inside the file and before the directory, a
// CRC-32 of 0 only for empty content (no other CRC-32 is 0 so rarely), a
// local header where the directory says that repeats it (zipLocalEnd), and no
// entry (its local header, data and data descriptor) reaching into the next
// one, also not two entries with one local header. Every error matches
// ErrDamagedArchive.
func checkZIPEntries(file io.ReaderAt, directory int64, records []zipRecord) error {
	damaged := func(what string) error { return fmt.Errorf("%w: %s", ErrDamagedArchive, what) }
	for _, r := range records {
		if r.isDir {
			continue
		}
		if r.method == zip.Store && r.compressed != r.size {
			return damaged("a stored ZIP entry is not as long as its content")
		}
		if r.offset+30+r.compressed > directory {
			return damaged("a ZIP entry is out of range")
		}
		if r.crc == 0 && r.size > 0 {
			return damaged("a ZIP entry has no CRC-32")
		}
	}
	order := slices.Clone(records)
	slices.SortStableFunc(order, func(a, b zipRecord) int { return cmp.Compare(a.offset, b.offset) })
	for k, r := range order {
		next := directory
		if k+1 < len(order) {
			next = order[k+1].offset
		}
		end, err := zipLocalEnd(file, r, next)
		if err != nil {
			return err
		}
		if end > next {
			return damaged("a ZIP entry overlaps another")
		}
	}
	return nil
}

// zipSameFlags are the flags a local header must repeat: encrypted, data
// descriptor, UTF-8.
const zipSameFlags = 1 | 8 | zipUTF8Flag

// zipLocalEnd returns where an entry ends: its local header, data and data
// descriptor. The local header must repeat what the directory says (name,
// method, the flags of zipSameFlags and, without a data descriptor, CRC-32
// and sizes), and so must the data descriptor, with or without its
// signature. It reads no further than limit.
func zipLocalEnd(file io.ReaderAt, r zipRecord, limit int64) (int64, error) {
	differs := fmt.Errorf("%w: the local header of a ZIP entry differs from the directory", ErrDamagedArchive)
	var h [30]byte
	if _, err := file.ReadAt(h[:], r.offset); err != nil || binary.LittleEndian.Uint32(h[:]) != 0x04034b50 {
		return 0, fmt.Errorf("%w: the local header of a ZIP entry was not found", ErrDamagedArchive)
	}
	le16 := func(at int) uint16 { return binary.LittleEndian.Uint16(h[at:]) }
	le32 := func(at int) int64 { return int64(binary.LittleEndian.Uint32(h[at:])) }
	flags, nameLength := le16(6), int(le16(26))
	if flags&zipSameFlags != r.flags&zipSameFlags || le16(8) != r.method || nameLength != len(r.name) {
		return 0, differs
	}
	name := make([]byte, nameLength)
	if _, err := file.ReadAt(name, r.offset+30); err != nil || !bytes.Equal(name, r.name) {
		return 0, differs
	}
	end := r.offset + 30 + int64(nameLength) + int64(le16(28)) + r.compressed
	if flags&8 == 0 {
		if uint32(le32(14)) != r.crc || le32(18) != r.compressed || le32(22) != r.size {
			return 0, differs
		}
		return end, nil
	}
	// the descriptor, with or without its signature, repeats the directory
	if end >= limit {
		return 0, differs
	}
	d := make([]byte, min(16, limit-end))
	if n, err := file.ReadAt(d, end); err != nil && n < len(d) {
		return 0, differs
	}
	repeats := func(at int) bool {
		return len(d) >= at+12 && binary.LittleEndian.Uint32(d[at:]) == r.crc &&
			int64(binary.LittleEndian.Uint32(d[at+4:])) == r.compressed && int64(binary.LittleEndian.Uint32(d[at+8:])) == r.size
	}
	if len(d) >= 16 && binary.LittleEndian.Uint32(d) == 0x08074b50 && repeats(4) {
		return end + 16, nil
	}
	if repeats(0) {
		return end + 12, nil
	}
	return 0, differs
}

// zipSource returns the entries of a ZIP file and the check of what its
// directory declares (checkZIPEntries), which Import runs after it checked
// its target. Content is checked against its size and CRC-32 while it is
// read.
func zipSource(path string) ([]importItem, func() error, func() error, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, nil, nil, err
	}
	info, err := file.Stat()
	if err != nil {
		file.Close()
		return nil, nil, nil, err
	}
	directory, records, err := checkZIPLayout(file, info.Size())
	if err != nil {
		file.Close()
		return nil, nil, nil, err
	}
	at := &readRecorder{ReaderAt: file}
	r, err := zip.NewReader(at, info.Size())
	// names like "../x" are refused when they are created, as INVALID_NAME
	if err != nil && !(errors.Is(err, zip.ErrInsecurePath) && r != nil) {
		file.Close()
		return nil, nil, nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	if len(r.File) > zipMaxEntries {
		file.Close()
		return nil, nil, nil, fmt.Errorf("%w: ZIP64 is not supported", ErrDamagedArchive)
	}
	var items []importItem
	for _, f := range r.File {
		if f.Flags&1 != 0 {
			file.Close()
			return nil, nil, nil, fmt.Errorf("%w: encrypted ZIP entries are not supported", ErrDamagedArchive)
		}
		if usesZIP64(f) {
			file.Close()
			return nil, nil, nil, fmt.Errorf("%w: ZIP64 is not supported", ErrDamagedArchive)
		}
		name := f.Name
		if !utf8.ValidString(name) {
			if f.Flags&zipUTF8Flag != 0 {
				file.Close()
				return nil, nil, nil, fmt.Errorf("%w: a ZIP entry name is not valid UTF-8 despite its flag", ErrDamagedArchive)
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
			return nil, nil, nil, fmt.Errorf("%w: ZIP compression method %d is not supported", ErrDamagedArchive, f.Method)
		}
		if f.UncompressedSize64 > 1<<62 {
			file.Close()
			return nil, nil, nil, fmt.Errorf("%w: the ZIP entry %q is too large", ErrDamagedArchive, name)
		}
		items = append(items, importItem{path: name, size: int64(f.UncompressedSize64),
			open: func() (io.ReadCloser, error) { return openZIPEntry(at, f, directory) }})
	}
	return items, file.Close, func() error { return checkZIPEntries(file, directory, records) }, nil
}

// openZIPEntry reads an entry's content as its central directory record
// declares it: its compressed size, size and CRC-32, also with the
// data-descriptor flag (whose descriptor is not read) and a CRC-32 of 0. The
// data must end before the directory.
func openZIPEntry(at *readRecorder, f *zip.File, directory int64) (io.ReadCloser, error) {
	data, err := checkLocalHeader(at, f)
	if err != nil {
		return nil, err
	}
	if int64(f.CompressedSize64) > directory-data {
		return nil, fmt.Errorf("%w: the ZIP entry %q is out of range", ErrDamagedArchive, f.Name)
	}
	raw, err := f.OpenRaw()
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	inner := io.NopCloser(raw)
	if f.Method == zip.Deflate {
		src := bufio.NewReader(raw)
		inner = &wholeStream{ReadCloser: flate.NewReader(src), src: src}
	}
	return &checkedEntry{inner: inner, size: f.UncompressedSize64, crc: f.CRC32, sum: crc32.NewIEEE()}, nil
}

// checkedEntry checks content against its declared size and CRC-32 while it
// is read; every error matches ErrDamagedArchive.
type checkedEntry struct {
	inner      io.ReadCloser
	size, read uint64
	crc        uint32
	sum        gohash.Hash32
}

func (e *checkedEntry) Read(p []byte) (int, error) {
	n, err := e.inner.Read(p)
	e.read += uint64(n)
	e.sum.Write(p[:n])
	switch {
	case e.read > e.size:
		return n, fmt.Errorf("%w: a ZIP entry is longer than it declares", ErrDamagedArchive)
	case errors.Is(err, io.EOF):
		if e.read != e.size || e.sum.Sum32() != e.crc {
			return n, fmt.Errorf("%w: a ZIP entry is damaged", ErrDamagedArchive)
		}
		return n, io.EOF
	case err != nil:
		return n, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	return n, nil
}

func (e *checkedEntry) Close() error { return e.inner.Close() }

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
func checkLocalHeader(at *readRecorder, f *zip.File) (data int64, err error) {
	missing := fmt.Errorf("%w: the local header of a ZIP entry was not found", ErrDamagedArchive)
	at.last = -1
	data, err = f.DataOffset()
	header := at.last
	if err != nil {
		return 0, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	var fixed [30]byte
	if header < 0 {
		return 0, missing
	}
	if _, err := at.ReaderAt.ReadAt(fixed[:], header); err != nil {
		return 0, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	nameLength, extraLength := int64(binary.LittleEndian.Uint16(fixed[26:])), int64(binary.LittleEndian.Uint16(fixed[28:]))
	if binary.LittleEndian.Uint32(fixed[:]) != 0x04034b50 || header+30+nameLength+extraLength != data {
		return 0, missing
	}
	extra := make([]byte, extraLength)
	if _, err := at.ReaderAt.ReadAt(extra, header+30+nameLength); err != nil {
		return 0, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	if hasZIP64Extra(extra) {
		return 0, fmt.Errorf("%w: ZIP64 is not supported", ErrDamagedArchive)
	}
	return data, nil
}

// sqlarSource returns the directories and regular files of an SQLite Archive,
// opened read-only and without trusting its schema; the content of one row is
// read at a time, inflated piece by piece.
func sqlarSource(ctx context.Context, path string) (items []importItem, closer func() error, err error) {
	if err := readable(path); err != nil {
		return nil, nil, err
	}
	db, raw, err := openSQLite(ctx, path, "ro")
	if err != nil {
		return nil, nil, err
	}
	// each file's content is one query: prepare it once
	conn := newDBConn(raw)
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
	rowid, err := sqlarRowid(ctx, raw)
	if err != nil {
		return nil, nil, err
	}
	key := rowid
	if key == "" {
		key = "NULL"
	}
	// in the order of the names' bytes, whatever collation the archive declares: the IDs are drawn in this order
	rows, err := conn.QueryContext(ctx, "SELECT name, mode, mtime, sz, typeof(data), "+key+" FROM sqlar ORDER BY name COLLATE BINARY")
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var name, mode, mtime, size, row any
		var dataType string
		if err := rows.Scan(&name, &mode, &mtime, &size, &dataType, &row); err != nil {
			return nil, nil, err
		}
		item, ok, err := sqlarItem(ctx, conn, name, mode, mtime, size, dataType, sqlarRow(rowid, row))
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

// readable returns the error of opening path and reading its first byte, as
// an import of a ZIP file gets it: an archive that cannot be read (no
// permission, a directory) fails with this I/O error, whatever its format.
// SQLite would report it as its own error, or only at the first query, as it
// reports a file that is not a database (a damaged archive).
func readable(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	if _, err := f.ReadAt(make([]byte, 1), 0); err != nil && err != io.EOF {
		return err
	}
	return nil
}

// sqlarRowid returns a name of the rowid of sqlar that no column of it takes,
// or "" for a table without rowid or with columns of all three names.
func sqlarRowid(ctx context.Context, conn *sql.Conn) (string, error) {
	var withoutRowid bool
	err := conn.QueryRowContext(ctx,
		"SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = 'sqlar' COLLATE NOCASE").Scan(&withoutRowid)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	if withoutRowid {
		return "", nil
	}
	rows, err := conn.QueryContext(ctx, "SELECT name FROM pragma_table_xinfo('sqlar')")
	if err != nil {
		return "", err
	}
	defer rows.Close()
	taken := map[string]bool{}
	for rows.Next() {
		var name any
		if err := rows.Scan(&name); err != nil {
			return "", err
		}
		if s, ok := name.(string); ok {
			taken[strings.ToLower(s)] = true
		}
	}
	if err := rows.Err(); err != nil {
		return "", err
	}
	for _, alias := range []string{"rowid", "_rowid_", "oid"} {
		if !taken[alias] {
			return alias, nil
		}
	}
	return "", nil
}

// sqlarKey is how an item's row of sqlar is found again: by the rowid the
// listing read (column is its name), so that a crafted name column that
// compares without case (COLLATE NOCASE) cannot give one entry another's data;
// or, with column "", by the exact bytes of its name, in a table without rowid.
type sqlarKey struct {
	column string
	rowid  int64
}

// sqlarRow is the key of a row whose rowid column (if any) held value.
func sqlarRow(column string, value any) sqlarKey {
	if k, ok := value.(int64); ok && column != "" {
		return sqlarKey{column: column, rowid: k}
	}
	return sqlarKey{}
}

// sqlarData reads the stored data of one row of sqlar: by rowid, or by the
// exact name, where two rows with that name are a damaged archive.
func sqlarData(ctx context.Context, conn *dbConn, name string, key sqlarKey) (any, error) {
	if key.column != "" {
		var data any
		err := conn.QueryRowContext(ctx, "SELECT data FROM sqlar WHERE "+key.column+" = ?", key.rowid).Scan(&data)
		if err != nil {
			return nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
		}
		return data, nil
	}
	// the exact bytes, whatever collation the column has
	rows, err := conn.QueryContext(ctx, "SELECT data FROM sqlar WHERE name = ? COLLATE BINARY", name)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	defer rows.Close()
	var data any
	found := 0
	for rows.Next() {
		if found++; found > 1 {
			return nil, fmt.Errorf("%w: two archive entries are named %q", ErrDamagedArchive, name)
		}
		if err := rows.Scan(&data); err != nil {
			return nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrDamagedArchive, err)
	}
	if found == 0 {
		return nil, fmt.Errorf("%w: the archive entry %q is not a BLOB", ErrDamagedArchive, name)
	}
	return data, nil
}

// sqlarItem is one row of sqlar as an item, not ok for a link; an error for a
// value of the wrong type.
func sqlarItem(ctx context.Context, conn *dbConn, rawName, rawMode, rawMtime, rawSize any, dataType string,
	key sqlarKey) (importItem, bool, error) {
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
		if r, ok, err := sqlarStream(ctx, conn, name, size, key); ok {
			return r, err
		}
		data, err := sqlarData(ctx, conn, name, key)
		if err != nil {
			return nil, err
		}
		stored, ok := data.([]byte)
		if !ok && data != nil {
			return nil, fmt.Errorf("%w: the archive entry %q is not a BLOB", ErrDamagedArchive, name)
		}
		// zlib-compressed unless it is as long as the file
		if int64(len(stored)) == size {
			return io.NopCloser(bytes.NewReader(stored)), nil
		}
		src := bytes.NewReader(stored) // an io.ByteReader: zlib reads no further than the stream
		zr, err := zlib.NewReader(src)
		if err != nil {
			return nil, fmt.Errorf("%w: the archive entry %q is damaged: %w", ErrDamagedArchive, name, err)
		}
		return damaged{&wholeStream{ReadCloser: zr, src: src}}, nil
	}}, true, nil
}

// sqlarStream opens the data of an archive entry found by rowid for reading
// piece by piece: stored data as it is, zlib data through the inflater with
// the same checks of the stream's end. Not ok when it cannot (a table without
// rowid, a value that is not a BLOB), and the caller reads the data whole.
func sqlarStream(ctx context.Context, conn *dbConn, name string, size int64, key sqlarKey) (io.ReadCloser, bool,
	error) {
	if key.column == "" {
		return nil, false, nil
	}
	blob := openSQLarBlob(conn.Conn, key.rowid)
	if blob == nil {
		return nil, false, nil
	}
	// the open BLOB holds the read transaction: the row's type cannot change
	var dataType string
	err := conn.QueryRowContext(ctx, "SELECT typeof(data) FROM sqlar WHERE "+key.column+" = ?", key.rowid).
		Scan(&dataType)
	if err != nil || dataType != "blob" {
		blob.Close()
		return nil, false, nil
	}
	// zlib-compressed unless it is as long as the file
	if blob.size == size {
		return damaged{blob}, true, nil
	}
	src := bufio.NewReaderSize(blob, sqlarChunk) // an io.ByteReader: zlib reads no further than the stream
	zr, err := zlib.NewReader(src)
	if err != nil {
		blob.Close()
		return nil, true, fmt.Errorf("%w: the archive entry %q is damaged: %w", ErrDamagedArchive, name, err)
	}
	return damaged{&wholeStream{ReadCloser: closeBoth{zr, blob}, src: src}}, true, nil
}

// closeBoth reads from a ReadCloser and closes it and then a second one.
type closeBoth struct {
	io.ReadCloser
	then io.Closer
}

func (c closeBoth) Close() error { return errors.Join(c.ReadCloser.Close(), c.then.Close()) }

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
	u.RawQuery = "mode=" + mode + "&" + defensiveParam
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
