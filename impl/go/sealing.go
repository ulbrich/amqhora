package amqhora

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"errors"
	gohash "hash"
	"slices"
	"unicode/utf8"
)

// Sealing what is already stored, and replacing the data key.

// Seal seals what is plain in a node and everything below it, also in the
// trash: names (never the root's), the content, comment and author of every
// version, and previews. Sealing the root seals the whole container. It needs
// the container unlocked (ErrNotEncrypted, ErrLocked); a signed version
// cannot be sealed (ErrSigned). Plain content no version needs any more is
// deleted at once; secure_delete overwrites it, and Compact gives the space
// back. Every node with something sealed counts a change; no time changes.
func (g Encryption) Seal(ctx context.Context, id ID) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		p, err := c.checkSeal(ctx, id)
		if err != nil {
			return err
		}
		return c.applySeal(ctx, p)
	})
}

// sealPlan is a checked Seal: what is plain below the node, read and
// checked.
type sealPlan struct {
	nodes    []Node // the node and everything below it, by ID
	versions []plainVersion
	blobs    map[string]*checkedBlob // the plain content, by hash
	hashes   [][]byte                // their hashes, in order
	previews map[ID][]Preview        // the previews of nodes with plain ones
}

// plainVersion is a version with plain content, with its comment and author
// (nil: none, or sealed already).
type plainVersion struct {
	id, node           ID
	hash               []byte
	comment, createdBy any
}

// checkSeal runs the checks of Seal and reads what it seals. Order:
// SPECIFICATION 3.3, seal.
func (c *Container) checkSeal(ctx context.Context, id ID) (sealPlan, error) {
	var p sealPlan
	if _, err := c.existing(ctx, id); err != nil { // NOT_FOUND
		return p, err
	}
	if err := c.requireKey(ctx); err != nil { // NOT_ENCRYPTED, LOCKED
		return p, err
	}
	// the order of the random draws (conformance/README.md): nodes,
	// versions and content by ID or hash, previews by node and size
	sub, err := c.subtreeIDs(ctx, id)
	if err != nil {
		return p, err
	}
	slices.SortFunc(sub, cmpID)
	for _, n := range sub {
		err := c.eachRow(ctx, "SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash "+
			"WHERE v.node_id = ? AND b.encryption IS NULL", []any{n[:]}, func(rows *sql.Rows) error {
			var vid, hash []byte
			if err := rows.Scan(&vid, &hash); err != nil {
				return err
			}
			v, err := idFromBytes(vid)
			p.versions = append(p.versions, plainVersion{id: v, node: n, hash: hash})
			return err
		})
		if err != nil {
			return p, err
		}
	}
	slices.SortFunc(p.versions, func(x, y plainVersion) int { return cmpID(x.id, y.id) })
	for _, v := range p.versions {
		if err := refuse(CodeSigned, "version %s is signed", v.id)(c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", v.id[:])); err != nil {
			return p, err
		}
	}
	// the content, then the comments and authors
	p.blobs = map[string]*checkedBlob{}
	for _, v := range p.versions {
		if _, ok := p.blobs[string(v.hash)]; !ok {
			b, err := c.checkBlob(ctx, v.hash, nil, c.key) // CORRUPT, UNSUPPORTED_VERSION
			if err != nil {
				return p, err
			}
			p.blobs[string(v.hash)] = b
			p.hashes = append(p.hashes, v.hash)
		}
	}
	slices.SortFunc(p.hashes, bytes.Compare)
	for i := range p.versions {
		v := &p.versions[i]
		var comment, createdBy any
		if err := c.conn.QueryRowContext(ctx, "SELECT comment, created_by FROM versions WHERE id = ?", v.id[:]).
			Scan(&comment, &createdBy); err != nil {
			return p, err
		}
		if v.comment, err = c.checkColumn("comment", v.id, comment); err != nil { // CORRUPT
			return p, err
		}
		if v.createdBy, err = c.checkColumn("created_by", v.id, createdBy); err != nil { // CORRUPT
			return p, err
		}
	}
	p.previews = map[ID][]Preview{}
	for _, id := range sub {
		n, err := c.existing(ctx, id)
		if err != nil {
			return p, err
		}
		p.nodes = append(p.nodes, n)
		previews, err := c.previewRows(ctx, id)
		if err != nil {
			return p, err
		}
		for _, pv := range previews {
			if !pv.Sealed {
				p.previews[id] = previews
				break
			}
		}
	}
	return p, nil
}

