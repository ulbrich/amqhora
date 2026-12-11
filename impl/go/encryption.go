package amqhora

import (
	"context"
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/argon2"
	"golang.org/x/crypto/chacha20poly1305"
)

// Encryption manages the container's keys: passwords and raw keys that
// unlock it, locking, sealing content and rekeying. Get it with
// Container.Encryption; it holds no state of its own.
type Encryption struct{ c *Container }

// Encryption returns the container's encryption group.
func (c *Container) Encryption() Encryption { return Encryption{c} }

// Field encryption (SPECIFICATION 2.11): one random data key per container, stored
// only wrapped, once per password or app key that unlocks it.

const (
	// DataKeySize is the size of the data key and of raw app keys: 256 bits.
	DataKeySize = 32
	// MaxPasswordBytes is the longest password, in UTF-8 bytes.
	MaxPasswordBytes = 1024
	// DefaultArgon2MemoryKiB and DefaultArgon2Passes are the cost of new
	// passwords: unlocking takes about 40 ms.
	DefaultArgon2MemoryKiB = 64 << 10
	DefaultArgon2Passes    = 3

	sealedVersion  = 0x01
	keyIDSize      = 16
	sealedOverhead = 1 + keyIDSize + chacha20poly1305.NonceSizeX + chacha20poly1305.Overhead // 57 bytes
	saltSize       = 16

	// what a reader accepts from a file before running Argon2id
	maxArgon2MemoryKiB = 1 << 20 // 1 GiB
	maxArgon2Passes    = 16
)

// KeyInfo describes one way of unlocking the data key, without any secret.
type KeyInfo struct {
	ID        ID
	KeyID     ID     // the data key it unlocks
	KDF       string // "argon2id" (a password) or "raw" (a key from the app)
	Label     string // e.g. "recovery key"; empty if none
	CreatedAt time.Time
}

// dataKey is the unlocked data key with the keys HKDF derives from it.
type dataKey struct {
	id                  [keyIDSize]byte
	key                 []byte
	seal, name, content []byte
}

func newDataKey(id [keyIDSize]byte, key []byte) (*dataKey, error) {
	k := &dataKey{id: id, key: key}
	var err error
	for _, d := range []struct {
		to      *[]byte
		purpose string
	}{{&k.seal, "seal"}, {&k.name, "name"}, {&k.content, "content"}} {
		if *d.to, err = hkdf.Key(sha256.New, key, nil, "amqhora/1 "+d.purpose, 32); err != nil {
			return nil, err
		}
	}
	return k, nil
}

func (k *dataKey) wipe() {
	for _, b := range [][]byte{k.key, k.seal, k.name, k.content} {
		clear(b)
	}
}

func mac(key, data []byte) []byte {
	h := hmac.New(sha256.New, key)
	h.Write(data)
	return h.Sum(nil)
}

// sealContext is the associated data that binds a sealed value to its place:
// "table.column", a zero byte, then the row's key.
func sealContext(column string, row ...[]byte) []byte {
	out := append([]byte(column), 0)
	for _, r := range row {
		out = append(out, r...)
	}
	return out
}

func be64(n int64) []byte { return binary.BigEndian.AppendUint64(nil, uint64(n)) }
func be32(n int) []byte   { return binary.BigEndian.AppendUint32(nil, uint32(n)) }

// sealWith seals plain: version byte, key ID, nonce, then the ciphertext with
// its tag. The header and context are the associated data.
func sealWith(random io.Reader, key []byte, keyID [keyIDSize]byte, context, plain []byte) ([]byte, error) {
	aead, err := chacha20poly1305.NewX(key)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 1+keyIDSize+chacha20poly1305.NonceSizeX, sealedOverhead+len(plain))
	out[0] = sealedVersion
	copy(out[1:], keyID[:])
	if _, err := io.ReadFull(random, out[1+keyIDSize:]); err != nil {
		return nil, err
	}
	header := out[:1+keyIDSize]
	return aead.Seal(out, out[1+keyIDSize:], plain, append(header[:len(header):len(header)], context...)), nil
}

