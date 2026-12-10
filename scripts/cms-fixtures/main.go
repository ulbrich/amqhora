// Command cms-fixtures writes the test PKI and the CMS signatures of
// spec/fixtures/cms, from which spec/Vectors.lean makes conformance/cms.json.
//
//	go run scripts/cms-fixtures/main.go spec/fixtures/cms
//
// Run it once; its output is committed. Keys and ECDSA signatures are random,
// so every run gives other bytes (and other conformance tests); nothing else
// changes. It uses only the standard library and builds the DER itself, apart
// from the library it checks (impl/go), so both are written independently.
//
// manifest.json describes every certificate and signature with the facts the
// Lean model needs (Cert and Cms in spec/Amqhora/Basic.lean).
package main

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"sort"
	"time"
)

// The payloads the conformance cases sign: version 0x65 of file 1 ("hello",
// written at 1700000002000), the same with another size, and the container
// with that one file, signed at 1700000003000. Vectors.lean checks that the
// model gives the same.
const (
	payloadVersion   = `{"blob_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","created_at":1700000002000,"media_type":"text/plain","node_id":"00000000-0000-0000-0000-000000000001","scope":"version","size":5,"version_id":"00000000-0000-0000-0000-000000000065"}`
	payloadTampered  = `{"blob_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","created_at":1700000002000,"media_type":"text/plain","node_id":"00000000-0000-0000-0000-000000000001","scope":"version","size":6,"version_id":"00000000-0000-0000-0000-000000000065"}`
	payloadContainer = `{"container_id":"ffffffff-ffff-ffff-ffff-ffffffffffff","files":[{"blob_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824","node_id":"00000000-0000-0000-0000-000000000001","version_id":"00000000-0000-0000-0000-000000000065"}],"scope":"container","signed_at":1700000003000}`
)

var payloads = map[string]string{"version": payloadVersion, "tampered": payloadTampered, "container": payloadContainer}

var (
	oidData           = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 7, 1}
	oidSignedData     = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 7, 2}
	oidContentType    = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 3}
	oidMessageDigest  = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 4}
	oidSigningTime    = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 5}
	oidSigningCertV2  = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 16, 2, 47}
	oidTimeStampToken = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 16, 2, 14}
	oidTSTInfo        = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 16, 1, 4}
	oidSHA1           = asn1.ObjectIdentifier{1, 3, 14, 3, 2, 26}
	oidSHA256         = asn1.ObjectIdentifier{2, 16, 840, 1, 101, 3, 4, 2, 1}
	oidSHA384         = asn1.ObjectIdentifier{2, 16, 840, 1, 101, 3, 4, 2, 2}
	oidECDSASHA1      = asn1.ObjectIdentifier{1, 2, 840, 10045, 4, 1}
	oidECDSASHA256    = asn1.ObjectIdentifier{1, 2, 840, 10045, 4, 3, 2}
	oidECDSASHA384    = asn1.ObjectIdentifier{1, 2, 840, 10045, 4, 3, 3}
	oidRSASHA256      = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 1, 11}
	oidRSAPSS         = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 1, 10}
	oidMGF1           = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 1, 8}
	oidPadding        = asn1.ObjectIdentifier{2, 999, 1} // an attribute verifiers ignore
	oidTSAPolicy      = asn1.ObjectIdentifier{2, 999, 2}
)

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

// ---------------------------------------------------------------------------
// DER

func tlv(tag byte, parts ...[]byte) []byte {
	content := bytes.Join(parts, nil)
	n := len(content)
	var out []byte
	switch {
	case n < 0x80:
		out = []byte{tag, byte(n)}
	case n < 0x100:
		out = []byte{tag, 0x81, byte(n)}
	case n < 0x10000:
		out = []byte{tag, 0x82, byte(n >> 8), byte(n)}
	default:
		out = []byte{tag, 0x83, byte(n >> 16), byte(n >> 8), byte(n)}
	}
	return append(out, content...)
}

func seq(parts ...[]byte) []byte { return tlv(0x30, parts...) }

// setOf sorts its elements as DER requires (X.690 11.6).
func setOf(parts ...[]byte) []byte { return tlv(0x31, sortDER(parts)...) }

func sortDER(parts [][]byte) [][]byte {
	s := append([][]byte(nil), parts...)
	sort.SliceStable(s, func(i, j int) bool { return derLess(s[i], s[j]) })
	return s
}

