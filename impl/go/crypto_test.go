package amqhora_test

import (
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// cryptoVectors are the published test vectors in conformance/crypto.json.
type cryptoVectors struct {
	Format  string `json:"format"`
	Ed25519 []struct {
		Source     string `json:"source"`
		PrivateKey string `json:"private_key"`
		PublicKey  string `json:"public_key"`
		Message    string `json:"message"`
		Signature  string `json:"signature"`
	} `json:"ed25519"`
}

func loadCryptoVectors(t *testing.T) cryptoVectors {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", "crypto.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v cryptoVectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if v.Format != "amqhora-crypto/1" {
		t.Fatalf("unknown format %q", v.Format)
	}
	return v
}

func unhex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestEd25519Vectors(t *testing.T) {
	v := loadCryptoVectors(t)
	if len(v.Ed25519) == 0 {
		t.Fatal("no vectors")
	}
	for _, c := range v.Ed25519 {
		key := ed25519.NewKeyFromSeed(unhex(t, c.PrivateKey))
		if got := hex.EncodeToString(key.Public().(ed25519.PublicKey)); got != c.PublicKey {
			t.Errorf("%s: public key %s", c.Source, got)
		}
		if got := hex.EncodeToString(ed25519.Sign(key, unhex(t, c.Message))); got != c.Signature {
			t.Errorf("%s: signature %s", c.Source, got)
		}
	}
}
