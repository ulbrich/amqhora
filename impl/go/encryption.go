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
			k.wipe() // key too: it was handed over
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

// seal seals a value with the data key and a nonce from random, the
// container's random source; the caller has checked requireKey. Only the
// apply step of an operation seals: its checks never draw.
func (c *Container) seal(random io.Reader, context, plain []byte) ([]byte, error) {
	return sealWith(random, c.key.seal, c.key.id, context, plain)
}

// open opens a value sealed with the data key: ErrLocked without the key,
// ErrCorrupt if it does not open.
func (c *Container) open(context, sealed []byte) ([]byte, error) {
	return openWithKey(c.key, context, sealed)
}

// openWithKey is open with key (nil: locked).
func openWithKey(key *dataKey, context, sealed []byte) ([]byte, error) {
	if key == nil {
		return nil, fail(CodeLocked, "the container is locked")
	}
	plain, err := openWith(key.seal, key.id, context, sealed)
	if errors.Is(err, errSealed) {
		return nil, fail(CodeCorrupt, "a sealed value does not open")
	}
	return plain, err
}

// openText opens sealed text; empty while locked.
func (c *Container) openText(context []byte, value any) (text string, sealed bool, err error) {
	return openTextWith(c.key, context, value)
}

// openTextWith is openText with key (nil: locked).
func openTextWith(key *dataKey, context []byte, value any) (text string, sealed bool, err error) {
	switch v := value.(type) {
	case nil:
		return "", false, nil
	case string:
		return v, false, storedText(v)
	case []byte:
		if key == nil {
			return "", true, nil
		}
		plain, err := openWithKey(key, context, v)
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
	return c.seal(c.random, context, []byte(text))
}

// requireKey: sealing, or comparing a sealed with a plain name, needs the data
// key.
func (c *Container) requireKey(ctx context.Context) error {
	if c.key != nil {
		return nil
	}
	encrypted, err := c.encrypted(ctx)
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
// The checks run in a read transaction; if they pass, the new data key (for
// the first password) and the salt are drawn, and the password's key is
// derived once, without the container's lock. The write transaction checks
// again and reads the data key to wrap again, so AddPassword never holds the
// lock for a derivation, and fails with ErrLocked if another connection
// rekeyed meanwhile.
func (g Encryption) AddPassword(ctx context.Context, password, label string) (ID, error) {
	c := g.c
	if password == "" || len(password) > MaxPasswordBytes {
		return c.addKey(ctx, nil, nil, label)
	}
	return c.addKey(ctx, []byte(password), nil, label)
}

// AddKey is AddPassword for a 256-bit key from the app, e.g. one kept in the
// system's keychain. It derives nothing, so it runs in one write transaction.
func (g Encryption) AddKey(ctx context.Context, key []byte, label string) (ID, error) {
	c := g.c
	if len(key) != DataKeySize {
		return c.addKey(ctx, nil, nil, label)
	}
	return c.addKey(ctx, nil, key, label)
}

func (c *Container) addKey(ctx context.Context, password, raw []byte, label string) (ID, error) {
	unlock, err := c.lock(ctx)
	if err != nil {
		return ID{}, err
	}
	// the lock is held across the transaction and the key change, but not
	// while a password's key is derived
	defer func() { unlock() }()
	wid, now := c.ids.NextID(), c.now()
	var created *dataKey
	var pw *passwordKey
	installed := false
	defer func() {
		pw.wipe()
		// an error, also of the commit after the writes, or a panic
		if !installed && created != nil {
			created.wipe()
		}
	}()
	if password != nil {
		// the first pass: the checks, then the draws up to the salt
		if err := c.transaction(ctx, false, func() error {
			p, err := c.checkAddKey(ctx, wid, password, raw, label)
			if err == nil && p.newKey {
				created, err = c.newDataKey()
			}
			return err
		}); err != nil {
			return ID{}, err
		}
		if pw, unlock, err = c.derivePassword(ctx, unlock, password); err != nil {
			return ID{}, err
		}
	}
	install := false
	err = c.transaction(ctx, true, func() error {
		p, err := c.checkAddKey(ctx, wid, password, raw, label)
		if err != nil {
			return err
		}
		key := c.key
		if p.newKey {
			if created == nil { // the first draw of the writes
				if created, err = c.newDataKey(); err != nil {
					return err
				}
			}
			key, install = created, true
		}
		return c.insertWrapping(ctx, wid, key, raw, pw, label, now)
	})
	if err != nil {
		return ID{}, err
	}
	if install {
		c.key, installed = created, true
	}
	return wid, nil
}

// addKeyPlan is a checked AddPassword or AddKey.
type addKeyPlan struct {
	newKey bool // the first password or key: it creates the data key
}

// checkAddKey runs the checks of AddPassword and AddKey with the new
// wrapping's ID. Order: SPECIFICATION 3.3, add_password and add_key.
func (c *Container) checkAddKey(ctx context.Context, wid ID, password, raw []byte, label string) (addKeyPlan, error) {
	var p addKeyPlan
	if err := c.checkNewID(ctx, wid); err != nil { // ID_TAKEN, HARD_DELETED
		return p, err
	}
	if err := checkSecret(password, raw, label); err != nil { // INVALID_KEY, INVALID_TEXT
		return p, err
	}
	if c.key == nil {
		if err := refuse(CodeLocked, "the container is locked")(c.encrypted(ctx)); err != nil {
			return p, err
		}
		p.newKey = true
	}
	return p, nil
}

// encrypted reports whether the container has a password or key.
func (c *Container) encrypted(ctx context.Context) (bool, error) {
	return c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys)")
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
		clear(secret)
		return nil, err
	}
	k, err := newDataKey(keyID, secret)
	if err == nil && newKeyHook != nil {
		newKeyHook(k)
	}
	return k, err
}