// openWith opens a sealed value; errSealed if it is damaged, sealed with
// another key or for another place.
func openWith(key []byte, keyID [keyIDSize]byte, context, sealed []byte) ([]byte, error) {
	if len(sealed) < sealedOverhead || sealed[0] != sealedVersion || string(sealed[1:1+keyIDSize]) != string(keyID[:]) {
		return nil, errSealed
	}
	aead, err := chacha20poly1305.NewX(key)
	if err != nil {
		return nil, err
	}
	header := sealed[:1+keyIDSize]
	nonce := sealed[1+keyIDSize : 1+keyIDSize+chacha20poly1305.NonceSizeX]
	plain, err := aead.Open(nil, nonce, sealed[1+keyIDSize+chacha20poly1305.NonceSizeX:],
		append(header[:len(header):len(header)], context...))
	if err != nil {
		return nil, errSealed
	}
	return plain, nil
}

var errSealed = errors.New("amqhora: sealed value cannot be opened")

// seal seals a value with the data key; the caller has checked requireKey.
func (c *Container) seal(context, plain []byte) ([]byte, error) {
	if c.dryRun {
		// what is sealed now is rolled back: zeros keep the random draws
		// those of the real run
		return sealWith(zeros{}, c.key.seal, c.key.id, context, plain)
	}
	return sealWith(c.random, c.key.seal, c.key.id, context, plain)
}

// open opens a value sealed with the data key: ErrLocked without the key,
// ErrCorrupt if it does not open.
func (c *Container) open(context, sealed []byte) ([]byte, error) {
	if c.key == nil {
		return nil, fail(CodeLocked, "the container is locked")
	}
	plain, err := openWith(c.key.seal, c.key.id, context, sealed)
	if errors.Is(err, errSealed) {
		return nil, fail(CodeCorrupt, "a sealed value does not open")
	}
	return plain, err
}

// openText opens sealed text; empty while locked.
func (c *Container) openText(context []byte, value any) (text string, sealed bool, err error) {
	switch v := value.(type) {
	case nil:
		return "", false, nil
	case string:
		return v, false, storedText(v)
	case []byte:
		if c.key == nil {
			return "", true, nil
		}
		plain, err := c.open(context, v)
		if err != nil {
			return "", true, err
		}
		if !utf8.Valid(plain) {
			return "", true, fail(CodeCorrupt, "sealed text is not valid UTF-8")
		}
		return string(plain), true, nil
	default:
		return "", false, fail(CodeCorrupt, "unexpected type %T", value)
	}
}

// sealText seals text for column of row, or returns it as it is.
func (c *Container) sealText(sealed bool, context []byte, text string) (any, error) {
	if text == "" {
		return nil, nil
	}
	if !sealed {
		return text, nil
	}
	return c.seal(context, []byte(text))
}

// requireKey: sealing, or comparing a sealed with a plain name, needs the data
// key.
func (c *Container) requireKey(ctx context.Context) error {
	if c.key != nil {
		return nil
	}
	encrypted, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys)")
	if err != nil {
		return err
	}
	if !encrypted {
		return fail(CodeNotEncrypted, "the container has no key; add a password or key first")
	}
	return fail(CodeLocked, "the container is locked")
}

// nameMac returns the MAC of a name, or nil while locked.
func (c *Container) nameMac(name string) []byte {
	if c.key == nil {
		return nil
	}
	return mac(c.key.name, []byte(name))
}

// ---------------------------------------------------------------------------
// Keys

// AddPassword adds a password that unlocks the container and returns the ID
// of its wrapping. The first password or key creates the data key and unlocks
// the container; every later one needs it unlocked (ErrLocked). A password is
// 1 to 1,024 bytes (ErrInvalidKey); label, at most 1 KiB, says what it is.
func (g Encryption) AddPassword(ctx context.Context, password, label string) (ID, error) {
	c := g.c
	if password == "" || len(password) > MaxPasswordBytes {
		return c.addKey(ctx, nil, nil, label)
	}
	return c.addKey(ctx, []byte(password), nil, label)
}

