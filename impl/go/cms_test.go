package amqhora_test

import (
	"context"
	"crypto"
	"crypto/x509"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

// The test PKI of spec/fixtures/cms (scripts/cms-fixtures/main.go).

func fixture(t *testing.T, path string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("..", "..", "spec", "fixtures", "cms", path))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func fixtureCert(t *testing.T, name string) *x509.Certificate {
	t.Helper()
	return must[*x509.Certificate](t)(x509.ParseCertificate(fixture(t, "certs/"+name+".der")))
}

func fixtureKey(t *testing.T, name string) crypto.Signer {
	t.Helper()
	return must[any](t)(x509.ParsePKCS8PrivateKey(fixture(t, "keys/"+name+".pk8"))).(crypto.Signer)
}

// fixtureTime is when the fixtures' signer certificates are valid.
var fixtureTime = time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

// cmsContainer has the version the fixtures sign: file 1, version 0x65,
// "hello", as in conformance/cms.json.
func cmsContainer(t *testing.T) (*amqhora.Container, amqhora.ID, amqhora.ID) {
	t.Helper()
	ctx := context.Background()
	clock := &scriptedClock{ms: 1700000000000}
	file, version := amqhora.MustParseID("00000000000000000000000000000001"), amqhora.MustParseID("00000000000000000000000000000065")
	ids := &scriptedIDs{queue: []amqhora.ID{amqhora.MustParseID("ffffffffffffffffffffffffffffffff"), file, version}}
	for i := range 1000 { // for signatures
		ids.queue = append(ids.queue, amqhora.MustParseID(fmt.Sprintf("%032x", 0xc9+i)))
	}
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, amqhora.Memory, amqhora.WithClock(clock), amqhora.WithIDSource(ids)))
	t.Cleanup(func() { c.Close() })
	clock.ms += 1000
	must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	clock.ms += 1000
	must[amqhora.ID](t)(c.Write(ctx, file, []byte("hello"), "text/plain"))
	return c, file, version
}

func TestCMSKeySigner(t *testing.T) {
	ctx := context.Background()
	inter, root := fixtureCert(t, "intermediate"), fixtureCert(t, "root")
	for _, tc := range []struct {
		name string
		alg  amqhora.CMSAlgorithm
	}{{"signer-p256", amqhora.CMSECDSASHA256}, {"signer-rsa", amqhora.CMSRSAPSSSHA256}} {
		t.Run(tc.name, func(t *testing.T) {
			c, file, version := cmsContainer(t)
			leaf := fixtureCert(t, tc.name)
			s := must[amqhora.CMSSigner](t)(amqhora.NewKeyCMSSigner(fixtureKey(t, tc.name), []*x509.Certificate{leaf, inter}))
			if s.Algorithm() != tc.alg {
				t.Fatalf("algorithm %s, want %s", s.Algorithm(), tc.alg)
			}
			sid := must[amqhora.ID](t)(c.SignVersionCMS(ctx, file, version, s, "Jane", amqhora.CMSSignOptions{SigningTime: fixtureTime}))
			got := must[amqhora.Verification](t)(c.VerifyWith(ctx, sid, amqhora.VerifyOptions{Anchors: []*x509.Certificate{root}, Time: fixtureTime}))
			if got.Status != amqhora.SignatureValid {
				t.Fatalf("status %s", got.Status)
			}
			if !got.Signer.Equal(leaf) || len(got.Chain) != 3 || !got.Chain[1].Equal(inter) || !got.Chain[2].Equal(root) {
				t.Fatalf("signer or chain differ: %v", got.Chain)
			}
			if !got.SigningTime.Equal(fixtureTime) || !got.Timestamp.IsZero() || !got.ValidatedAt.Equal(fixtureTime) {
				t.Fatalf("times: signed %v, timestamp %v, validated %v", got.SigningTime, got.Timestamp, got.ValidatedAt)
			}
			// without anchors nothing is trusted
			if status := must[amqhora.SignatureStatus](t)(c.Verify(ctx, sid)); status != amqhora.SignatureUntrusted {
				t.Fatalf("Verify without anchors gives %s", status)
			}
			g := must[[]amqhora.Signature](t)(c.Signatures(ctx))
			if len(g) != 1 || g[0].Scheme != "cms" || g[0].PublicKey != nil {
				t.Fatalf("stored %+v", g)
			}
		})
	}
}

// failingSigner is an external signer that fails or returns a wrong
// signature.
type failingSigner struct {
	certs []*x509.Certificate
	alg   amqhora.CMSAlgorithm
	raw   []byte
	err   error
}