// newKeyHook, if set, sees every data key newDataKey draws; for tests.
var newKeyHook func(*dataKey)

// insertWrapping stores key wrapped with a password's key (pw) or a raw key.
func (c *Container) insertWrapping(ctx context.Context, wid ID, key *dataKey, raw []byte, pw *passwordKey, label string,
	now int64,
) error {
	w, err := c.wrap(wid, key, raw, pw)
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

// wrap wraps key with a password's key (pw, drawn and derived before) or a
// raw key; it draws the nonce.
func (c *Container) wrap(wid ID, key *dataKey, raw []byte, pw *passwordKey) (wrapping, error) {
	kdf, params, kek := "raw", any(nil), raw
	if pw != nil {
		kdf, params, kek = "argon2id", pw.params, pw.kek
	}
	wrapped, err := sealWith(c.random, kek, key.id, sealContext("encryption_keys.wrapped_key", wid[:]), key.key)
	if err != nil {
		return wrapping{}, err
	}
	return wrapping{id: wid, keyID: key.id, kdf: kdf, params: params, wrapped: wrapped}, nil
}

// passwordKey is a password's key-encryption key: the kdf_params with the
// salt drawn for it, and the key derived from the password and that salt.
// It depends on nothing another call can change, so it is derived once.
type passwordKey struct {
	params string
	kek    []byte
}

func (k *passwordKey) wipe() {
	if k != nil {
		clear(k.kek)
	}
}

// derivePassword draws the salt, calls unlock, derives the password's key
// without the lock and takes the lock again. It returns the key and the
// unlock function of the lock it took (one that does nothing, with an
// error): ctx.Err() if ctx ends before the derivation, else the random
// source's or the lock's error.
func (c *Container) derivePassword(ctx context.Context, unlock func(), password []byte) (*passwordKey, func(), error) {
	salt := make([]byte, saltSize)
	_, err := io.ReadFull(c.random, salt)
	unlock()
	if err != nil {
		return nil, func() {}, err
	}
	if err := ctx.Err(); err != nil {
		return nil, func() {}, err
	}
	p := argon2Params{Salt: hex.EncodeToString(salt), MemoryKiB: c.argonMemory, Passes: c.argonPasses, Lanes: 1}
	text, err := json.Marshal(p)
	if err != nil {
		return nil, func() {}, err
	}
	pw := &passwordKey{params: string(text), kek: p.derive(password, salt)}
	relock, err := c.lock(ctx)
	if err != nil {
		pw.wipe()
		return nil, func() {}, err
	}
	return pw, relock, nil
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
// none, ErrWrongKey if the password unlocks nothing. The keys are derived
// without the container's lock, at most twice: the data key is installed
// only if the wrapping it came from is still stored as it was. If another
// copy changed it both times (it rekeys), the third try derives holding the
// lock, in a read transaction: Unlock can hold the lock for one derivation
// when keys change concurrently, and never gives up.
func (g Encryption) Unlock(ctx context.Context, password string) error {
	c := g.c
	return c.unlock(ctx, []byte(password), "argon2id")
}

// UnlockWithKey unlocks the container with a key added by AddKey, as Unlock
// does.
func (g Encryption) UnlockWithKey(ctx context.Context, key []byte) error {
	c := g.c
	return c.unlock(ctx, key, "raw")
}

// unlockTries is how often unlock derives without the lock before it
// derives holding it.
const unlockTries = 2

func (c *Container) unlock(ctx context.Context, secret []byte, kdf string) error {
	for try := 0; try < unlockTries; try++ {
		// the wrappings in a short read transaction; the keys are derived
		// without the lock, and the data key is installed only if the
		// wrapping it came from is still there as it was
		var all []storedWrapping
		if err := c.view(ctx, func() (err error) {
			all, err = c.storedWrappings(ctx)
			return err
		}); err != nil {
			return err
		}
		found, from, err := openWrappings(ctx, all, secret, kdf)
		if err != nil {
			return err
		}
		same, err := c.installKey(ctx, found, &from)
		if err != nil || same {
			return err
		}
	}
	return c.view(ctx, func() error {
		all, err := c.storedWrappings(ctx)
		if err != nil {
			return err
		}
		found, _, err := openWrappings(ctx, all, secret, kdf)
		if err != nil {
			return err
		}
		_, err = c.installKey(ctx, found, nil)
		return err
	})
}

// storedWrappings returns every wrapping, by ID, or ErrNotEncrypted if there
// is none.
func (c *Container) storedWrappings(ctx context.Context) ([]storedWrapping, error) {
	all, err := c.wrappings(ctx)
	if err == nil && len(all) == 0 {
		err = fail(CodeNotEncrypted, "the container has no key")
	}
	return all, err
}

// installKey makes found the data key if the wrapping it was opened from is
// still stored as it was (same), else wipes it. With from nil, the caller
// holds the lock and opened found from the wrappings as they are.
func (c *Container) installKey(ctx context.Context, found *dataKey, from *storedWrapping) (same bool, err error) {
	if from != nil {
		unlock, err := c.lock(ctx)
		if err != nil {
			found.wipe()
			return false, err
		}
		defer unlock()
		same, err = c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ? AND key_id = ? AND wrapped_key = ?)",
			from.id, from.keyID, from.wrapped)
		if err != nil || !same {
			found.wipe()
			return false, err
		}
	}
	if c.key != nil {
		c.key.wipe()
	}
	c.key = found
	return true, nil
}