// applySeal seals what a checked Seal read: the comments and authors, the
// names, the content, then the previews. Every node with something sealed
// counts a change.
func (c *Container) applySeal(ctx context.Context, p sealPlan) error {
	type sealedTexts struct{ comment, createdBy any }
	texts := make([]sealedTexts, len(p.versions))
	for i, v := range p.versions {
		var err error
		if texts[i].comment, err = c.sealColumn("comment", v.id, v.comment); err != nil {
			return err
		}
		if texts[i].createdBy, err = c.sealColumn("created_by", v.id, v.createdBy); err != nil {
			return err
		}
	}
	changed := map[ID]bool{}
	for _, n := range p.nodes {
		if n.IsRoot() || n.NameSealed {
			continue
		}
		value, nameMac, err := c.storedName(n.ID, n.Name, true)
		if err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", value, nameMac, n.ID[:]); err != nil {
			return err
		}
		changed[n.ID] = true
	}
	for _, old := range p.hashes {
		if err := c.storeResealed(ctx, p.blobs[string(old)]); err != nil {
			return err
		}
	}
	for i, v := range p.versions {
		if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?",
			p.blobs[string(v.hash)].newHash, texts[i].comment, texts[i].createdBy, v.id[:]); err != nil {
			return err
		}
		changed[v.node] = true
	}
	for _, old := range p.hashes {
		if _, err := c.conn.ExecContext(ctx,
			"DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)", old); err != nil {
			return err
		}
	}
	for _, n := range p.nodes {
		if previews, ok := p.previews[n.ID]; ok {
			if err := c.sealPreviews(ctx, n.ID, previews); err != nil {
				return err
			}
			changed[n.ID] = true
		}
	}
	for id := range changed {
		if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET "+countChange+" WHERE id = ?", id[:]); err != nil {
			return err
		}
	}
	return nil
}

// RekeyWithPassword replaces the data key with a new one, wrapped only with
// password: every other password and key is removed, since it wraps the old
// data key. Everything sealed is sealed again, also the values of SealValue
// in the tables of any app, so whoever had the old data key cannot read what
// is sealed from now on. It returns the ID of the new
// wrapping. The checks are those of AddPassword; then it needs the container
// unlocked (ErrNotEncrypted, ErrLocked), and a signed sealed version cannot be
// sealed again (ErrSigned). The password's key is derived as AddPassword
// derives it, once and without the lock: all checks run in a read
// transaction first (damaged sealed values come out before the derivation),
// then the new data key and the salt are drawn; the write transaction checks
// again.
func (g Encryption) RekeyWithPassword(ctx context.Context, password, label string) (ID, error) {
	c := g.c
	if password == "" || len(password) > MaxPasswordBytes {
		return c.rekey(ctx, nil, nil, label)
	}
	return c.rekey(ctx, []byte(password), nil, label)
}

// RekeyWithKey is RekeyWithPassword with a 256-bit key from the app.
func (g Encryption) RekeyWithKey(ctx context.Context, key []byte, label string) (ID, error) {
	c := g.c
	if len(key) != DataKeySize {
		return c.rekey(ctx, nil, nil, label)
	}
	return c.rekey(ctx, nil, key, label)
}

// signedSealedQuery: is a sealed version signed (ErrSigned for a rekey)?
const signedSealedQuery = "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
	"JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)"