// derLess compares as X.690 11.6 says: as octet strings, the shorter padded
// with zero octets at its end.
func derLess(a, b []byte) bool {
	for i := 0; i < len(a) || i < len(b); i++ {
		var x, y byte
		if i < len(a) {
			x = a[i]
		}
		if i < len(b) {
			y = b[i]
		}
		if x != y {
			return x < y
		}
	}
	return len(a) < len(b)
}

func oid(o asn1.ObjectIdentifier) []byte { return must(asn1.Marshal(o)) }
func octets(b []byte) []byte             { return tlv(0x04, b) }
func integer(n int64) []byte             { return must(asn1.Marshal(n)) }
func algID(o asn1.ObjectIdentifier) []byte {
	return seq(oid(o))
}
func algIDNull(o asn1.ObjectIdentifier) []byte { return seq(oid(o), []byte{0x05, 0x00}) }
func attr(o asn1.ObjectIdentifier, values ...[]byte) []byte {
	return seq(oid(o), setOf(values...))
}

// ---------------------------------------------------------------------------
// The PKI

type certInfo struct {
	Name         string `json:"name"`
	Subject      string `json:"subject"`
	Issuer       string `json:"issuer"`
	Key          int    `json:"key"`
	SignedBy     int    `json:"signed_by"`
	CA           bool   `json:"ca"`
	PathLen      *int   `json:"path_len"`
	CertSign     bool   `json:"cert_sign"`
	DocSign      bool   `json:"doc_sign"`
	TimeStamping bool   `json:"time_stamping"`
	UnknownCrit  bool   `json:"unknown_critical"`
	NotBefore    int64  `json:"not_before"`
	NotAfter     int64  `json:"not_after"`
	cert         *x509.Certificate
	key          crypto.Signer
	keyNumber    int
}

type pki struct {
	dir    string
	certs  []*certInfo
	byName map[string]*certInfo
	serial int64
}

func day(y, m, d int) time.Time { return time.Date(y, time.Month(m), d, 0, 0, 0, 0, time.UTC) }

type certSpec struct {
	name, issuer string // issuer "" for a self-signed root
	key          string // "p256", "p384", "rsa"
	ca           bool
	pathLen      int // -1: none
	usage        x509.KeyUsage
	ext          []x509.ExtKeyUsage
	from, to     time.Time
	critical     bool // a critical extension verifiers do not know
}

func (p *pki) add(s certSpec) *certInfo {
	var key crypto.Signer
	switch s.key {
	case "p256":
		key = must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	case "p384":
		key = must(ecdsa.GenerateKey(elliptic.P384(), rand.Reader))
	case "rsa":
		key = must(rsa.GenerateKey(rand.Reader, 2048))
	}
	p.serial++
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(p.serial),
		Subject:               pkix.Name{CommonName: "Amqhora Test " + s.name},
		NotBefore:             s.from,
		NotAfter:              s.to,
		KeyUsage:              s.usage,
		ExtKeyUsage:           s.ext,
		BasicConstraintsValid: s.ca,
		IsCA:                  s.ca,
	}
	if s.critical {
		tmpl.ExtraExtensions = []pkix.Extension{{Id: asn1.ObjectIdentifier{2, 999, 3}, Critical: true, Value: []byte{0x05, 0x00}}}
	}
	if s.ca && s.pathLen >= 0 {
		tmpl.MaxPathLen, tmpl.MaxPathLenZero = s.pathLen, s.pathLen == 0
	} else if s.ca {
		tmpl.MaxPathLen = -1
	}
	parent, signer := tmpl, key
	info := &certInfo{Name: s.name, key: key, keyNumber: len(p.certs) + 1}
	if s.issuer != "" {
		iss := p.byName[s.issuer]
		parent, signer = iss.cert, iss.key
		info.SignedBy = iss.keyNumber
	} else {
		info.SignedBy = info.keyNumber
	}
	der := must(x509.CreateCertificate(rand.Reader, tmpl, parent, key.Public(), signer))
	info.cert = must(x509.ParseCertificate(der))
	info.Subject = info.cert.Subject.CommonName
	info.Issuer = info.cert.Issuer.CommonName
	info.Key = info.keyNumber
	info.CA = s.ca
	if s.ca && s.pathLen >= 0 {
		n := s.pathLen
		info.PathLen = &n
	}
	info.CertSign = s.usage&x509.KeyUsageCertSign != 0
	info.DocSign = s.usage&(x509.KeyUsageDigitalSignature|x509.KeyUsageContentCommitment) != 0
	for _, e := range s.ext {
		info.TimeStamping = info.TimeStamping || e == x509.ExtKeyUsageTimeStamping
	}
	info.UnknownCrit = s.critical
	info.NotBefore, info.NotAfter = s.from.UnixMilli(), s.to.UnixMilli()
	p.certs = append(p.certs, info)
	p.byName[s.name] = info
	write(filepath.Join(p.dir, "certs", s.name+".der"), der)
	return info
}

