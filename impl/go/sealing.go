package amqhora

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"errors"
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
		if _, err := c.existing(ctx, id); err != nil {
			return err
		}
		if err := c.requireKey(ctx); err != nil {
			return err
		}
		// the order of the random draws (conformance/README.md): nodes,
		// versions and content by ID or hash, previews by node and size
		sub, err := c.subtreeIDs(ctx, id)
		if err != nil {
			return err
		}
		slices.SortFunc(sub, cmpID)
		type plainVersion struct {
			id, node ID
			hash     []byte
		}
		var plain []plainVersion
		for _, n := range sub {
			err := c.eachRow(ctx, "SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash "+
				"WHERE v.node_id = ? AND b.encryption IS NULL", []any{n[:]}, func(rows *sql.Rows) error {
				var vid, hash []byte
				if err := rows.Scan(&vid, &hash); err != nil {
					return err
				}
				v, err := idFromBytes(vid)
				plain = append(plain, plainVersion{id: v, node: n, hash: hash})
				return err
			})
			if err != nil {
				return err
			}
		}
		slices.SortFunc(plain, func(x, y plainVersion) int { return cmpID(x.id, y.id) })
		for _, v := range plain {
			if signed, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", v.id[:]); err != nil || signed {
				return or(err, fail(CodeSigned, "version %s is signed", v.id))
			}
		}
		// everything is checked before anything is written: the content,
		// then the comments and authors
		checked := map[string]*checkedBlob{}
		var oldHashes [][]byte
		for _, v := range plain {
			if _, ok := checked[string(v.hash)]; !ok {
				b, err := c.checkBlob(ctx, v.hash, nil)
				if err != nil {
					return err
				}
				checked[string(v.hash)] = b
				oldHashes = append(oldHashes, v.hash)
			}
		}
		slices.SortFunc(oldHashes, bytes.Compare)
		type sealedTexts struct{ comment, createdBy any }
		texts := make([]sealedTexts, len(plain))
		for i, v := range plain {
			var comment, createdBy any
			if err := c.conn.QueryRowContext(ctx, "SELECT comment, created_by FROM versions WHERE id = ?", v.id[:]).
				Scan(&comment, &createdBy); err != nil {
				return err
			}
			if texts[i].comment, err = c.sealColumn("comment", v.id, comment); err != nil {
				return err
			}
			if texts[i].createdBy, err = c.sealColumn("created_by", v.id, createdBy); err != nil {
				return err
			}
		}
		changed := map[ID]bool{}
		for _, id := range sub {
			n, err := c.existing(ctx, id)
			if err != nil {
				return err
			}
			if n.IsRoot() || n.NameSealed {
				continue
			}
			value, nameMac, err := c.storedName(id, n.Name, true)
			if err != nil {
				return err
			}
			if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", value, nameMac, id[:]); err != nil {
				return err
			}
			changed[id] = true
		}
		for _, old := range oldHashes {
			if err := c.storeResealed(ctx, checked[string(old)]); err != nil {
				return err
			}
		}
		for i, v := range plain {
			if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?",
				checked[string(v.hash)].newHash, texts[i].comment, texts[i].createdBy, v.id[:]); err != nil {
				return err
			}
			changed[v.node] = true
		}
		for _, old := range oldHashes {
			if _, err := c.conn.ExecContext(ctx,
				"DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)", old); err != nil {
				return err
			}
		}
		for _, id := range sub {
			unsealed, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NULL)", id[:])
			if err != nil {
				return err
			}
			if unsealed {
				if err := c.sealPreviews(ctx, id); err != nil {
					return err
				}
				changed[id] = true
			}
		}
		for id := range changed {
			if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET "+countChange+" WHERE id = ?", id[:]); err != nil {
				return err
			}
		}
		return nil
	})
}

// RekeyWithPassword replaces the data key with a new one, wrapped only with
// password: every other password and key is removed, since it wraps the old
// data key. Everything sealed is sealed again, so whoever had the old data
// key cannot read what is sealed from now on. It returns the ID of the new
// wrapping. The checks are those of AddPassword; then it needs the container
// unlocked (ErrNotEncrypted, ErrLocked), and a signed sealed version cannot be
// sealed again (ErrSigned).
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
	// c.mu is held across the transaction and the key swap: no other call
	// sees the new key before the commit, or the old one after it
	c.mu.Lock()
	defer c.mu.Unlock()
	old := c.key
	var fresh *dataKey
	var pre *derivedKey
	defer func() { pre.wipe() }()
	id, err := c.insertNewPrepared(ctx, func(wid ID) { pre = c.planRekey(ctx, wid, password, label) }, func(wid ID, now int64) error {
		if err := checkSecret(password, raw, label); err != nil {
			return err
		}
		if err := c.requireKey(ctx); err != nil {
			return err
		}
		signed, err := c.flag(ctx, signedSealedQuery)
		if err != nil || signed {
			return or(err, fail(CodeSigned, "a sealed version is signed"))
		}
		if fresh, err = c.newDataKey(); err != nil {
			return err
		}
		// the random draws: the data key, its key ID, the salt and nonce of
		// the wrapping, then the nonces of what is sealed again (as in the
		// other implementations)
		w, err := c.wrap(wid, fresh, password, raw, pre)
		if err != nil {
			return err
		}
		// in the body, c.key seals with the new key and old opens; the new
		// key becomes the container's only after the commit
		c.key = fresh
		defer func() { c.key = old }()
		if err := c.resealAll(ctx, old); err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "DELETE FROM encryption_keys"); err != nil {
			return err
		}
		return c.storeWrapping(ctx, w, label, now)
	})
	if err != nil {
		// also if the commit failed after the body succeeded
		if fresh != nil {
			fresh.wipe()
		}
		return ID{}, err
	}
	c.key = fresh
	old.wipe()
	return id, nil
}