func (c *Container) rekey(ctx context.Context, password, raw []byte, label string) (ID, error) {
	unlock, err := c.lock(ctx)
	if err != nil {
		return ID{}, err
	}
	// the lock is held across the transaction and the key swap, but not
	// while a password's key is derived: no other call sees the new key
	// before the commit, or the old one after it
	defer func() { unlock() }()
	wid, now := c.ids.NextID(), c.now()
	var old, fresh *dataKey
	var pw *passwordKey
	installed := false
	defer func() {
		pw.wipe()
		// an error, also of the commit after the writes, or a panic
		if !installed && fresh != nil {
			fresh.wipe()
		}
	}()
	if password != nil {
		// the first pass: all checks, then the draws up to the salt
		if err := c.transaction(ctx, false, func() error {
			p, err := c.checkRekey(ctx, wid, password, raw, label, now)
			p.wipe()
			if err == nil {
				fresh, err = c.newDataKey()
			}
			return err
		}); err != nil {
			return ID{}, err
		}
		if pw, unlock, err = c.derivePassword(ctx, unlock, password); err != nil {
			return ID{}, err
		}
	}
	err = c.transaction(ctx, true, func() error {
		old = c.key // after the transaction dropped a stale one
		p, err := c.checkRekey(ctx, wid, password, raw, label, now)
		defer p.wipe()
		if err != nil {
			return err
		}
		if fresh == nil { // the first draw of the writes
			if fresh, err = c.newDataKey(); err != nil {
				return err
			}
		}
		return c.applyRekey(ctx, p, fresh, pw)
	})
	if err != nil {
		return ID{}, err
	}
	c.key, installed = fresh, true
	old.wipe()
	return wid, nil
}

// rekeyPlan is a checked rekey: everything sealed, opened with the old key.
type rekeyPlan struct {
	wid      ID
	raw      []byte
	label    string
	now      int64
	old      *dataKey
	blobs    []*checkedBlob
	names    []openedValue
	texts    []openedValue
	previews []openedValue
	values   []storedValue // in the apps' tables
}

// wipe clears the opened plaintexts once they are sealed again.
func (p rekeyPlan) wipe() {
	for _, vs := range [][]openedValue{p.names, p.texts, p.previews} {
		for _, v := range vs {
			clear(v.plain)
		}
	}
}

// openedValue is a sealed value opened: the row it belongs to, where it is
// sealed for (sealContext) and what it holds.
type openedValue struct {
	row    []byte // nodes.id, versions.id or previews.node_id
	column string // versions: comment or created_by
	maxPx  int    // previews
	place  []byte
	plain  []byte
}

// checkRekeyStart runs the checks of a rekey that read no content: the new
// ID's, the secret's and the key's, and that no sealed version is signed.
func (c *Container) checkRekeyStart(ctx context.Context, wid ID, password, raw []byte, label string) error {
	if err := c.checkNewID(ctx, wid); err != nil { // ID_TAKEN, HARD_DELETED
		return err
	}
	if err := checkSecret(password, raw, label); err != nil { // INVALID_KEY, INVALID_TEXT
		return err
	}
	if err := c.requireKey(ctx); err != nil { // NOT_ENCRYPTED, LOCKED
		return err
	}
	return refuse(CodeSigned, "a sealed version is signed")(c.flag(ctx, signedSealedQuery))
}

// checkRekey runs the checks of RekeyWithPassword and RekeyWithKey and
// opens everything sealed with the old key. Every sealed blob is checked
// first, as in the other implementations, so that a file with several
// faults fails with the same error everywhere. Order: SPECIFICATION 3.3,
// rekey.
func (c *Container) checkRekey(ctx context.Context, wid ID, password, raw []byte, label string, now int64) (rekeyPlan, error) {
	p := rekeyPlan{wid: wid, raw: raw, label: label, now: now, old: c.key}
	if err := c.checkRekeyStart(ctx, wid, password, raw, label); err != nil {
		return p, err
	}
	var err error
	if p.blobs, err = c.checkSealedBlobs(ctx, p.old); err != nil { // CORRUPT, UNSUPPORTED_VERSION
		return p, err
	}
	if p.names, err = c.openNames(ctx, p.old); err != nil { // CORRUPT
		return p, err
	}
	if p.texts, err = c.openTexts(ctx, p.old); err != nil { // CORRUPT
		return p, err
	}
	if p.previews, err = c.openPreviews(ctx, p.old); err != nil { // CORRUPT
		return p, err
	}
	if p.values, err = c.checkValues(ctx, p.old); err != nil { // CORRUPT
		return p, err
	}
	return p, nil
}