func write(path string, b []byte) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		panic(err)
	}
	if err := os.WriteFile(path, b, 0o644); err != nil {
		panic(err)
	}
}

// ---------------------------------------------------------------------------
// CMS

type hashAlg struct {
	h   crypto.Hash
	oid asn1.ObjectIdentifier
}

var (
	sha1Alg   = hashAlg{crypto.SHA1, oidSHA1}
	sha256Alg = hashAlg{crypto.SHA256, oidSHA256}
	sha384Alg = hashAlg{crypto.SHA384, oidSHA384}
)

func digest(h crypto.Hash, b []byte) []byte {
	w := h.New()
	w.Write(b)
	return w.Sum(nil)
}

// signerSpec is everything one SignerInfo is made of, with the knobs that
// make the broken fixtures.
type signerSpec struct {
	signer      *certInfo
	hash        hashAlg
	alg         string // ecdsa, ecdsa-sha1, rsa-pkcs1, rsa-pss
	payload     string
	signingTime *time.Time
	noAttrs     bool   // sign the payload's hash directly, without signed attributes
	noESS       bool   // leave out signing-certificate-v2
	digest      []byte // replaces the message digest
	essCert     *certInfo
	padding     int // an extra signed attribute with this many bytes
	flipSig     bool
	timestamp   func(sig []byte) []byte // the unsigned attribute's token
}

type built struct {
	signerInfo []byte
	attrs      []byte // the DER signed, SET OF
	raw        []byte // the signature value
	token      []byte // the timestamp token, if any
}

func sigAlgID(alg string, h hashAlg) []byte {
	switch alg {
	case "ecdsa":
		if h.h == crypto.SHA384 {
			return algID(oidECDSASHA384)
		}
		return algID(oidECDSASHA256)
	case "ecdsa-sha1":
		return algID(oidECDSASHA1)
	case "rsa-pkcs1":
		return algIDNull(oidRSASHA256)
	case "rsa-pss":
		params := seq(
			tlv(0xa0, algIDNull(oidSHA256)),
			tlv(0xa1, seq(oid(oidMGF1), algIDNull(oidSHA256))),
			tlv(0xa2, integer(32)))
		return seq(oid(oidRSAPSS), params)
	}
	panic(alg)
}

func rawSign(key crypto.Signer, alg string, h crypto.Hash, msg []byte) []byte {
	d := digest(h, msg)
	switch alg {
	case "rsa-pss":
		return must(rsa.SignPSS(rand.Reader, key.(*rsa.PrivateKey), h, d, &rsa.PSSOptions{SaltLength: rsa.PSSSaltLengthEqualsHash}))
	case "rsa-pkcs1":
		return must(rsa.SignPKCS1v15(rand.Reader, key.(*rsa.PrivateKey), h, d))
	default:
		return must(ecdsa.SignASN1(rand.Reader, key.(*ecdsa.PrivateKey), d))
	}
}

func essCertV2(c *certInfo) []byte {
	sum := sha256.Sum256(c.cert.Raw)
	return seq(seq(seq(octets(sum[:]))))
}

func signedAttrs(s signerSpec, contentType asn1.ObjectIdentifier, content []byte) []byte {
	md := digest(s.hash.h, content)
	if s.digest != nil {
		md = s.digest
	}
	ess := s.signer
	if s.essCert != nil {
		ess = s.essCert
	}
	attrs := [][]byte{
		attr(oidContentType, oid(contentType)),
		attr(oidMessageDigest, octets(md)),
	}
	if !s.noESS {
		attrs = append(attrs, attr(oidSigningCertV2, essCertV2(ess)))
	}
	if s.signingTime != nil {
		attrs = append(attrs, attr(oidSigningTime, must(asn1.Marshal(s.signingTime.UTC()))))
	}
	if s.padding > 0 {
		attrs = append(attrs, attr(oidPadding, octets(make([]byte, s.padding))))
	}
	return setOf(attrs...)
}