func (f failingSigner) Certificates() []*x509.Certificate { return f.certs }
func (f failingSigner) Algorithm() amqhora.CMSAlgorithm   { return f.alg }
func (f failingSigner) SignCMS(context.Context, []byte) ([]byte, error) {
	return f.raw, f.err
}

// A signer that fails, returns a wrong signature, or does not fit the profile
// leaves the container as it was.
func TestCMSSignerFailureChangesNothing(t *testing.T) {
	ctx := context.Background()
	c, file, version := cmsContainer(t)
	leaf, inter := fixtureCert(t, "signer-p256"), fixtureCert(t, "intermediate")
	pair := []*x509.Certificate{leaf, inter}
	refused := errors.New("the card was removed")
	nine := []*x509.Certificate{leaf, inter, fixtureCert(t, "root"), fixtureCert(t, "tsa"), fixtureCert(t, "tsa-root"),
		fixtureCert(t, "long-1"), fixtureCert(t, "long-2"), fixtureCert(t, "long-3"), fixtureCert(t, "long-4")}
	before := must[amqhora.Dump](t)(c.Dump(ctx))
	for name, s := range map[string]failingSigner{
		"signer fails":         {certs: pair, alg: amqhora.CMSECDSASHA256, err: refused},
		"wrong signature":      {certs: pair, alg: amqhora.CMSECDSASHA256, raw: []byte{0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01}},
		"no certificates":      {alg: amqhora.CMSECDSASHA256, raw: []byte{1}},
		"RSA algorithm for EC": {certs: pair, alg: amqhora.CMSRSAPSSSHA256, raw: []byte{1}},
		"unknown algorithm":    {certs: pair, alg: "ecdsa-sha1", raw: []byte{1}},
		"9 certificates":       {certs: nine, alg: amqhora.CMSECDSASHA256, raw: []byte{1}},
		"a certificate twice":  {certs: []*x509.Certificate{leaf, inter, inter}, alg: amqhora.CMSECDSASHA256, raw: []byte{1}},
	} {
		_, err := c.SignVersionCMS(ctx, file, version, s, "", amqhora.CMSSignOptions{})
		if err == nil {
			t.Fatalf("%s: signing succeeds", name)
		}
		if name == "signer fails" && !errors.Is(err, refused) {
			t.Fatalf("%s: %v", name, err)
		}
		var fe *amqhora.Error
		if errors.As(err, &fe) {
			t.Fatalf("%s: a format error code %s, not the language's error", name, fe.Code)
		}
		_, err = c.SignContainerCMS(ctx, s, "", amqhora.CMSSignOptions{})
		if err == nil {
			t.Fatalf("%s: signing the container succeeds", name)
		}
	}
	if after := must[amqhora.Dump](t)(c.Dump(ctx)); !reflect.DeepEqual(after, before) {
		t.Fatal("a failed signing changed the container")
	}
}

// A SignedData another program wrote: limits and damage give codes, never a
// panic; a timestamp shows in the result.
func TestCMSVerifyStored(t *testing.T) {
	ctx := context.Background()
	c, file, version := cmsContainer(t)
	anchors := amqhora.VerifyOptions{Anchors: []*x509.Certificate{fixtureCert(t, "root"), fixtureCert(t, "tsa-root")},
		Time: fixtureTime}
	store := func(der []byte) amqhora.ID {
		return must[amqhora.ID](t)(c.StoreCMS(ctx, &file, &version, der, ""))
	}
	ts := store(fixture(t, "signatures/timestamped.der"))
	got := must[amqhora.Verification](t)(c.VerifyWith(ctx, ts, anchors))
	genTime := time.Date(2024, 6, 1, 0, 0, 0, 0, time.UTC)
	if got.Status != amqhora.SignatureValid || !got.Timestamp.Equal(genTime) || !got.ValidatedAt.Equal(genTime) ||
		len(got.TSAChain) != 2 || got.TSAChain[0].Subject.CommonName != "Amqhora Test tsa" {
		t.Fatalf("timestamped: %+v", got)
	}
	// anchors without a time are the caller's mistake, not a code
	if _, err := c.VerifyWith(ctx, ts, amqhora.VerifyOptions{Anchors: anchors.Anchors}); err == nil {
		t.Fatal("anchors without a time")
	} else if errors.As(err, new(*amqhora.Error)) {
		t.Fatalf("anchors without a time give a code: %v", err)
	}
	p256 := fixture(t, "signatures/p256.der")
	for name, der := range map[string][]byte{
		"empty":          {},
		"one byte":       {0x30},
		"garbage":        []byte("not DER at all"),
		"trailing bytes": append(append([]byte(nil), p256...), 0),
		"65537 zeros":    make([]byte, 65537),
		"a cut length":   p256[:4],
	} {
		id := store(der)
		if _, err := c.VerifyWith(ctx, id, anchors); !errors.Is(err, amqhora.ErrCorrupt) {
			t.Fatalf("%s: %v", name, err)
		}
	}
	// every prefix of a valid SignedData is damaged
	for n := 0; n < len(p256); n += 7 {
		id := store(p256[:n])
		if _, err := c.VerifyWith(ctx, id, anchors); !errors.Is(err, amqhora.ErrCorrupt) {
			t.Fatalf("prefix of %d bytes: %v", n, err)
		}
	}
}