// applyRekey makes a checked rekey with fresh, the new data key the caller
// has just drawn (so that it can wipe it whatever happens). The random
// draws: the data key, its key ID and for a password the salt (the
// caller's), the nonce of the wrapping, then the nonces of what is sealed again (as in the other
// implementations). c.key is the new key while it runs and the old one after
// it; the caller sets the new one after the commit.
func (c *Container) applyRekey(ctx context.Context, p rekeyPlan, fresh *dataKey, pw *passwordKey) error {
	w, err := c.wrap(p.wid, fresh, p.raw, pw)
	if err != nil {
		return err
	}
	c.key = fresh
	defer func() { c.key = p.old }()
	for _, n := range p.names {
		if err := c.resealValue(ctx, "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", n, c.nameMac(string(n.plain)), n.row); err != nil {
			return err
		}
	}
	for _, t := range p.texts {
		if err := c.resealValue(ctx, "UPDATE versions SET "+t.column+" = ? WHERE id = ?", t, t.row); err != nil {
			return err
		}
	}
	if err := c.resealBlobs(ctx, p.blobs); err != nil {
		return err
	}
	for _, pv := range p.previews {
		if err := c.resealValue(ctx, "UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?", pv, pv.row, pv.maxPx); err != nil {
			return err
		}
	}
	if err := c.resealValues(ctx, p.values, p.old); err != nil {
		return err
	}
	if _, err := c.conn.ExecContext(ctx, "DELETE FROM encryption_keys"); err != nil {
		return err
	}
	return c.storeWrapping(ctx, w, p.label, p.now)
}

// resealValue seals an opened value with c.key and stores it with query,
// whose first argument is the sealed value, then args.
func (c *Container) resealValue(ctx context.Context, query string, v openedValue, args ...any) error {
	sealed, err := c.seal(c.random, v.place, v.plain)
	if err != nil {
		return err
	}
	_, err = c.conn.ExecContext(ctx, query, append([]any{sealed}, args...)...)
	return err
}

// openSealed opens a value sealed with the key from: ErrCorrupt if it does
// not open or, for text, is not valid UTF-8.
func openSealed(from *dataKey, place, value []byte, text bool) ([]byte, error) {
	plain, err := openWith(from.seal, from.id, place, value)
	if errors.Is(err, errSealed) {
		return nil, fail(CodeCorrupt, "a sealed value does not open")
	}
	if err != nil {
		return nil, err
	}
	if text && !utf8.Valid(plain) {
		return nil, fail(CodeCorrupt, "sealed text is not valid UTF-8")
	}
	return plain, nil
}

// openNames opens the sealed names with the key from, by node ID.
func (c *Container) openNames(ctx context.Context, from *dataKey) ([]openedValue, error) {
	var names []openedValue
	if err := c.eachRow(ctx, "SELECT id, name FROM nodes WHERE typeof(name) = 'blob' ORDER BY id", nil, func(rows *sql.Rows) error {
		var n openedValue
		err := rows.Scan(&n.row, &n.plain)
		names = append(names, n)
		return err
	}); err != nil {
		return nil, err
	}
	for i := range names {
		n := &names[i]
		n.place = sealContext("nodes.name", n.row)
		name, err := openWith(from.seal, from.id, n.place, n.plain)
		if err != nil || !ValidName(string(name)) {
			return nil, fail(CodeCorrupt, "a sealed name does not open or is not a valid name")
		}
		n.plain = name
	}
	return names, nil
}

// openTexts opens the sealed comments and authors of versions with the key
// from, by version ID, the comment first.
func (c *Container) openTexts(ctx context.Context, from *dataKey) ([]openedValue, error) {
	type sealedText struct {
		id                 []byte
		comment, createdBy any
	}
	var texts []sealedText
	if err := c.eachRow(ctx, "SELECT id, comment, created_by FROM versions WHERE typeof(comment) = 'blob' OR typeof(created_by) = 'blob' ORDER BY id",
		nil, func(rows *sql.Rows) error {
			var t sealedText
			err := rows.Scan(&t.id, &t.comment, &t.createdBy)
			texts = append(texts, t)
			return err
		}); err != nil {
		return nil, err
	}
	var opened []openedValue
	for _, t := range texts {
		for _, column := range []struct {
			name  string
			value any
		}{{"comment", t.comment}, {"created_by", t.createdBy}} {
			value, ok := column.value.([]byte)
			if !ok {
				continue
			}
			place := sealContext("versions."+column.name, t.id)
			plain, err := openSealed(from, place, value, true)
			if err != nil {
				return nil, err
			}
			opened = append(opened, openedValue{row: t.id, column: column.name, place: place, plain: plain})
		}
	}
	return opened, nil
}

