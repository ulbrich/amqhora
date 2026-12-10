package amqhora

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/x509"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/cryptobyte"
	cbasn1 "golang.org/x/crypto/cryptobyte/asn1"
)

func readFixture(t *testing.T, path string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("..", "..", "spec", "fixtures", "cms", path))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// The fixtures' certificates outside the certificate profile (README 2.10)
// decode; every other one is in it.
func TestCertificateProfileOfTheFixtures(t *testing.T) {
	outside := map[string]bool{"other-p521": true, "other-ed25519": true, "other-rsa-1024": true,
		"signer-serial-negative": true, "signer-serial-21-octets": true, "signer-v1": true}
	names, err := filepath.Glob(filepath.Join("..", "..", "spec", "fixtures", "cms", "certs", "*.der"))
	if err != nil || len(names) == 0 {
		t.Fatal("no fixtures", err)
	}
	for _, path := range names {
		name := strings.TrimSuffix(filepath.Base(path), ".der")
		_, err := parseCMSCertificate(readFixture(t, "certs/"+name+".der"))
		want := error(nil)
		if outside[name] {
			want = errProfile
		}
		if !errors.Is(err, want) && err != want {
			t.Errorf("%s: got %v, want %v", name, err, want)
		}
	}
}

func tlvOf(tag byte, content ...[]byte) []byte {
	var b cryptobyte.Builder
	b.AddASN1(cbasn1.Tag(tag), func(c *cryptobyte.Builder) {
		for _, x := range content {
			c.AddBytes(x)
		}
	})
	return b.BytesOrPanic()
}

// elementsOf splits DER content into its elements.
func elementsOf(t *testing.T, content []byte) [][]byte {
	t.Helper()
	in := cryptobyte.String(content)
	var out [][]byte
	for !in.Empty() {
		var e cryptobyte.String
		if !readAnyElement(&in, &e) {
			t.Fatal("bad DER")
		}
		out = append(out, e)
	}
	return out
}

func contentOf(t *testing.T, elem []byte) []byte {
	t.Helper()
	in := cryptobyte.String(elem)
	var c cryptobyte.String
	if !in.ReadAnyASN1(&c, new(cbasn1.Tag)) {
		t.Fatal("bad DER")
	}
	return c
}

// mutated is signer-p256 with its tbsCertificate fields (version, serial,
// signature, issuer, validity, subject, key, extensions) and outer
// signature algorithm changed; the signature no longer verifies, which the
// parser does not check.
func mutated(t *testing.T, change func(fields [][]byte, alg []byte) ([][]byte, []byte)) []byte {
	t.Helper()
	parts := elementsOf(t, contentOf(t, readFixture(t, "certs/signer-p256.der")))
	fields := elementsOf(t, contentOf(t, parts[0]))
	fields, alg := change(fields, parts[1])
	return tlvOf(0x30, tlvOf(0x30, fields...), alg, parts[2])
}

