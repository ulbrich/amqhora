package amqhora

import (
	"bytes"
	"context"
	"io"
)

// Deriving a password's key (Argon2id) takes a noticeable time and memory,
// so AddPassword and RekeyWithPassword derive it before they take the write
// lock (BEGIN IMMEDIATE) and keep only the cheap work inside it. The salt
// comes from the random source, after the draws that precede it in the
// operation (a new data key and its key ID). To keep the source's
// calls and their bytes exactly as without the early derivation, the
// operation runs its checks in a read transaction first, and only if they
// pass draws ahead what it will draw up to the salt, with the same sizes, in
// the same order. The draws in the write transaction take the bytes drawn
// ahead first; if, there, the salt is not at the planned place (the file
// changed in between), the key is derived again from the salt drawn there.

// aheadReader is the container's random source: bytes drawn ahead are read
// first, then the source.
type aheadReader struct {
	src   io.Reader
	ahead []byte
	drawn int64 // bytes read through Read so far
}

func newAheadReader(src io.Reader) *aheadReader { return &aheadReader{src: src} }

func (r *aheadReader) Read(p []byte) (int, error) {
	n := copy(p, r.ahead)
	clear(r.ahead[:n]) // drawn ahead may hold a data key
	r.ahead = r.ahead[n:]
	if len(r.ahead) == 0 {
		r.ahead = nil
	}
	if n < len(p) {
		var m int
		var err error
		if n == 0 {
			m, err = r.src.Read(p)
		} else {
			m, err = io.ReadFull(r.src, p[n:])
		}
		n += m
		r.drawn += int64(n)
		return n, err
	}
	r.drawn += int64(n)
	return n, nil
}

// drawAhead reads chunks of the given sizes from the source, one call each,
// and keeps them for Read. It returns the last chunk and the stream position
// at which it will be read. ok is false (nothing drawn) if bytes drawn ahead
// before are still unread, since the positions would no longer match the
// calls.
func (r *aheadReader) drawAhead(sizes []int) (last []byte, at int64, ok bool, err error) {
	if len(r.ahead) != 0 {
		return nil, 0, false, nil
	}
	total := 0
	for _, s := range sizes {
		total += s
	}
	buf := make([]byte, total)
	off := 0
	for _, s := range sizes {
		if _, err := io.ReadFull(r.src, buf[off:off+s]); err != nil {
			// what was drawn stays first in line, as if drawn in the operation
			r.ahead = buf[:off]
			return nil, 0, false, err
		}
		off += s
	}
	r.ahead = buf
	last = bytes.Clone(buf[total-sizes[len(sizes)-1]:])
	return last, r.drawn + int64(total-len(last)), true, nil
}

// derivedKey is a password's key derived before the write transaction, for
// the salt that will be read from the random source at position at.
type derivedKey struct {
	at   int64
	salt []byte
	kek  []byte
}

func (d *derivedKey) wipe() {
	if d != nil {
		clear(d.kek)
	}
}

// kekFor returns the key for salt, just read from the random source: the
// one derived ahead if salt is the one it was derived for, else derived now.
func (c *Container) kekFor(pre *derivedKey, p argon2Params, password, salt []byte) []byte {
	if pre != nil && c.random.drawn == pre.at+int64(len(pre.salt)) && bytes.Equal(salt, pre.salt) &&
		p.MemoryKiB == c.argonMemory && p.Passes == c.argonPasses {
		return pre.kek
	}
	return p.derive(password, salt)
}

// deriveAhead draws ahead the chunks before the salt (sizes) and the salt, and
// derives the key of password for the salt.
func (c *Container) deriveAhead(password []byte, sizes []int) *derivedKey {
	salt, at, ok, err := c.random.drawAhead(append(sizes, saltSize))
	if !ok || err != nil {
		return nil
	}
	p := argon2Params{MemoryKiB: c.argonMemory, Passes: c.argonPasses, Lanes: 1}
	return &derivedKey{at: at, salt: salt, kek: p.derive(password, salt)}
}

// planAddKey runs the checks of addKey for a password in a read transaction
// and, if they pass, derives the key ahead. It changes nothing in the file;
// any failure means no key is derived ahead.
func (c *Container) planAddKey(ctx context.Context, wid ID, password []byte, label string) *derivedKey {
	if password == nil || checkSecret(password, nil, label) != nil {
		return nil
	}
	var sizes []int
	err := c.transaction(ctx, false, func() error {
		if err := c.checkNewID(ctx, wid); err != nil {
			return err
		}
		if c.key == nil {
			encrypted, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys)")
			if err != nil || encrypted {
				return or(err, errLocked)
			}
			sizes = []int{DataKeySize, keyIDSize} // newDataKey
		}
		return nil
	})
	if err != nil {
		return nil
	}
	return c.deriveAhead(password, sizes)
}

// planRekey is planAddKey for rekey: the draws before the salt are the new
// data key and its key ID.
func (c *Container) planRekey(ctx context.Context, wid ID, password []byte, label string) *derivedKey {
	if password == nil || checkSecret(password, nil, label) != nil || c.key == nil {
		return nil
	}
	err := c.transaction(ctx, false, func() error {
		if err := c.checkNewID(ctx, wid); err != nil {
			return err
		}
		signed, err := c.flag(ctx, signedSealedQuery)
		if err != nil || signed {
			return or(err, errLocked)
		}
		return nil
	})
	if err != nil {
		return nil
	}
	return c.deriveAhead(password, []int{DataKeySize, keyIDSize})
}

// errLocked only ends a plan early; the operation reports its own error.
var errLocked = fail(CodeLocked, "the container is locked")