// storedWrapping is a row of encryption_keys as Unlock reads it.
type storedWrapping struct {
	id, keyID, wrapped []byte
	kdf                string
	params             sql.NullString
}

// wrappings returns every wrapping, by ID.
func (c *Container) wrappings(ctx context.Context) ([]storedWrapping, error) {
	var all []storedWrapping
	err := c.eachRow(ctx, "SELECT id, key_id, kdf, kdf_params, wrapped_key, label FROM encryption_keys ORDER BY id", nil,
		func(rows *sql.Rows) error {
			var w storedWrapping
			var label sql.NullString
			if err := rows.Scan(&w.id, &w.keyID, &w.kdf, &w.params, &w.wrapped, &label); err != nil {
				return err
			}
			all = append(all, w)
			return checkKeyRow(w.id, w.keyID, w.kdf, w.params, label)
		})
	return all, err
}

// openWrappings tries secret on the wrappings of its kdf, in order, and
// returns the data key of the first it opens and that wrapping: ErrCorrupt
// for kdf_params out of range (rule R10) or a data key of the wrong size,
// ErrWrongKey if it opens none. It holds no lock and checks ctx before each
// derivation.
func openWrappings(ctx context.Context, all []storedWrapping, secret []byte, kdf string) (*dataKey, storedWrapping, error) {
	for _, w := range all {
		if w.kdf != kdf || len(w.keyID) != keyIDSize {
			continue
		}
		kek := secret
		if kdf == "argon2id" {
			p, salt, err := parseArgon2Params(w.params.String)
			if err != nil {
				return nil, w, err
			}
			if len(secret) == 0 || len(secret) > MaxPasswordBytes {
				continue
			}
			if err := ctx.Err(); err != nil {
				return nil, w, err
			}
			kek = p.derive(secret, salt)
		} else if len(secret) != DataKeySize {
			continue
		}
		var keyID [keyIDSize]byte
		copy(keyID[:], w.keyID)
		key, err := openWith(kek, keyID, sealContext("encryption_keys.wrapped_key", w.id), w.wrapped)
		if kdf == "argon2id" {
			clear(kek) // derived here; a raw key is the caller's
		}
		if errors.Is(err, errSealed) {
			continue
		}
		if err != nil {
			return nil, w, err
		}
		if len(key) != DataKeySize {
			clear(key)
			return nil, w, fail(CodeCorrupt, "the data key has %d bytes", len(key))
		}
		found, err := newDataKey(keyID, key)
		return found, w, err
	}
	return nil, storedWrapping{}, fail(CodeWrongKey, "the password or key unlocks nothing")
}