func issuerAndSerial(c *x509.Certificate) []byte {
	return seq(c.RawIssuer, must(asn1.Marshal(c.SerialNumber)))
}

func buildSignerInfo(s signerSpec, contentType asn1.ObjectIdentifier, content []byte) built {
	var b built
	var parts [][]byte
	parts = append(parts, integer(1), issuerAndSerial(s.signer.cert), algID(s.hash.oid))
	if s.noAttrs {
		b.raw = rawSign(s.signer.key, s.alg, s.hash.h, content)
	} else {
		b.attrs = signedAttrs(s, contentType, content)
		b.raw = rawSign(s.signer.key, s.alg, s.hash.h, b.attrs)
		implicit := append([]byte{0xa0}, b.attrs[1:]...)
		parts = append(parts, implicit)
	}
	sig := append([]byte(nil), b.raw...)
	if s.flipSig {
		sig[len(sig)/2] ^= 0x01
	}
	parts = append(parts, sigAlgID(s.alg, s.hash), octets(sig))
	if s.timestamp != nil {
		token := s.timestamp(sig)
		b.token = token
		parts = append(parts, tlv(0xa1, attr(oidTimeStampToken, token)))
	}
	b.signerInfo = seq(parts...)
	return b
}

func certDERs(certs []*certInfo) [][]byte {
	ders := make([][]byte, len(certs))
	for i, c := range certs {
		ders[i] = c.cert.Raw
	}
	return ders
}

func certSet(certs []*certInfo) ([]byte, []string) {
	ders := make([][]byte, len(certs))
	for i, c := range certs {
		ders[i] = c.cert.Raw
	}
	sorted := sortDER(ders)
	var names []string
	for _, d := range sorted {
		for _, c := range certs {
			if bytes.Equal(c.cert.Raw, d) {
				names = append(names, c.Name)
				break
			}
		}
	}
	return tlv(0xa0, sorted...), names
}

// signedData is a ContentInfo with a detached SignedData of version 1.
func signedData(digestAlgs [][]byte, certs []byte, signerInfos ...[]byte) []byte {
	sd := seq(integer(1), setOf(digestAlgs...), seq(oid(oidData)), certs, setOf(signerInfos...))
	return seq(oid(oidSignedData), tlv(0xa0, sd))
}

// timestampToken is an RFC 3161 token from tsa over sig at genTime.
func timestampToken(tsa *certInfo, certs []*certInfo, sig []byte, genTime time.Time, imprintOf []byte) []byte {
	if imprintOf == nil {
		imprintOf = sig
	}
	imprint := sha256.Sum256(imprintOf)
	tst := seq(integer(1), oid(oidTSAPolicy), seq(algID(oidSHA256), octets(imprint[:])), integer(7),
		must(asn1.MarshalWithParams(genTime.UTC(), "generalized")))
	si := buildSignerInfo(signerSpec{signer: tsa, hash: sha256Alg, alg: "ecdsa"}, oidTSTInfo, tst)
	set, _ := certSet(certs)
	sd := seq(integer(3), setOf(algID(oidSHA256)), seq(oid(oidTSTInfo), tlv(0xa0, octets(tst))), set,
		setOf(si.signerInfo))
	return seq(oid(oidSignedData), tlv(0xa0, sd))
}

// ---------------------------------------------------------------------------
// The fixtures

type tsInfo struct {
	Decodes   bool     `json:"decodes"`
	InProfile bool     `json:"in_profile"`
	OK        bool     `json:"ok"`
	Certs     []string `json:"certs"`
	Signer    string   `json:"signer"`
	GenTime   int64    `json:"gen_time"`
}

type buildInfo struct {
	Certificates []string `json:"certificates"`
	Algorithm    string   `json:"algorithm"`
	SigningTime  *int64   `json:"signing_time"`
	RawSignature string   `json:"raw_signature"`
	// what the timestamper returns for the signature value (CAdES-T)
	TimestampToken *string `json:"timestamp_token"`
}

type sigInfo struct {
	Name      string     `json:"name"`
	What      string     `json:"what"`
	Size      int        `json:"size"`
	Decodes   bool       `json:"decodes"`
	InProfile bool       `json:"in_profile"`
	Certs     []string   `json:"certs"`
	Signer    string     `json:"signer"`
	Attests   string     `json:"attests"`
	SigOK     bool       `json:"sig_ok"`
	Timestamp *tsInfo    `json:"timestamp"`
	Build     *buildInfo `json:"build"`
}