// resealAll opens everything sealed with the key from and seals it again
// with c.key, in the steps of a rekey; the caller runs the transaction. Each
// step reads its rows before it writes: no query is open while writing.
// Every sealed blob is checked first, as in the other implementations, so
// that a file with several faults fails with the same error everywhere.
func (c *Container) resealAll(ctx context.Context, from *dataKey) error {
	blobs, err := c.checkSealedBlobs(ctx, from)
	if err != nil {
		return err
	}
	if err := c.resealNames(ctx, from); err != nil {
		return err
	}
	if err := c.resealTexts(ctx, from); err != nil {
		return err
	}
	if err := c.resealBlobs(ctx, blobs); err != nil {
		return err
	}
	return c.resealPreviews(ctx, from)
}

// reseal opens a sealed value with the key from and seals it with c.key;
// sealed text must open as valid UTF-8.
func (c *Container) reseal(from *dataKey, place, value []byte, text bool) ([]byte, error) {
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
	return c.seal(place, plain)
}

// resealNames seals the sealed names again, with their new MACs.
func (c *Container) resealNames(ctx context.Context, from *dataKey) error {
	type sealedName struct{ id, value []byte }
	var names []sealedName
	if err := c.eachRow(ctx, "SELECT id, name FROM nodes WHERE typeof(name) = 'blob' ORDER BY id", nil, func(rows *sql.Rows) error {
		var n sealedName
		err := rows.Scan(&n.id, &n.value)
		names = append(names, n)
		return err
	}); err != nil {
		return err
	}
	for _, n := range names {
		place := sealContext("nodes.name", n.id)
		name, err := openWith(from.seal, from.id, place, n.value)
		if err != nil || !ValidName(string(name)) {
			return fail(CodeCorrupt, "a sealed name does not open or is not a valid name")
		}
		value, err := c.seal(place, name)
		if err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?",
			value, c.nameMac(string(name)), n.id); err != nil {
			return err
		}
	}
	return nil
}

// resealTexts seals the sealed comments and authors of versions again.
func (c *Container) resealTexts(ctx context.Context, from *dataKey) error {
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
		return err
	}
	for _, t := range texts {
		for _, column := range []struct {
			name  string
			value any
		}{{"comment", t.comment}, {"created_by", t.createdBy}} {
			value, ok := column.value.([]byte)
			if !ok {
				continue
			}
			sealed, err := c.reseal(from, sealContext("versions."+column.name, t.id), value, true)
			if err != nil {
				return err
			}
			if _, err := c.conn.ExecContext(ctx, "UPDATE versions SET "+column.name+" = ? WHERE id = ?", sealed, t.id); err != nil {
				return err
			}
		}
	}
	return nil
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
		b, err := c.checkBlob(ctx, hash, from)
		if err != nil {
			return nil, err
		}
		blobs[i] = b
	}
	return blobs, nil
}

// resealBlobs stores checked sealed content again under its new hash and
// moves the versions to it.
func (c *Container) resealBlobs(ctx context.Context, blobs []*checkedBlob) error {
	for _, b := range blobs {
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

// resealPreviews seals the sealed previews again.
func (c *Container) resealPreviews(ctx context.Context, from *dataKey) error {
	type sealedPreview struct {
		node  []byte
		maxPx int
		data  []byte
	}
	var previews []sealedPreview
	if err := c.eachRow(ctx, "SELECT node_id, max_px, data FROM previews WHERE encryption IS NOT NULL ORDER BY node_id, max_px", nil,
		func(rows *sql.Rows) error {
			var p sealedPreview
			err := rows.Scan(&p.node, &p.maxPx, &p.data)
			previews = append(previews, p)
			return err
		}); err != nil {
		return err
	}
	for _, p := range previews {
		sealed, err := c.reseal(from, sealContext("previews.data", p.node, be32(p.maxPx)), p.data, false)
		if err != nil {
			return err
		}
		if _, err := c.conn.ExecContext(ctx, "UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?",
			sealed, p.node, p.maxPx); err != nil {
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

// checkBlob checks the content of the blob hash and returns the hash it gets
// sealed with the current key: the MAC of the plain content. from is the key
// the blob is sealed with now, nil if it is plain. It reads one chunk at a
// time and writes nothing: chunks 0, 1, 2, … without gaps, each as long as
// its size, together as long as the blob, and the old hash recomputed equal
// to hash; otherwise ErrCorrupt. Compressed content is
// ErrUnsupportedVersion.
func (c *Container) checkBlob(ctx context.Context, hash []byte, from *dataKey) (*checkedBlob, error) {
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
	hashing := hmac.New(sha256.New, c.key.content)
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
	b.newHash = hashing.Sum(nil)
	return b, nil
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

// sealColumn seals a version's comment or author if it is plain text. A
// value sealed already is kept if it opens as text; else it is damage
// (ErrCorrupt), as when the version is read.
func (c *Container) sealColumn(column string, version ID, value any) (any, error) {
	place := sealContext("versions."+column, version[:])
	if text, ok := value.(string); ok {
		if err := storedText(text); err != nil {
			return nil, err
		}
		return c.seal(place, []byte(text))
	}
	if _, _, err := c.openText(place, value); err != nil {
		return nil, err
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