// AddKey is AddPassword for a 256-bit key from the app, e.g. one kept in the
// system's keychain.
func (g Encryption) AddKey(ctx context.Context, key []byte, label string) (ID, error) {
	c := g.c
	if len(key) != DataKeySize {
		return c.addKey(ctx, nil, nil, label)
	}
	return c.addKey(ctx, nil, key, label)
}

func (c *Container) addKey(ctx context.Context, password, raw []byte, label string) (ID, error) {
	// c.mu is held across the transaction and the key change
	c.mu.Lock()
	defer c.mu.Unlock()
	var created *dataKey
	var pre *derivedKey
	defer func() { pre.wipe() }()
	id, err := c.insertNewPrepared(ctx, func(wid ID) { pre = c.planAddKey(ctx, wid, password, label) }, func(wid ID, now int64) error {
		if err := checkSecret(password, raw, label); err != nil {
			return err
		}
		key := c.key
		if key == nil {
			encrypted, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys)")
			if err != nil {
				return err
			}
			if encrypted {
				return fail(CodeLocked, "the container is locked")
			}
			if key, err = c.newDataKey(); err != nil {
				return err
			}
			created = key
		}
		return c.insertWrapping(ctx, wid, key, password, raw, label, now, pre)
	})
	if err != nil {
		// also if the commit failed after the body succeeded
		if created != nil {
			created.wipe()
		}
		return ID{}, err
	}
	if created != nil {
		c.key = created
	}
	return id, nil
}

// checkSecret: ErrInvalidKey without a valid password or key (both nil),
// ErrInvalidText for a label over 1 KiB.
func checkSecret(password, raw []byte, label string) error {
	if password == nil && raw == nil {
		return fail(CodeInvalidKey, "a password has 1 to %d bytes, a key %d", MaxPasswordBytes, DataKeySize)
	}
	if len(label) > maxCreatedByBytes || !utf8.ValidString(label) {
		return fail(CodeInvalidText, "the label is longer than %d bytes or not valid UTF-8", maxCreatedByBytes)
	}
	return nil
}

// newDataKey draws a new data key from the random source: the key, then its
// key ID.
func (c *Container) newDataKey() (*dataKey, error) {
	secret := make([]byte, DataKeySize)
	var keyID [keyIDSize]byte
	if _, err := io.ReadFull(c.random, secret); err != nil {
		return nil, err
	}
	if _, err := io.ReadFull(c.random, keyID[:]); err != nil {
		return nil, err
	}
	return newDataKey(keyID, secret)
}

// insertWrapping stores key wrapped with a password (Argon2id) or a raw key.
// pre is the key derived ahead, if any.
func (c *Container) insertWrapping(ctx context.Context, wid ID, key *dataKey, password, raw []byte, label string, now int64,
	pre *derivedKey,
) error {
	w, err := c.wrap(wid, key, password, raw, pre)
	if err != nil {
		return err
	}
	return c.storeWrapping(ctx, w, label, now)
}

// wrapping is a row of encryption_keys before it is stored.
type wrapping struct {
	id      ID
	keyID   [keyIDSize]byte
	kdf     string
	params  any
	wrapped []byte
}

// wrap wraps key with a password or a raw key: for a password, it draws the
// salt, then the nonce. pre is the key derived ahead, if any.
func (c *Container) wrap(wid ID, key *dataKey, password, raw []byte, pre *derivedKey) (wrapping, error) {
	kdf, params, kek := "raw", any(nil), raw
	if password != nil {
		salt := make([]byte, saltSize)
		if _, err := io.ReadFull(c.random, salt); err != nil {
			return wrapping{}, err
		}
		p := argon2Params{Salt: hex.EncodeToString(salt), MemoryKiB: c.argonMemory, Passes: c.argonPasses, Lanes: 1}
		text, err := json.Marshal(p)
		if err != nil {
			return wrapping{}, err
		}
		kdf, params, kek = "argon2id", string(text), c.kekFor(pre, p, password, salt)
	}
	wrapped, err := sealWith(c.random, kek, key.id, sealContext("encryption_keys.wrapped_key", wid[:]), key.key)
	if err != nil {
		return wrapping{}, err
	}
	return wrapping{id: wid, keyID: key.id, kdf: kdf, params: params, wrapped: wrapped}, nil
}