type fixture struct {
	name, what string
	spec       signerSpec
	certs      []*certInfo
	attests    string // a key of payloads, or ""
	sigOK      bool
	inProfile  bool
	extra      *signerSpec // a second SignerInfo
	ts         *tsInfo
	build      *buildInfo // filled in for fixtures the library must reproduce
	mutate     func([]byte) []byte
	decodes    bool
	badCert    bool
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: go run scripts/cms-fixtures/main.go <output directory>")
		os.Exit(2)
	}
	dir := os.Args[1]
	for _, sub := range []string{"certs", "signatures", "keys"} {
		if err := os.RemoveAll(filepath.Join(dir, sub)); err != nil {
			panic(err)
		}
	}
	p := &pki{dir: dir, byName: map[string]*certInfo{}}
	caUsage := x509.KeyUsageCertSign | x509.KeyUsageCRLSign
	docUsage := x509.KeyUsageDigitalSignature | x509.KeyUsageContentCommitment
	y2020, y2040 := day(2020, 1, 1), day(2040, 1, 1)
	y2023, y2030 := day(2023, 1, 1), day(2030, 1, 1)
	p.add(certSpec{name: "root", key: "p256", ca: true, pathLen: -1, usage: caUsage, from: y2020, to: y2040})
	p.add(certSpec{name: "intermediate", issuer: "root", key: "p256", ca: true, pathLen: -1, usage: caUsage, from: y2020, to: y2040})
	leaf := func(name, issuer, key string, usage x509.KeyUsage, from, to time.Time) *certInfo {
		return p.add(certSpec{name: name, issuer: issuer, key: key, pathLen: -1, usage: usage, from: from, to: to})
	}
	ec := leaf("signer-p256", "intermediate", "p256", docUsage, y2023, y2030)
	p384 := leaf("signer-p384", "intermediate", "p384", docUsage, y2023, y2030)
	rsaLeaf := leaf("signer-rsa", "intermediate", "rsa", docUsage, y2023, y2030)
	expired := leaf("signer-expired", "intermediate", "p256", docUsage, y2023, day(2025, 1, 1))
	future := leaf("signer-not-yet-valid", "intermediate", "p256", docUsage, day(2027, 1, 1), y2030)
	ku := leaf("signer-key-agreement", "intermediate", "p256", x509.KeyUsageKeyAgreement, y2023, y2030)
	critical := p.add(certSpec{name: "signer-critical-extension", issuer: "intermediate", key: "p256", pathLen: -1,
		usage: docUsage, from: y2023, to: y2030, critical: true})
	// a path of 6 certificates (signer, 4 intermediates, root) and one of 7
	prev := "root"
	for i := 1; i <= 5; i++ {
		name := fmt.Sprintf("long-%d", i)
		p.add(certSpec{name: name, issuer: prev, key: "p256", ca: true, pathLen: -1, usage: caUsage, from: y2020, to: y2040})
		prev = name
	}
	chain6 := leaf("signer-chain-6", "long-4", "p256", docUsage, y2023, y2030)
	chain7 := leaf("signer-chain-7", "long-5", "p256", docUsage, y2023, y2030)
	// pathLenConstraint 0 with an intermediate below it
	p.add(certSpec{name: "path-len-0", issuer: "root", key: "p256", ca: true, pathLen: 0, usage: caUsage, from: y2020, to: y2040})
	p.add(certSpec{name: "below-path-len-0", issuer: "path-len-0", key: "p256", ca: true, pathLen: -1, usage: caUsage, from: y2020, to: y2040})
	pathLen := leaf("signer-path-len", "below-path-len-0", "p256", docUsage, y2023, y2030)
	// the timestamp authority, under a root of its own
	p.add(certSpec{name: "tsa-root", key: "p256", ca: true, pathLen: -1, usage: caUsage, from: y2020, to: y2040})
	tsa := p.add(certSpec{name: "tsa", issuer: "tsa-root", key: "p256", pathLen: -1, usage: x509.KeyUsageDigitalSignature,
		ext: []x509.ExtKeyUsage{x509.ExtKeyUsageTimeStamping}, from: y2020, to: y2040})
	p.add(certSpec{name: "other-root", key: "p256", ca: true, pathLen: -1, usage: caUsage, from: y2020, to: y2040})
	c := p.byName
	inter := c["intermediate"]
	longs := []*certInfo{c["long-1"], c["long-2"], c["long-3"], c["long-4"], c["long-5"]}

	for _, k := range []*certInfo{ec, rsaLeaf} {
		write(filepath.Join(dir, "keys", k.Name+".pk8"), must(x509.MarshalPKCS8PrivateKey(k.key)))
	}

	genGood, genLate := day(2024, 6, 1), day(2025, 6, 1)
	signTime := time.UnixMilli(1700000003000).UTC()
	tsaOnly := []*certInfo{tsa}
	tsWith := func(gen time.Time, imprintOf []byte, certs []*certInfo, cut int) func([]byte) []byte {
		return func(sig []byte) []byte {
			t := timestampToken(tsa, certs, sig, gen, imprintOf)
			return t[:len(t)-cut]
		}
	}
	ts := func(gen time.Time, imprintOf []byte) func([]byte) []byte { return tsWith(gen, imprintOf, tsaOnly, 0) }
	tsFactsWith := func(ok bool, gen time.Time, certs []*certInfo) *tsInfo {
		_, names := certSet(certs)
		return &tsInfo{Decodes: true, InProfile: true, OK: ok, Certs: names, Signer: "tsa", GenTime: gen.UnixMilli()}
	}
	tsFacts := func(ok bool, gen time.Time) *tsInfo { return tsFactsWith(ok, gen, tsaOnly) }
	nineForTSA := append([]*certInfo{tsa, c["tsa-root"], c["other-root"], inter}, longs...)
	v := func(s *certInfo) signerSpec {
		return signerSpec{signer: s, hash: sha256Alg, alg: "ecdsa", payload: payloadVersion}
	}
	ok := func(f fixture) fixture {
		f.sigOK, f.inProfile, f.decodes = true, true, true
		if f.attests == "" {
			f.attests = "version"
		}
		return f
	}
	pair := []*certInfo{ec, inter}
	fixtures := []fixture{
		ok(fixture{name: "p256", what: "ECDSA P-256 with SHA-256, built by the library",
			spec: v(ec), certs: pair, build: &buildInfo{Algorithm: "ecdsa-sha256"}}),
		ok(fixture{name: "p384", what: "ECDSA P-384 with SHA-384, built by the library",
			spec:  signerSpec{signer: p384, hash: sha384Alg, alg: "ecdsa", payload: payloadVersion},
			certs: []*certInfo{p384, inter}, build: &buildInfo{Algorithm: "ecdsa-sha384"}}),
		ok(fixture{name: "rsa-pss", what: "RSA-PSS with SHA-256, built by the library",
			spec:  signerSpec{signer: rsaLeaf, hash: sha256Alg, alg: "rsa-pss", payload: payloadVersion},
			certs: []*certInfo{rsaLeaf, inter}, build: &buildInfo{Algorithm: "rsa-pss-sha256"}}),
		ok(fixture{name: "rsa-pkcs1", what: "RSA PKCS #1 v1.5 with SHA-256, built by the library",
			spec:  signerSpec{signer: rsaLeaf, hash: sha256Alg, alg: "rsa-pkcs1", payload: payloadVersion},
			certs: []*certInfo{rsaLeaf, inter}, build: &buildInfo{Algorithm: "rsa-pkcs1-sha256"}}),
		ok(fixture{name: "container", what: "The container, with a signing time, built by the library",
			spec:  signerSpec{signer: ec, hash: sha256Alg, alg: "ecdsa", payload: payloadContainer, signingTime: &signTime},
			certs: pair, attests: "container", build: &buildInfo{Algorithm: "ecdsa-sha256"}}),
		ok(fixture{name: "bad-signature", what: "One bit of the signature value flipped",
			spec: func() signerSpec { s := v(ec); s.flipSig = true; return s }(), certs: pair}),
		ok(fixture{name: "tampered-payload", what: "A correct signature of another payload (size 6)",
			spec: func() signerSpec { s := v(ec); s.payload = payloadTampered; return s }(), certs: pair,
			attests: "tampered"}),
		ok(fixture{name: "digest-mismatch", what: "message-digest holds 32 zero bytes, the signature over the attributes is correct",
			spec: func() signerSpec { s := v(ec); s.digest = make([]byte, 32); return s }(), certs: pair, attests: "-"}),
		ok(fixture{name: "wrong-signing-certificate", what: "signing-certificate-v2 names the intermediate",
			spec: func() signerSpec { s := v(ec); s.essCert = inter; return s }(), certs: pair}),
		ok(fixture{name: "expired", what: "The signer's certificate expired on 2025-01-01",
			spec: v(expired), certs: []*certInfo{expired, inter}}),
		ok(fixture{name: "not-yet-valid", what: "The signer's certificate is valid from 2027-01-01",
			spec: v(future), certs: []*certInfo{future, inter}}),
		ok(fixture{name: "key-usage", what: "The signer's certificate allows key agreement only",
			spec: v(ku), certs: []*certInfo{ku, inter}}),
		ok(fixture{name: "chain-6", what: "A path of 6 certificates: signer, 4 intermediates, root",
			spec: v(chain6), certs: append([]*certInfo{chain6}, longs[:4]...)}),
		ok(fixture{name: "chain-7", what: "A path of 7 certificates: signer, 5 intermediates, root",
			spec: v(chain7), certs: append([]*certInfo{chain7}, longs...)}),
		ok(fixture{name: "path-len", what: "An intermediate below one with pathLenConstraint 0",
			spec: v(pathLen), certs: []*certInfo{pathLen, c["below-path-len-0"], c["path-len-0"]}}),
		ok(fixture{name: "timestamped", what: "The expired signer, timestamped on 2024-06-01",
			spec:  func() signerSpec { s := v(expired); s.timestamp = ts(genGood, nil); return s }(),
			certs: []*certInfo{expired, inter}, ts: tsFacts(true, genGood)}),
		ok(fixture{name: "timestamped-late", what: "The expired signer, timestamped on 2025-06-01",
			spec:  func() signerSpec { s := v(expired); s.timestamp = ts(genLate, nil); return s }(),
			certs: []*certInfo{expired, inter}, ts: tsFacts(true, genLate)}),
		ok(fixture{name: "timestamp-wrong-imprint", what: "A timestamp token over other bytes",
			spec:  func() signerSpec { s := v(expired); s.timestamp = ts(genGood, []byte("other")); return s }(),
			certs: []*certInfo{expired, inter}, ts: tsFacts(false, genGood)}),
		ok(fixture{name: "certs-8", what: "8 certificates, the most allowed",
			spec: v(ec), certs: append([]*certInfo{ec, inter, tsa}, longs...)}),
		ok(fixture{name: "certs-9", what: "9 certificates, one too many",
			spec: v(ec), certs: append([]*certInfo{ec, inter, tsa, c["other-root"]}, longs...)}),
		ok(fixture{name: "size-65536", what: "65,536 bytes of DER, the most allowed (padded with a signed attribute)",
			spec: v(ec), certs: pair}),
		ok(fixture{name: "size-65537", what: "65,537 bytes of DER, one too many",
			spec: v(ec), certs: pair}),
		ok(fixture{name: "truncated", what: "The p256 signature without its last 10 bytes",
			spec: v(ec), certs: pair, mutate: func(b []byte) []byte { return b[:len(b)-10] }}),
		ok(fixture{name: "sha1", what: "SHA-1, outside the profile",
			spec: signerSpec{signer: ec, hash: sha1Alg, alg: "ecdsa-sha1", payload: payloadVersion}, certs: pair}),
		ok(fixture{name: "two-signers", what: "Two SignerInfos",
			spec: v(ec), certs: []*certInfo{ec, rsaLeaf, inter},
			extra: &signerSpec{signer: rsaLeaf, hash: sha256Alg, alg: "rsa-pss", payload: payloadVersion}}),
		ok(fixture{name: "no-signed-attributes", what: "The payload's hash signed directly, without signed attributes",
			spec: func() signerSpec { s := v(ec); s.noAttrs = true; return s }(), certs: pair}),
		ok(fixture{name: "no-signing-certificate", what: "Signed attributes without signing-certificate-v2",
			spec: func() signerSpec { s := v(ec); s.noESS = true; return s }(), certs: pair}),
		ok(fixture{name: "unparsable-certificate", what: "A certificate that is a SEQUENCE but no X.509 certificate",
			spec: v(ec), certs: pair, badCert: true}),
		ok(fixture{name: "critical-extension", what: "The signer's certificate has a critical extension no verifier knows",
			spec: v(critical), certs: []*certInfo{critical, inter}}),
		ok(fixture{name: "timestamp-built", what: "Built by the library with a timestamper (CAdES-T), token of 2025-06-01",
			spec: func() signerSpec { s := v(ec); s.timestamp = ts(genLate, nil); return s }(), certs: pair,
			ts: tsFacts(true, genLate), build: &buildInfo{Algorithm: "ecdsa-sha256"}}),
		ok(fixture{name: "timestamp-built-wrong-imprint", what: "A timestamper that stamps other bytes",
			spec: func() signerSpec { s := v(ec); s.timestamp = ts(genLate, []byte("other")); return s }(), certs: pair,
			ts: tsFacts(false, genLate), build: &buildInfo{Algorithm: "ecdsa-sha256"}}),
		ok(fixture{name: "timestamp-built-certs-9", what: "A timestamper whose token holds 9 certificates",
			spec:  func() signerSpec { s := v(ec); s.timestamp = tsWith(genLate, nil, nineForTSA, 0); return s }(),
			certs: pair, ts: tsFactsWith(true, genLate, nineForTSA), build: &buildInfo{Algorithm: "ecdsa-sha256"}}),
		ok(fixture{name: "timestamp-built-truncated", what: "A timestamper whose token lacks its last 10 bytes",
			spec:  func() signerSpec { s := v(ec); s.timestamp = tsWith(genLate, nil, tsaOnly, 10); return s }(),
			certs: pair, ts: &tsInfo{Signer: "tsa", Certs: []string{}, GenTime: genLate.UnixMilli()},
			build: &buildInfo{Algorithm: "ecdsa-sha256"}}),
	}
	_ = sha1.New
	var infos []sigInfo
	for _, f := range fixtures {
		info := sigInfo{Name: f.name, What: f.what, Decodes: f.decodes, InProfile: f.inProfile, Signer: f.spec.signer.Name,
			SigOK: f.sigOK, Timestamp: f.ts}
		if f.attests != "-" {
			info.Attests = f.attests
		}
		switch f.name {
		case "bad-signature", "wrong-signing-certificate":
			info.SigOK = false
		case "sha1", "two-signers", "no-signed-attributes", "no-signing-certificate":
			info.InProfile = false
		case "truncated", "unparsable-certificate", "timestamp-built-truncated":
			info.Decodes = false
		}
		var der []byte
		mk := func() {
			certs, names := certSet(f.certs)
			if f.badCert { // a SEQUENCE that is no certificate, after the others
				certs = tlv(0xa0, append(sortDER(certDERs(f.certs)), seq(integer(1)))...)
			}
			info.Certs = names
			si := buildSignerInfo(f.spec, oidData, []byte(f.spec.payload))
			infos := [][]byte{si.signerInfo}
			algs := [][]byte{algID(f.spec.hash.oid)}
			if f.extra != nil {
				infos = append(infos, buildSignerInfo(*f.extra, oidData, []byte(f.extra.payload)).signerInfo)
			}
			der = signedData(algs, certs, infos...)
			if f.build != nil {
				f.build.Certificates = nil
				if si.token != nil {
					h := hex.EncodeToString(si.token)
					f.build.TimestampToken = &h
				}
				for _, c := range f.certs {
					f.build.Certificates = append(f.build.Certificates, c.Name)
				}
				if f.spec.signingTime != nil {
					t := f.spec.signingTime.UnixMilli()
					f.build.SigningTime = &t
				}
				f.build.RawSignature = hex.EncodeToString(si.raw)
				info.Build = f.build
			}
		}
		mk()
		if want := map[string]int{"size-65536": 65536, "size-65537": 65537}[f.name]; want != 0 {
			// grow the padding attribute until the DER has exactly the size
			for f.spec.padding = want - len(der); ; {
				mk()
				if len(der) == want {
					break
				}
				f.spec.padding += want - len(der)
			}
		}
		if f.mutate != nil {
			der = f.mutate(der)
		}
		info.Size = len(der)
		write(filepath.Join(dir, "signatures", f.name+".der"), der)
		infos = append(infos, info)
	}
	var certs []*certInfo
	certs = append(certs, p.certs...)
	manifest := map[string]any{
		"generated_by": "scripts/cms-fixtures/main.go",
		"payloads":     payloads,
		"certs":        certs,
		"signatures":   infos,
	}
	out := must(json.MarshalIndent(manifest, "", "  "))
	write(filepath.Join(dir, "manifest.json"), append(out, '\n'))
	fmt.Printf("%d certificates, %d signatures in %s\n", len(p.certs), len(infos), dir)
}
