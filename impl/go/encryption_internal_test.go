package amqhora

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/crypto/chacha20poly1305"
)

func unhex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// TestCryptoVectors checks the primitives and Amqhora's sealing against
// conformance/crypto.json.
func TestCryptoVectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", "crypto.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v struct {
		HMAC []struct{ Key, Message, Mac string } `json:"hmac_sha256"`
		HKDF []struct {
			IKM, Salt, Info, OKM string
			Length               int
		} `json:"hkdf_sha256"`
		XChaCha []struct{ Key, Nonce, AAD, Plaintext, Ciphertext string } `json:"xchacha20poly1305"`
		Argon2  []struct {
			Password, Salt, Output string
			MemoryKiB              uint32 `json:"memory_kib"`
			Passes                 uint32
		} `json:"argon2id"`
		Amqhora struct {
			DataKey    string `json:"data_key"`
			KeyID      string `json:"key_id"`
			SealKey    string `json:"seal_key"`
			NameKey    string `json:"name_key"`
			ContentKey string `json:"content_key"`
			Name       string
			NameMac    string `json:"name_mac"`
			Content    string
			ContentMac string `json:"content_mac"`
			SealedName struct {
				Node, Nonce, Context, Sealed string
			} `json:"sealed_name"`
			WrappedKey struct {
				ID, Password, Salt, Kek, Nonce, Context, Wrapped string
				MemoryKiB                                        uint32 `json:"memory_kib"`
				Passes                                           uint32
			} `json:"wrapped_key"`
		}
	}
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	for _, c := range v.HMAC {
		if got := hex.EncodeToString(mac(unhex(t, c.Key), unhex(t, c.Message))); got != c.Mac {
			t.Errorf("HMAC: %s", got)
		}
	}
	for _, c := range v.XChaCha {
		a, err := chacha20poly1305.NewX(unhex(t, c.Key))
		if err != nil {
			t.Fatal(err)
		}
		if got := hex.EncodeToString(a.Seal(nil, unhex(t, c.Nonce), unhex(t, c.Plaintext), unhex(t, c.AAD))); got != c.Ciphertext {
			t.Errorf("XChaCha20-Poly1305: %s", got)
		}
	}
	for _, c := range v.Argon2 {
		p := argon2Params{MemoryKiB: c.MemoryKiB, Passes: c.Passes, Lanes: 1}
		if got := hex.EncodeToString(p.derive([]byte(c.Password), unhex(t, c.Salt))); got != c.Output {
			t.Errorf("Argon2id: %s", got)
		}
	}
	a := v.Amqhora
	var keyID [keyIDSize]byte
	copy(keyID[:], unhex(t, a.KeyID))
	key, err := newDataKey(keyID, unhex(t, a.DataKey))
	if err != nil {
		t.Fatal(err)
	}
	for got, want := range map[string]string{
		hex.EncodeToString(key.seal): a.SealKey, hex.EncodeToString(key.name): a.NameKey,
		hex.EncodeToString(key.content):                         a.ContentKey,
		hex.EncodeToString(mac(key.name, []byte(a.Name))):       a.NameMac,
		hex.EncodeToString(mac(key.content, []byte(a.Content))): a.ContentMac,
	} {
		if got != want {
			t.Errorf("got %s, want %s", got, want)
		}
	}
	sn := a.SealedName
	if got := sealContext("nodes.name", unhex(t, sn.Node)); !bytes.Equal(got, unhex(t, sn.Context)) {
		t.Errorf("context %x", got)
	}
	sealed, err := sealWith(bytes.NewReader(unhex(t, sn.Nonce)), key.seal, keyID, unhex(t, sn.Context), []byte(a.Name))
	if err != nil || hex.EncodeToString(sealed) != sn.Sealed {
		t.Errorf("sealed name %x %v", sealed, err)
	}
	if plain, err := openWith(key.seal, keyID, unhex(t, sn.Context), sealed); err != nil || string(plain) != a.Name {
		t.Errorf("opened %q %v", plain, err)
	}
	if _, err := openWith(key.seal, keyID, sealContext("nodes.name", make([]byte, 16)), sealed); err != errSealed {
		t.Errorf("a sealed name opens for another node: %v", err)
	}
	w := a.WrappedKey
	kek := argon2Params{MemoryKiB: w.MemoryKiB, Passes: w.Passes, Lanes: 1}.derive([]byte(w.Password), unhex(t, w.Salt))
	if hex.EncodeToString(kek) != w.Kek {
		t.Errorf("kek %x", kek)
	}
	wrapped, err := sealWith(bytes.NewReader(unhex(t, w.Nonce)), kek, keyID, sealContext("encryption_keys.wrapped_key", unhex(t, w.ID)), key.key)
	if err != nil || hex.EncodeToString(wrapped) != w.Wrapped {
		t.Errorf("wrapped key %x %v", wrapped, err)
	}
}

// keepingRandom fills buffers with non-zero bytes and remembers each.
type keepingRandom struct{ filled [][]byte }

func (r *keepingRandom) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = byte(i%251 + 1)
	}
	r.filled = append(r.filled, p)
	return len(p), nil
}

// A failed AddPassword or Rekey keeps the old key and wipes the new one.
func TestFailedKeyChangeWipesTheNewKey(t *testing.T) {
	ctx := context.Background()
	random := &keepingRandom{}
	c, err := Create(ctx, Memory, WithArgon2(8, 1), WithRandom(random))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	refuse := func(on bool) {
		t.Helper()
		query := "DROP TRIGGER IF EXISTS temp.refuse"
		if on {
			query = "CREATE TEMP TRIGGER refuse BEFORE INSERT ON main.encryption_keys BEGIN SELECT RAISE(ABORT, 'refused'); END"
		}
		if _, err := c.conn.ExecContext(ctx, query); err != nil {
			t.Fatal(err)
		}
	}
	// the data key is the first buffer the source fills that has its size
	newKey := func(from int) []byte {
		for _, b := range random.filled[from:] {
			if len(b) == DataKeySize {
				return b
			}
		}
		t.Fatal("no data key drawn")
		return nil
	}
	wiped := func(b []byte) bool { return bytes.Equal(b, make([]byte, len(b))) }

	refuse(true)
	from := len(random.filled)
	if _, err := c.Encryption().AddPassword(ctx, "pw", ""); err == nil {
		t.Fatal("AddPassword succeeded")
	}
	if c.key != nil || !wiped(newKey(from)) {
		t.Fatalf("after a failed first AddPassword: key %v, new key wiped %v", c.key != nil, wiped(newKey(from)))
	}

	refuse(false)
	if _, err := c.Encryption().AddPassword(ctx, "pw", ""); err != nil {
		t.Fatal(err)
	}
	old := c.key
	oldSecret := bytes.Clone(old.key)
	refuse(true)
	from = len(random.filled)
	if _, err := c.Encryption().RekeyWithPassword(ctx, "new", ""); err == nil {
		t.Fatal("Rekey succeeded")
	}
	if c.key != old || !bytes.Equal(old.key, oldSecret) || !wiped(newKey(from)) {
		t.Fatalf("after a failed Rekey: old key kept %v, new key wiped %v", c.key == old, wiped(newKey(from)))
	}

	refuse(false)
	if _, err := c.Encryption().RekeyWithPassword(ctx, "new", ""); err != nil {
		t.Fatal(err)
	}
	if c.key == old || !wiped(old.key) {
		t.Fatal("after a Rekey the old key is in use or not wiped")
	}
}