func (c *Container) storeWrapping(ctx context.Context, w wrapping, label string, now int64) error {
	_, err := c.conn.ExecContext(ctx,
		"INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
		w.id[:], w.keyID[:], w.kdf, w.params, w.wrapped, nullIfEmpty(label), now)
	return err
}

// argon2Params is encryption_keys.kdf_params of a password.
type argon2Params struct {
	Salt      string `json:"salt"` // hex
	MemoryKiB uint32 `json:"memory_kib"`
	Passes    uint32 `json:"passes"`
	Lanes     uint8  `json:"lanes"`
}

// parseArgon2Params reads kdf_params from a file, which is untrusted (rule
// R10): the keys exactly as written (json.Unmarshal into a struct would
// ignore their case), the salt hex digits only, the numbers integers within
// their limits; else ErrCorrupt. Other keys are ignored; of a key given twice
// the last counts.
func parseArgon2Params(text string) (argon2Params, []byte, error) {
	invalid := fail(CodeCorrupt, "invalid kdf_params")
	// D1: the whole text, also an ignored member (encoding/json would
	// replace what is not UTF-8)
	if !utf8.ValidString(text) {
		return argon2Params{}, nil, invalid
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(text), &fields); err != nil || fields == nil {
		return argon2Params{}, nil, invalid
	}
	var saltHex string
	var memory, passes, lanes int64
	for _, f := range []struct {
		key   string
		value any
	}{{"salt", &saltHex}, {"memory_kib", &memory}, {"passes", &passes}, {"lanes", &lanes}} {
		raw, ok := fields[f.key]
		// a JSON null would leave the value as it is
		if !ok || string(raw) == "null" || json.Unmarshal(raw, f.value) != nil {
			return argon2Params{}, nil, invalid
		}
	}
	salt, err := hex.DecodeString(saltHex)
	if err != nil || len(salt) != saltSize || lanes != 1 || memory < 8 || memory > maxArgon2MemoryKiB ||
		passes < 1 || passes > maxArgon2Passes {
		return argon2Params{}, nil, fail(CodeCorrupt, "kdf_params out of range")
	}
	return argon2Params{Salt: saltHex, MemoryKiB: uint32(memory), Passes: uint32(passes), Lanes: 1}, salt, nil
}

// beforeDerive, if set, runs before each derivation; for tests.
var beforeDerive func()

func (p argon2Params) derive(password, salt []byte) []byte {
	if beforeDerive != nil {
		beforeDerive()
	}
	return argon2.IDKey(password, salt, p.Passes, p.MemoryKiB, p.Lanes, DataKeySize)
}

// Unlock unlocks the container with a password: ErrNotEncrypted if it has
// none, ErrWrongKey if the password unlocks nothing.
func (g Encryption) Unlock(ctx context.Context, password string) error {
	c := g.c
	return c.unlock(ctx, []byte(password), "argon2id")
}

// UnlockWithKey unlocks the container with a key added by AddKey.
func (g Encryption) UnlockWithKey(ctx context.Context, key []byte) error {
	c := g.c
	return c.unlock(ctx, key, "raw")
}