// Lock forgets the data key. Sealed names, comments and authors read as empty
// until the next Unlock; reading sealed content returns ErrLocked. After
// Close it does nothing: Close has wiped the key. It reads nothing from the
// file, so it always forgets the key. It takes no context: it waits for the
// operation that runs, and cannot be cancelled.
func (g Encryption) Lock() {
	c := g.c
	unlock, err := c.acquire(context.Background())
	if err != nil {
		return // closed: the key is gone
	}
	defer unlock()
	if c.key != nil {
		c.key.wipe()
		c.key = nil
	}
}

// IsUnlocked reports whether this connection holds the data key; false after
// Close. It first forgets a key another connection has rekeyed away; if that
// check cannot read the file, it reports the key it holds. It takes no
// context: it waits for the operation that runs, and cannot be cancelled.
func (g Encryption) IsUnlocked() bool {
	c := g.c
	unlock, err := c.acquire(context.Background())
	if err != nil {
		return false // closed: the key is gone
	}
	defer unlock()
	_ = c.dropStaleKey(context.Background()) // on an error, the key stays as it is
	return c.key != nil
}

// RemoveKey removes one password or key; it needs the container unlocked.
// The last one stays (ErrLastKey): removing it would make everything sealed
// unreadable. Whoever had the data key keeps access to existing copies.
func (g Encryption) RemoveKey(ctx context.Context, id ID) error {
	c := g.c
	return c.change(ctx, func(int64) error {
		if err := c.checkRemoveKey(ctx, id); err != nil {
			return err
		}
		_, err := c.conn.ExecContext(ctx, "DELETE FROM encryption_keys WHERE id = ?", id[:])
		return err
	})
}

// checkRemoveKey runs the checks of RemoveKey. Order: SPECIFICATION 3.3,
// remove_key.
func (c *Container) checkRemoveKey(ctx context.Context, id ID) error {
	var count int
	if err := c.conn.QueryRowContext(ctx, "SELECT count(*) FROM encryption_keys").Scan(&count); err != nil {
		return err
	}
	exists, err := c.flag(ctx, "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", id[:])
	if err != nil {
		return err
	}
	if err := ensure(exists, CodeNotFound, "no key %s", id); err != nil {
		return err
	}
	if err := ensure(c.key != nil, CodeLocked, "the container is locked"); err != nil {
		return err
	}
	return ensure(count > 1, CodeLastKey, "the last password or key cannot be removed")
}

// Keys lists the passwords and keys that unlock the container, by ID.
func (g Encryption) Keys(ctx context.Context) (found []KeyInfo, err error) {
	c := g.c
	err = c.view(ctx, func() error {
		rows, err := c.conn.QueryContext(ctx,
			"SELECT id, key_id, kdf, kdf_params, label, created_at FROM encryption_keys ORDER BY id")
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var k KeyInfo
			var id, keyID []byte
			var params, label sql.NullString
			var created int64
			if err := rows.Scan(&id, &keyID, &k.KDF, &params, &label, &created); err != nil {
				return err
			}
			if err := checkKeyRow(id, keyID, k.KDF, params, label); err != nil {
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