func TestCertificateDecodingAndProfile(t *testing.T) {
	validity := func(notBefore, notAfter []byte) func([][]byte, []byte) ([][]byte, []byte) {
		return func(f [][]byte, alg []byte) ([][]byte, []byte) {
			f[4] = tlvOf(0x30, notBefore, notAfter)
			return f, alg
		}
	}
	utc := func(s string) []byte { return tlvOf(0x17, []byte(s)) }
	gen := func(s string) []byte { return tlvOf(0x18, []byte(s)) }
	from := utc("230101000000Z")
	cases := []struct {
		name   string
		change func([][]byte, []byte) ([][]byte, []byte)
		want   error
		after  time.Time
	}{
		{"UTCTime 49 is 2049", validity(from, utc("491231235959Z")), nil, time.Date(2049, 12, 31, 23, 59, 59, 0, time.UTC)},
		{"UTCTime 50 is 1950", validity(from, utc("500101000000Z")), nil, time.Date(1950, 1, 1, 0, 0, 0, 0, time.UTC)},
		{"GeneralizedTime", validity(from, gen("20500601000000Z")), nil, time.Date(2050, 6, 1, 0, 0, 0, 0, time.UTC)},
		{"29 February 2028", validity(from, utc("280229000000Z")), nil, time.Date(2028, 2, 29, 0, 0, 0, 0, time.UTC)},
		{"29 February 2100", validity(from, gen("21000229000000Z")), errDecode, time.Time{}},
		{"30 February", validity(from, utc("300230000000Z")), errDecode, time.Time{}},
		{"second 60", validity(from, utc("300101000060Z")), errDecode, time.Time{}},
		{"a fraction of a second", validity(from, gen("20300101000000.5Z")), errDecode, time.Time{}},
		{"a time zone", validity(from, utc("300101000000+0100")), errDecode, time.Time{}},
		{"version 1 written out", func(f [][]byte, alg []byte) ([][]byte, []byte) {
			f[0] = tlvOf(0xa0, []byte{0x02, 0x01, 0x00})
			return f, alg
		}, errProfile, time.Time{}},
		{"version as a non-minimal INTEGER", func(f [][]byte, alg []byte) ([][]byte, []byte) {
			f[0] = tlvOf(0xa0, []byte{0x02, 0x02, 0x00, 0x02})
			return f, alg
		}, errDecode, time.Time{}},
		{"serial number 0", func(f [][]byte, alg []byte) ([][]byte, []byte) {
			f[1] = []byte{0x02, 0x01, 0x00}
			return f, alg
		}, errProfile, time.Time{}},
		{"a subject unique ID", func(f [][]byte, alg []byte) ([][]byte, []byte) {
			return append(f[:7:7], []byte{0x82, 0x02, 0x00, 0x01}, f[7]), alg
		}, errProfile, time.Time{}},
		{"an extension twice", func(f [][]byte, alg []byte) ([][]byte, []byte) {
			exts := elementsOf(t, contentOf(t, contentOf(t, f[7])))
			f[7] = tlvOf(0xa3, tlvOf(0x30, append(exts, exts[0])...))
			return f, alg
		}, errProfile, time.Time{}},
		{"no extensions in [3]", func(f [][]byte, alg []byte) ([][]byte, []byte) {
			f[7] = tlvOf(0xa3, tlvOf(0x30))
			return f, alg
		}, errDecode, time.Time{}},
		{"a name value with a tag of two octets", func(f [][]byte, alg []byte) ([][]byte, []byte) {
			f[5] = tlvOf(0x30, tlvOf(0x31, tlvOf(0x30, []byte{0x06, 0x03, 0x55, 0x04, 0x03}, []byte{0x1f, 0x20, 0x00})))
			return f, alg
		}, errDecode, time.Time{}},
		{"an outer signature algorithm unlike the inner", func(f [][]byte, _ []byte) ([][]byte, []byte) {
			return f, tlvOf(0x30, []byte{0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03})
		}, errProfile, time.Time{}},
	}
	for _, c := range cases {
		cert, err := parseCMSCertificate(mutated(t, c.change))
		if err != c.want {
			t.Errorf("%s: got %v, want %v", c.name, err, c.want)
			continue
		}
		if !c.after.IsZero() && !cert.NotAfter.Equal(c.after) {
			t.Errorf("%s: notAfter %v, want %v", c.name, cert.NotAfter, c.after)
		}
	}
}

// Of an anchor only its subject and key count; one whose key is outside the
// profile issues nothing.
func TestAnchorWithAKeyOutsideTheProfileIssuesNothing(t *testing.T) {
	leaf := must[*x509.Certificate](t)(parseCMSCertificate(readFixture(t, "certs/signer-p256.der")))
	anchor := must[*x509.Certificate](t)(x509.ParseCertificate(readFixture(t, "certs/intermediate.der")))
	if !issuedBy(leaf, anchor) {
		t.Fatal("the intermediate does not issue its leaf")
	}
	other := *anchor
	other.PublicKey = ed25519.PublicKey(make([]byte, ed25519.PublicKeySize))
	if issuedBy(leaf, &other) {
		t.Error("an anchor with an Ed25519 key issued a certificate")
	}
}

type certsSigner struct{ certs []*x509.Certificate }

func (s certsSigner) Certificates() []*x509.Certificate { return s.certs }
func (s certsSigner) Algorithm() CMSAlgorithm           { return CMSECDSASHA256 }
func (s certsSigner) SignCMS(context.Context, []byte) ([]byte, error) {
	return nil, errors.New("not used")
}

// A signer whose certificates are outside the profile is refused before it
// signs, even one crypto/x509 parses.
func TestSignerCertificatesOutsideTheProfile(t *testing.T) {
	cert := func(name string) *x509.Certificate {
		return must[*x509.Certificate](t)(x509.ParseCertificate(readFixture(t, "certs/"+name+".der")))
	}
	if _, err := cmsBuilder(certsSigner{[]*x509.Certificate{cert("signer-p256"), cert("intermediate")}},
		CMSSignOptions{}); err != nil {
		t.Fatal(err)
	}
	for _, other := range []string{"other-p521", "other-ed25519", "other-rsa-1024", "signer-serial-21-octets", "signer-v1"} {
		_, err := cmsBuilder(certsSigner{[]*x509.Certificate{cert("signer-p256"), cert(other)}}, CMSSignOptions{})
		if err == nil || !strings.Contains(err.Error(), "certificate profile") {
			t.Errorf("%s: %v", other, err)
		}
	}
	if !bytes.Equal(cert("signer-p256").Raw, readFixture(t, "certs/signer-p256.der")) {
		t.Fatal("fixture")
	}
}