// openPreviews opens the sealed previews with the key from, by node and size.
func (c *Container) openPreviews(ctx context.Context, from *dataKey) ([]openedValue, error) {
	var previews []openedValue
	if err := c.eachRow(ctx, "SELECT node_id, max_px, data FROM previews WHERE encryption IS NOT NULL ORDER BY node_id, max_px", nil,
		func(rows *sql.Rows) error {
			var p openedValue
			err := rows.Scan(&p.row, &p.maxPx, &p.plain)
			previews = append(previews, p)
			return err
		}); err != nil {
		return nil, err
	}
	for i := range previews {
		p := &previews[i]
		p.place = sealContext("previews.data", p.row, be32(p.maxPx))
		plain, err := openSealed(from, p.place, p.plain, false)
		if err != nil {
			return nil, err
		}
		p.plain = plain
	}
	return previews, nil
}

// checkSealedBlobs checks every sealed blob, sealed with the key from, as
// checkBlob does.
func (c *Container) checkSealedBlobs(ctx context.Context, from *dataKey) ([]*checkedBlob, error) {
	var hashes [][]byte
	if err := c.eachRow(ctx, "SELECT hash FROM blobs WHERE encryption IS NOT NULL ORDER BY hash", nil, func(rows *sql.Rows) error {
		var h []byte
		err := rows.Scan(&h)
		hashes = append(hashes, h)
		return err
	}); err != nil {
		return nil, err
	}
	blobs := make([]*checkedBlob, len(hashes))
	for i, hash := range hashes {
		b, err := c.checkBlob(ctx, hash, from, nil)
		if err != nil {
			return nil, err
		}
		blobs[i] = b
	}
	return blobs, nil
}

// resealBlobs stores checked sealed content again under its hash with
// c.key, the new key, and moves the versions to it.
func (c *Container) resealBlobs(ctx context.Context, blobs []*checkedBlob) error {
	for _, b := range blobs {
		if err := c.rehash(ctx, b); err != nil {
			return err
		}
		if bytes.Equal(b.newHash, b.hash) {
			continue // the same key again
		}
		if err := c.storeResealed(ctx, b); err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET blob_hash = ? WHERE blob_hash = ?", b.newHash, b.hash); err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "DELETE FROM blobs WHERE hash = ?", b.hash); err != nil {
			return err
		}
	}
	return nil
}

// checkedBlob is a blob checked by checkBlob, ready for storeResealed.
type checkedBlob struct {
	hash, newHash []byte
	size          int64
	from          *dataKey
	chunks        []chunkInfo
}

type chunkInfo struct{ seq, size int64 }