func (c *Container) unlock(ctx context.Context, secret []byte, kdf string) error {
	var found *dataKey
	err := c.view(ctx, func() error {
		rows, err := c.conn.QueryContext(ctx, "SELECT id, key_id, kdf, kdf_params, wrapped_key FROM encryption_keys ORDER BY id")
		if err != nil {
			return err
		}
		type wrapping struct {
			id, keyID, wrapped []byte
			kdf                string
			params             sql.NullString
		}
		var all []wrapping
		for rows.Next() {
			var w wrapping
			if err := rows.Scan(&w.id, &w.keyID, &w.kdf, &w.params, &w.wrapped); err != nil {
				rows.Close()
				return err
			}
			all = append(all, w)
		}
		if err := errors.Join(rows.Err(), rows.Close()); err != nil {
			return err
		}
		if len(all) == 0 {
			return fail(CodeNotEncrypted, "the container has no key")
		}
		for _, w := range all {
			if w.kdf != kdf || len(w.keyID) != keyIDSize {
				continue
			}
			kek := secret
			if kdf == "argon2id" {
				p, salt, err := parseArgon2Params(w.params.String)
				if err != nil {
					return err
				}
				if len(secret) == 0 || len(secret) > MaxPasswordBytes {
					continue
				}
				kek = p.derive(secret, salt)
			} else if len(secret) != DataKeySize {
				continue
			}
			var keyID [keyIDSize]byte
			copy(keyID[:], w.keyID)
			key, err := openWith(kek, keyID, sealContext("encryption_keys.wrapped_key", w.id), w.wrapped)
			if errors.Is(err, errSealed) {
				continue
			}
			if err != nil {
				return err
			}
			if len(key) != DataKeySize {
				return fail(CodeCorrupt, "the data key has %d bytes", len(key))
			}
			found, err = newDataKey(keyID, key)
			return err
		}
		return fail(CodeWrongKey, "the password or key unlocks nothing")
	})
	if err == nil {
		c.mu.Lock()
		if c.key != nil {
			c.key.wipe()
		}
		c.key = found
		c.mu.Unlock()
	}
	return err
}

// Lock forgets the data key. Sealed names, comments and authors read as empty
// until the next Unlock; reading sealed content returns ErrLocked.
func (g Encryption) Lock() {
	c := g.c
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.key != nil {
		c.key.wipe()
		c.key = nil
	}
}

// IsUnlocked reports whether this connection holds the data key.
func (g Encryption) IsUnlocked() bool {
	c := g.c
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.key != nil
}

// RemoveKey removes one password or key; it needs the container unlocked.
// The last one stays (ErrLastKey): removing it would make everything sealed
// unreadable. Whoever had the data key keeps access to existing copies.
func (g Encryption) RemoveKey(ctx context.Context, id ID) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		var count int
		if err := c.conn.QueryRowContext(ctx, "SELECT count(*) FROM encryption_keys").Scan(&count); err != nil {
			return err
		}
		exists, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", id[:])
		if err != nil {
			return err
		}
		if !exists {
			return fail(CodeNotFound, "no key %s", id)
		}
		if c.key == nil {
			return fail(CodeLocked, "the container is locked")
		}
		if count == 1 {
			return fail(CodeLastKey, "the last password or key cannot be removed")
		}
		_, err = c.conn.ExecContext(ctx, "DELETE FROM encryption_keys WHERE id = ?", id[:])
		return err
	})
}

// Keys lists the passwords and keys that unlock the container, by ID.
func (g Encryption) Keys(ctx context.Context) (found []KeyInfo, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		rows, err := c.conn.QueryContext(ctx, "SELECT id, key_id, kdf, label, created_at FROM encryption_keys ORDER BY id")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var k KeyInfo
			var id, keyID []byte
			var label sql.NullString
			var created int64
			if err := rows.Scan(&id, &keyID, &k.KDF, &label, &created); err != nil {
				return err
			}
			if k.ID, err = idFromBytes(id); err != nil {
				return err
			}
			if k.KeyID, err = idFromBytes(keyID); err != nil {
				return err
			}
			if err := storedText(label.String); err != nil {
				return err
			}
			k.Label, k.CreatedAt = label.String, millis(created)
			found = append(found, k)
		}
		return rows.Err()
	})
	return found, err
}