// blockingSigner signs with a key after running during, as a slow card or a
// remote service would.
type blockingSigner struct {
	amqhora.CMSSigner
	during func()
}

func (b blockingSigner) SignCMS(ctx context.Context, attrs []byte) ([]byte, error) {
	b.during()
	return b.CMSSigner.SignCMS(ctx, attrs)
}

// The signer runs without the write lock: another connection can write
// meanwhile. A change in between that fails a check of signing fails it.
func TestCMSSignerRunsWithoutWriteLock(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	defer c.Close()
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	version := must[amqhora.ID](t)(c.Write(ctx, file, []byte("hello"), "text/plain"))
	check(t, c.SetKeepCopies(ctx, file, amqhora.KeepAll))
	other := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer other.Close()
	key := must[amqhora.CMSSigner](t)(amqhora.NewKeyCMSSigner(fixtureKey(t, "signer-p256"),
		[]*x509.Certificate{fixtureCert(t, "signer-p256"), fixtureCert(t, "intermediate")}))
	write := func(f func(context.Context) error) func() {
		return func() {
			short, cancel := context.WithTimeout(ctx, 2*time.Second)
			defer cancel()
			if err := f(short); err != nil {
				t.Errorf("another connection cannot write while the signer runs: %v", err)
			}
		}
	}
	s := blockingSigner{key, write(func(ctx context.Context) error { return other.SetProperty(ctx, "k", "v") })}
	if _, err := c.SignVersionCMS(ctx, file, version, s, "", amqhora.CMSSignOptions{}); err != nil {
		t.Fatal(err)
	}
	// the version goes to the trash while the signer runs: the second pass fails
	s = blockingSigner{key, write(func(ctx context.Context) error {
		if _, err := other.Write(ctx, file, []byte("newer"), "text/plain"); err != nil {
			return err
		}
		return other.SoftDeleteVersion(ctx, file, version)
	})}
	before := len(must[[]amqhora.Signature](t)(c.Signatures(ctx)))
	if _, err := c.SignVersionCMS(ctx, file, version, s, "", amqhora.CMSSignOptions{}); !errors.Is(err, amqhora.ErrInTrash) {
		t.Fatalf("signing a version whose file went to the trash meanwhile: %v", err)
	}
	if after := len(must[[]amqhora.Signature](t)(c.Signatures(ctx))); after != before {
		t.Fatal("the signature was stored")
	}
}

// A timestamper that fails fails the signing, and nothing changes.
func TestCMSTimestamperFails(t *testing.T) {
	ctx := context.Background()
	c, file, version := cmsContainer(t)
	s := must[amqhora.CMSSigner](t)(amqhora.NewKeyCMSSigner(fixtureKey(t, "signer-p256"),
		[]*x509.Certificate{fixtureCert(t, "signer-p256"), fixtureCert(t, "intermediate")}))
	down := errors.New("the TSA is down")
	var asked []byte
	opts := amqhora.CMSSignOptions{Timestamp: func(_ context.Context, imprint []byte, h crypto.Hash) ([]byte, error) {
		asked = imprint
		if h != crypto.SHA256 {
			t.Errorf("imprint with %v", h)
		}
		return nil, down
	}}
	before := must[amqhora.Dump](t)(c.Dump(ctx))
	if _, err := c.SignVersionCMS(ctx, file, version, s, "", opts); !errors.Is(err, down) {
		t.Fatalf("got %v", err)
	}
	if len(asked) != 32 {
		t.Fatalf("imprint %x", asked)
	}
	if after := must[amqhora.Dump](t)(c.Dump(ctx)); !reflect.DeepEqual(after, before) {
		t.Fatal("a failed timestamp changed the container")
	}
}