// checkBlob checks the content of the blob hash and, if to is set, returns
// the hash it gets sealed with to: the MAC of the plain content. from is the
// key the blob is sealed with now, nil if it is plain. It reads one chunk at
// a time and writes nothing: chunks 0, 1, 2, … without gaps, each as long as
// its size, together as long as the blob, and the old hash recomputed equal
// to hash; otherwise ErrCorrupt. Compressed content is
// ErrUnsupportedVersion.
func (c *Container) checkBlob(ctx context.Context, hash []byte, from, to *dataKey) (*checkedBlob, error) {
	b := &checkedBlob{hash: hash, from: from}
	var compressed bool
	if err := c.conn.QueryRowContext(ctx, "SELECT size, compression IS NOT NULL FROM blobs WHERE hash = ?", hash).
		Scan(&b.size, &compressed); err != nil {
		return nil, err
	}
	if compressed {
		return nil, fail(CodeUnsupportedVersion, "compressed content needs a newer version of this package")
	}
	if err := c.eachRow(ctx, "SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", []any{hash},
		func(rows *sql.Rows) error {
			var k chunkInfo
			err := rows.Scan(&k.seq, &k.size)
			b.chunks = append(b.chunks, k)
			return err
		}); err != nil {
		return nil, err
	}
	old := sha256.New()
	if from != nil {
		old = hmac.New(sha256.New, from.content)
	}
	var hashing gohash.Hash = discard{}
	if to != nil {
		hashing = hmac.New(sha256.New, to.content)
	}
	total := int64(0)
	for i, k := range b.chunks {
		if k.seq != int64(i) {
			return nil, b.damaged()
		}
		data, err := c.checkedChunk(ctx, b, k)
		if err != nil {
			return nil, err
		}
		total += k.size
		old.Write(data)
		hashing.Write(data)
	}
	if total != b.size || !hmac.Equal(old.Sum(nil), hash) {
		return nil, b.damaged()
	}
	if to != nil {
		b.newHash = hashing.Sum(nil)
	}
	return b, nil
}

// discard is a hash that is never read.
type discard struct{ gohash.Hash }

func (discard) Write(p []byte) (int, error) { return len(p), nil }

// rehash sets the new hash of a blob checkBlob checked without a new key:
// the MAC of its content with c.key.
func (c *Container) rehash(ctx context.Context, b *checkedBlob) error {
	hashing := hmac.New(sha256.New, c.key.content)
	for _, k := range b.chunks {
		data, err := c.checkedChunk(ctx, b, k)
		if err != nil {
			return err
		}
		hashing.Write(data)
	}
	b.newHash = hashing.Sum(nil)
	return nil
}

func (b *checkedBlob) damaged() error {
	return fail(CodeCorrupt, "the content %x does not match its hash", b.hash)
}

// checkedChunk returns the plain content of chunk k of b, as long as its
// size; else ErrCorrupt.
func (c *Container) checkedChunk(ctx context.Context, b *checkedBlob, k chunkInfo) ([]byte, error) {
	data, found, err := c.chunkData(ctx, b.hash, k.seq)
	if err != nil || !found {
		return nil, or(err, b.damaged())
	}
	data, err = openChunkOrCorrupt(b.from, b.hash, k.seq, data)
	if err != nil {
		return nil, err
	}
	if int64(len(data)) != k.size {
		return nil, b.damaged()
	}
	return data, nil
}

// storeResealed stores the content of b, checked by checkBlob, sealed with
// the current key under its new hash, in the same chunks.
func (c *Container) storeResealed(ctx context.Context, b *checkedBlob) error {
	return c.storeBlob(ctx, b.newHash, b.size, func(emit func([]byte) error) error {
		for _, k := range b.chunks {
			data, err := c.checkedChunk(ctx, b, k)
			if err != nil {
				return err
			}
			if err := emit(data); err != nil {
				return err
			}
		}
		return nil
	}, true)
}

// checkColumn checks a version's comment or author for Seal and returns it:
// plain text must be valid UTF-8, a value sealed already must open as text;
// else it is damage (ErrCorrupt), as when the version is read.
func (c *Container) checkColumn(column string, version ID, value any) (any, error) {
	if text, ok := value.(string); ok {
		return value, storedText(text)
	}
	_, _, err := c.openText(sealContext("versions."+column, version[:]), value)
	return value, err
}

// sealColumn seals a version's comment or author, checked by checkColumn,
// if it is plain text, and keeps it as it is otherwise.
func (c *Container) sealColumn(column string, version ID, value any) (any, error) {
	if text, ok := value.(string); ok {
		return c.seal(c.random, sealContext("versions."+column, version[:]), []byte(text))
	}
	return value, nil
}

// subtreeIDs returns the node and everything below it, also what is in the
// trash.
func (c *Container) subtreeIDs(ctx context.Context, id ID) ([]ID, error) {
	return c.selectIDs(ctx, `WITH RECURSIVE down(id) AS (
		  SELECT ?`+childStep+`
		) SELECT id FROM down`, id[:])
}
