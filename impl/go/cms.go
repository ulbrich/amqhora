package amqhora

// CMS signatures (README 2.10): building a detached SignedData with an
// external signer, and verifying one against trust anchors and a time the
// caller gives. Parsing uses golang.org/x/crypto/cryptobyte, which reads DER
// strictly (definite, minimal lengths); certificates are read by the
// certificate profile (x509profile.go), not by crypto/x509.

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	_ "crypto/sha512" // SHA-384 and SHA-512
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"errors"
	"fmt"
	"math/big"
	"slices"
	"sort"
	"strconv"
	"time"

	"golang.org/x/crypto/cryptobyte"
	cbasn1 "golang.org/x/crypto/cryptobyte/asn1"
)

// Limits of a CMS signature (README 2.10 and R13).
const (
	maxCMSBytes   = 65536 // the DER of the SignedData, timestamp included
	maxCMSCerts   = 8     // certificates in a SignedData, and in its timestamp token
	maxChainCerts = 6     // a certification path, signer and anchor included
	minRSABits    = 2048
	maxRSABits    = 8192
)

// CMSAlgorithm is a signature algorithm of the CMS profile (README 2.10):
// the scheme and the hash, which is also the digest algorithm.
type CMSAlgorithm string

const (
	CMSECDSASHA256    CMSAlgorithm = "ecdsa-sha256"
	CMSECDSASHA384    CMSAlgorithm = "ecdsa-sha384"
	CMSECDSASHA512    CMSAlgorithm = "ecdsa-sha512"
	CMSRSAPKCS1SHA256 CMSAlgorithm = "rsa-pkcs1-sha256"
	CMSRSAPKCS1SHA384 CMSAlgorithm = "rsa-pkcs1-sha384"
	CMSRSAPKCS1SHA512 CMSAlgorithm = "rsa-pkcs1-sha512"
	CMSRSAPSSSHA256   CMSAlgorithm = "rsa-pss-sha256"
	CMSRSAPSSSHA384   CMSAlgorithm = "rsa-pss-sha384"
	CMSRSAPSSSHA512   CMSAlgorithm = "rsa-pss-sha512"
)

type sigKind int

const (
	kindECDSA sigKind = iota + 1
	kindPKCS1
	kindPSS
)

type cmsAlg struct {
	kind sigKind
	hash crypto.Hash
}

var cmsAlgorithms = map[CMSAlgorithm]cmsAlg{
	CMSECDSASHA256: {kindECDSA, crypto.SHA256}, CMSECDSASHA384: {kindECDSA, crypto.SHA384},
	CMSECDSASHA512: {kindECDSA, crypto.SHA512}, CMSRSAPKCS1SHA256: {kindPKCS1, crypto.SHA256},
	CMSRSAPKCS1SHA384: {kindPKCS1, crypto.SHA384}, CMSRSAPKCS1SHA512: {kindPKCS1, crypto.SHA512},
	CMSRSAPSSSHA256: {kindPSS, crypto.SHA256}, CMSRSAPSSSHA384: {kindPSS, crypto.SHA384},
	CMSRSAPSSSHA512: {kindPSS, crypto.SHA512},
}

// CMSSigner is an external signer: a smart card, an HSM or a remote signing
// service. The library builds the SignedData and asks it for one signature.
type CMSSigner interface {
	// Certificates returns the signer's certificate first, then the
	// intermediates to include (the root may be left out): at most 8, each
	// once.
	Certificates() []*x509.Certificate
	// Algorithm is the signature algorithm; it must fit the key of the
	// signer's certificate.
	Algorithm() CMSAlgorithm
	// SignCMS returns the signature over signedAttributes, the DER of the
	// signed attributes (a SET OF), as the algorithm defines it: the signer
	// hashes them. ECDSA signatures are DER (Ecdsa-Sig-Value). It runs
	// outside any transaction of the file (the checks of signing run before
	// it and again after it); the Container waits for it.
	SignCMS(ctx context.Context, signedAttributes []byte) ([]byte, error)
}

// CMSSignOptions are the optional parts of a CMS signature.
type CMSSignOptions struct {
	// SigningTime, if not zero, becomes the signing-time attribute (whole
	// seconds): what the signer claims, not a timestamp. The library adds
	// none of its own.
	SigningTime time.Time
	// Timestamp, if not nil, makes a CAdES-T signature: it gets the message
	// imprint (the hash of the signature value, with the signature's hash)
	// and returns an RFC 3161 timestamp token over it, e.g. from a TSA the
	// app asks over the network. The library checks the token as Verify
	// would (ErrInvalidTimestamp if it is bad) and stores it as the one
	// unsigned attribute. An error it returns fails the signing.
	Timestamp func(ctx context.Context, imprint []byte, hash crypto.Hash) ([]byte, error)
	// TSAAnchors, if any, are the anchors the TSA's certificate must have a
	// path to, valid at Time (needed with them).
	TSAAnchors []*x509.Certificate
	Time       time.Time
}

// SignVersionCMS signs one version of a file with CMS: it builds a detached
// SignedData (README 2.10) whose signature the external signer makes. The
// checks and errors are those of SignVersion. A signer that does not fit the
// profile, fails, or returns a signature that does not verify with its
// certificate gives a plain error, and nothing changes.
func (c *Container) SignVersionCMS(ctx context.Context, file, version ID, s CMSSigner, signer string,
	opts CMSSignOptions) (ID, error) {
	build, err := cmsBuilder(s, opts)
	if err != nil {
		return ID{}, err
	}
	return c.signVersion(ctx, file, version, signer, schemeCMS, nil, build)
}

// SignContainerCMS signs the whole container as it is now with CMS, as
// SignContainer does with Ed25519.
func (c *Container) SignContainerCMS(ctx context.Context, s CMSSigner, signer string, opts CMSSignOptions) (ID, error) {
	build, err := cmsBuilder(s, opts)
	if err != nil {
		return ID{}, err
	}
	return c.signContainer(ctx, signer, schemeCMS, nil, build)
}

// NewKeyCMSSigner is a CMSSigner with the private key in memory, for tests
// and simple use: ECDSA P-256 with SHA-256, P-384 with SHA-384, or RSA-PSS
// with SHA-256 (a salt as long as the hash). chain is the key's certificate
// first, then the intermediates.
func NewKeyCMSSigner(key crypto.Signer, chain []*x509.Certificate) (CMSSigner, error) {
	if key == nil || len(chain) == 0 || chain[0] == nil {
		return nil, errors.New("amqhora: a CMS signer needs a key and its certificate")
	}
	var alg CMSAlgorithm
	switch pub := key.Public().(type) {
	case *ecdsa.PublicKey:
		switch pub.Curve {
		case elliptic.P256():
			alg = CMSECDSASHA256
		case elliptic.P384():
			alg = CMSECDSASHA384
		}
	case *rsa.PublicKey:
		alg = CMSRSAPSSSHA256
	}
	if alg == "" {
		return nil, errors.New("amqhora: the CMS key is not ECDSA P-256, P-384 or RSA")
	}
	if pub, ok := chain[0].PublicKey.(interface{ Equal(crypto.PublicKey) bool }); !ok || !pub.Equal(key.Public()) {
		return nil, errors.New("amqhora: the first certificate is not the key's")
	}
	return keyCMSSigner{key: key, chain: slices.Clone(chain), alg: alg}, nil
}

type keyCMSSigner struct {
	key   crypto.Signer
	chain []*x509.Certificate
	alg   CMSAlgorithm
}

func (k keyCMSSigner) Certificates() []*x509.Certificate { return k.chain }
func (k keyCMSSigner) Algorithm() CMSAlgorithm           { return k.alg }

func (k keyCMSSigner) SignCMS(_ context.Context, signedAttributes []byte) ([]byte, error) {
	a := cmsAlgorithms[k.alg]
	var opts crypto.SignerOpts = a.hash
	if a.kind == kindPSS {
		opts = &rsa.PSSOptions{SaltLength: rsa.PSSSaltLengthEqualsHash, Hash: a.hash}
	}
	return k.key.Sign(rand.Reader, digest(a.hash, signedAttributes), opts)
}

// ---------------------------------------------------------------------------
// Building

// cmsBuilder checks the signer against the profile and returns what signs a
// payload with it.
func cmsBuilder(s CMSSigner, opts CMSSignOptions) (signFunc, error) {
	if s == nil {
		return nil, errors.New("amqhora: no CMS signer")
	}
	alg, ok := cmsAlgorithms[s.Algorithm()]
	if !ok {
		return nil, fmt.Errorf("amqhora: %q is not a CMS algorithm of the profile", s.Algorithm())
	}
	certs := slices.Clone(s.Certificates())
	if len(certs) == 0 || len(certs) > maxCMSCerts {
		return nil, fmt.Errorf("amqhora: a CMS signer needs 1 to %d certificates", maxCMSCerts)
	}
	for i, cert := range certs {
		if cert == nil {
			return nil, errors.New("amqhora: a CMS certificate is nil")
		}
		if _, err := parseCMSCertificate(cert.Raw); err != nil {
			return nil, fmt.Errorf("amqhora: CMS certificate %d is outside the certificate profile", i+1)
		}
		for _, other := range certs[:i] {
			if bytes.Equal(other.Raw, cert.Raw) {
				return nil, errors.New("amqhora: a CMS certificate is there twice")
			}
		}
	}
	if !keyFits(alg.kind, certs[0].PublicKey) {
		return nil, fmt.Errorf("amqhora: %s does not fit the signer's key", s.Algorithm())
	}
	if len(opts.TSAAnchors) > 0 && opts.Time.IsZero() {
		return nil, errors.New("amqhora: CMSSignOptions with TSA anchors needs a time")
	}
	opts.TSAAnchors = slices.Clone(opts.TSAAnchors)
	return func(ctx context.Context, payload []byte) ([]byte, error) {
		return buildCMS(ctx, s, alg, certs, payload, opts)
	}, nil
}

func buildCMS(ctx context.Context, s CMSSigner, alg cmsAlg, certs []*x509.Certificate, payload []byte,
	opts CMSSignOptions) ([]byte, error) {
	signingTime := opts.SigningTime
	leaf := certs[0]
	essHash := sha256.Sum256(leaf.Raw)
	attrs := [][]byte{
		attribute(oidContentType, derOID(oidData)),
		attribute(oidMessageDigest, derOctets(digest(alg.hash, payload))),
		attribute(oidSigningCertV2, derSeq(derSeq(derSeq(derOctets(essHash[:]))))),
	}
	if !signingTime.IsZero() {
		t, err := asn1.Marshal(signingTime.UTC().Truncate(time.Second))
		if err != nil {
			return nil, err
		}
		attrs = append(attrs, attribute(oidSigningTime, t))
	}
	signed := derSetOf(attrs...)
	raw, err := s.SignCMS(ctx, signed)
	if err != nil {
		return nil, err
	}
	if !verifyRaw(leaf.PublicKey, alg, signed, raw) {
		return nil, errors.New("amqhora: the CMS signer's signature does not verify with its certificate")
	}
	serial, err := asn1.Marshal(leaf.SerialNumber)
	if err != nil {
		return nil, err
	}
	var unsigned []byte
	if opts.Timestamp != nil {
		token, err := opts.Timestamp(ctx, digest(alg.hash, raw), alg.hash)
		if err != nil {
			return nil, err
		}
		if err := checkToken(token, raw, opts); err != nil {
			return nil, err
		}
		unsigned = derTLV(0xa1, attribute(oidTimeStampToken, token))
	}
	signerInfo := derSeq(derInt(1), derSeq(leaf.RawIssuer, serial), derSeq(derOID(hashOIDs[alg.hash])),
		append([]byte{0xa0}, signed[1:]...), sigAlgID(alg), derOctets(raw), unsigned)
	raws := make([][]byte, len(certs))
	for i, cert := range certs {
		raws[i] = cert.Raw
	}
	sd := derSeq(derInt(1), derSetOf(derSeq(derOID(hashOIDs[alg.hash]))), derSeq(derOID(oidData)),
		derTLV(0xa0, sortDER(raws)...), derSetOf(signerInfo))
	der := derSeq(derOID(oidSignedData), derTLV(0xa0, sd))
	if len(der) > maxCMSBytes {
		if unsigned != nil {
			return nil, fail(CodeInvalidTimestamp, "with the timestamp the SignedData would be longer than %d bytes", maxCMSBytes)
		}
		return nil, fmt.Errorf("amqhora: the SignedData would be longer than %d bytes", maxCMSBytes)
	}
	return der, nil
}

// checkToken checks a timestamp token over the signature value sig as
// Verify would: it decodes, holds at most maxCMSCerts certificates, is in
// the profile, verifies, and, with TSA anchors, the TSA's path reaches one,
// keeps the rules and is valid at opts.Time.
func checkToken(token, sig []byte, opts CMSSignOptions) error {
	bad := func(why string) error { return fail(CodeInvalidTimestamp, "the timestamp token %s", why) }
	sd, err := decodeContentInfo(token, true)
	if err != nil {
		return bad("does not decode")
	}
	if sd.nCerts > maxCMSCerts {
		return bad(fmt.Sprintf("has more than %d certificates", maxCMSCerts))
	}
	p, err := checkProfile(sd, true)
	if err != nil {
		return bad("is outside the profile")
	}
	if !p.verifies(sd.eContent) || !bytes.Equal(sd.tst.imprint, digest(p.imprintHash, sig)) {
		return bad("does not verify")
	}
	if len(opts.TSAAnchors) > 0 {
		path, ok := buildPath(opts.TSAAnchors, p.certs, p.leaf)
		if !ok || !pathAllowed(path, true) || pathTimeStatus(path, opts.Time) != "" {
			return bad("has no valid path to a TSA anchor")
		}
	}
	return nil
}

// sigAlgID is the signatureAlgorithm of a SignerInfo: ECDSA without
// parameters (RFC 5758), PKCS #1 v1.5 with NULL, PSS with its parameters
// spelled out (RFC 4055): the hash, MGF1 with the same hash, a salt as long
// as the hash.
func sigAlgID(a cmsAlg) []byte {
	switch a.kind {
	case kindECDSA:
		return derSeq(derOID(ecdsaOIDs[a.hash]))
	case kindPKCS1:
		return derSeq(derOID(rsaOIDs[a.hash]), derNull)
	}
	hash := derSeq(derOID(hashOIDs[a.hash]), derNull)
	params := derSeq(derTLV(0xa0, hash), derTLV(0xa1, derSeq(derOID(oidMGF1), hash)), derTLV(0xa2, derInt(int64(a.hash.Size()))))
	return derSeq(derOID(oidRSAPSS), params)
}

// ---------------------------------------------------------------------------
// DER

var derNull = []byte{0x05, 0x00}

func derTLV(tag byte, parts ...[]byte) []byte {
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

func derSeq(parts ...[]byte) []byte { return derTLV(0x30, parts...) }

// derSetOf sorts the elements as DER requires (X.690 11.6).
func derSetOf(parts ...[]byte) []byte { return derTLV(0x31, sortDER(parts)...) }

func sortDER(parts [][]byte) [][]byte {
	s := slices.Clone(parts)
	sort.SliceStable(s, func(i, j int) bool { return derLess(s[i], s[j]) })
	return s
}

// derLess compares as octet strings, the shorter padded with zero octets.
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

func derOID(o asn1.ObjectIdentifier) []byte {
	b, err := asn1.Marshal(o)
	if err != nil {
		panic(err)
	}
	return b
}

func derInt(n int64) []byte {
	b, err := asn1.Marshal(n)
	if err != nil {
		panic(err)
	}
	return b
}

func derOctets(b []byte) []byte { return derTLV(0x04, b) }

func attribute(o asn1.ObjectIdentifier, values ...[]byte) []byte {
	return derSeq(derOID(o), derSetOf(values...))
}

// ---------------------------------------------------------------------------
// Object identifiers

var (
	oidData           = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 7, 1}
	oidSignedData     = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 7, 2}
	oidContentType    = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 3}
	oidMessageDigest  = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 4}
	oidSigningTime    = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 5}
	oidSigningCertV2  = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 16, 2, 47}
	oidTimeStampToken = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 16, 2, 14}
	oidTSTInfo        = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 9, 16, 1, 4}
	oidRSA            = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 1, 1}
	oidRSAPSS         = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 1, 10}
	oidMGF1           = asn1.ObjectIdentifier{1, 2, 840, 113549, 1, 1, 8}

	hashOIDs = map[crypto.Hash]asn1.ObjectIdentifier{
		crypto.SHA256: {2, 16, 840, 1, 101, 3, 4, 2, 1},
		crypto.SHA384: {2, 16, 840, 1, 101, 3, 4, 2, 2},
		crypto.SHA512: {2, 16, 840, 1, 101, 3, 4, 2, 3},
	}
	ecdsaOIDs = map[crypto.Hash]asn1.ObjectIdentifier{
		crypto.SHA256: {1, 2, 840, 10045, 4, 3, 2},
		crypto.SHA384: {1, 2, 840, 10045, 4, 3, 3},
		crypto.SHA512: {1, 2, 840, 10045, 4, 3, 4},
	}
	rsaOIDs = map[crypto.Hash]asn1.ObjectIdentifier{
		crypto.SHA256: {1, 2, 840, 113549, 1, 1, 11},
		crypto.SHA384: {1, 2, 840, 113549, 1, 1, 12},
		crypto.SHA512: {1, 2, 840, 113549, 1, 1, 13},
	}

	// The extensions a certificate may mark critical: key usage, subject
	// alternative name, basic constraints, certificate policies, extended
	// key usage.
	knownCritical = []asn1.ObjectIdentifier{{2, 5, 29, 15}, {2, 5, 29, 17}, {2, 5, 29, 19}, {2, 5, 29, 32}, {2, 5, 29, 37}}
	oidKeyUsage   = asn1.ObjectIdentifier{2, 5, 29, 15}
)

func hashOf(oid asn1.ObjectIdentifier, table map[crypto.Hash]asn1.ObjectIdentifier) (crypto.Hash, bool) {
	for h, o := range table {
		if o.Equal(oid) {
			return h, true
		}
	}
	return 0, false
}

func digest(h crypto.Hash, b []byte) []byte {
	w := h.New()
	w.Write(b)
	return w.Sum(nil)
}

// ---------------------------------------------------------------------------
// Decoding: what does not decode is CORRUPT

type algorithmID struct {
	oid    asn1.ObjectIdentifier
	params []byte // the parameters' TLV; nil if absent
}

type cmsAttribute struct {
	oid    asn1.ObjectIdentifier
	values [][]byte // each value's TLV
}

type signerInfo struct {
	version   int64
	byIssuer  bool // sid is issuerAndSerialNumber
	issuer    []byte
	serial    *big.Int
	digestAlg algorithmID
	signedRaw []byte // the [0] signed attributes as stored; nil if absent
	signed    []cmsAttribute
	sigAlg    algorithmID
	signature []byte
	unsigned  []cmsAttribute
}

type signedData struct {
	version      int64
	digestAlgs   []algorithmID
	eContentType asn1.ObjectIdentifier
	eContent     []byte
	hasEContent  bool
	hasCertField bool
	certs        []*x509.Certificate
	otherChoices bool // certificate choices other than plain certificates
	certOutside  bool // a certificate outside the certificate profile
	nCerts       int
	hasCRLs      bool
	signers      []signerInfo
	tokens       []*signedData // the timestamp tokens in the first SignerInfo's unsigned attributes
	tst          *tstInfo      // a token's TSTInfo
}

type tstInfo struct {
	version    int64
	imprintAlg algorithmID
	imprint    []byte
	genTime    time.Time
}

var errDecode = errors.New("does not decode")

var (
	tagContext0  = cbasn1.Tag(0).ContextSpecific().Constructed()
	tagContext1  = cbasn1.Tag(1).ContextSpecific().Constructed()
	tagContext2  = cbasn1.Tag(2).ContextSpecific().Constructed()
	tagContext3  = cbasn1.Tag(3).ContextSpecific().Constructed()
	tagContext0P = cbasn1.Tag(0).ContextSpecific()
)

func decodeContentInfo(der []byte, token bool) (*signedData, error) {
	in := cryptobyte.String(der)
	var ci, content, sdIn cryptobyte.String
	var ct asn1.ObjectIdentifier
	if !in.ReadASN1(&ci, cbasn1.SEQUENCE) || !in.Empty() || !ci.ReadASN1ObjectIdentifier(&ct) ||
		!ct.Equal(oidSignedData) || !ci.ReadASN1(&content, tagContext0) || !ci.Empty() ||
		!content.ReadASN1(&sdIn, cbasn1.SEQUENCE) || !content.Empty() {
		return nil, errDecode
	}
	sd := &signedData{}
	var set, encap cryptobyte.String
	if !sdIn.ReadASN1Integer(&sd.version) || !sdIn.ReadASN1(&set, cbasn1.SET) {
		return nil, errDecode
	}
	for !set.Empty() {
		a, ok := readAlgorithm(&set)
		if !ok {
			return nil, errDecode
		}
		sd.digestAlgs = append(sd.digestAlgs, a)
	}
	if !sdIn.ReadASN1(&encap, cbasn1.SEQUENCE) || !encap.ReadASN1ObjectIdentifier(&sd.eContentType) {
		return nil, errDecode
	}
	if !encap.Empty() {
		var explicit, octets cryptobyte.String
		if !encap.ReadASN1(&explicit, tagContext0) || !explicit.ReadASN1(&octets, cbasn1.OCTET_STRING) ||
			!explicit.Empty() || !encap.Empty() {
			return nil, errDecode
		}
		sd.eContent, sd.hasEContent = octets, true
	}
	if sdIn.PeekASN1Tag(tagContext0) {
		var certs cryptobyte.String
		if !sdIn.ReadASN1(&certs, tagContext0) {
			return nil, errDecode
		}
		sd.hasCertField = true
		for !certs.Empty() {
			var elem cryptobyte.String
			if !readAnyElement(&certs, &elem) {
				return nil, errDecode
			}
			sd.nCerts++
			if elem[0] != byte(cbasn1.SEQUENCE) {
				sd.otherChoices = true
				continue
			}
			cert, err := parseCMSCertificate(elem)
			switch {
			case errors.Is(err, errDecode):
				return nil, errDecode
			case err != nil:
				sd.certOutside = true
				continue
			}
			sd.certs = append(sd.certs, cert)
		}
	}
	if sdIn.PeekASN1Tag(tagContext1) {
		if !sdIn.SkipASN1(tagContext1) {
			return nil, errDecode
		}
		sd.hasCRLs = true
	}
	var infos cryptobyte.String
	if !sdIn.ReadASN1(&infos, cbasn1.SET) || !sdIn.Empty() {
		return nil, errDecode
	}
	for !infos.Empty() {
		si, err := decodeSignerInfo(&infos)
		if err != nil {
			return nil, err
		}
		sd.signers = append(sd.signers, si)
	}
	if token {
		if sd.hasEContent && sd.eContentType.Equal(oidTSTInfo) {
			tst, err := decodeTSTInfo(sd.eContent)
			if err != nil {
				return nil, err
			}
			sd.tst = tst
		}
		return sd, nil
	}
	// the timestamp tokens of the first SignerInfo
	if len(sd.signers) > 0 {
		for _, a := range sd.signers[0].unsigned {
			if !a.oid.Equal(oidTimeStampToken) {
				continue
			}
			for _, v := range a.values {
				t, err := decodeContentInfo(v, true)
				if err != nil {
					return nil, err
				}
				sd.tokens = append(sd.tokens, t)
			}
		}
	}
	return sd, nil
}

func readAlgorithm(in *cryptobyte.String) (algorithmID, bool) {
	var seq cryptobyte.String
	var a algorithmID
	if !in.ReadASN1(&seq, cbasn1.SEQUENCE) || !seq.ReadASN1ObjectIdentifier(&a.oid) {
		return a, false
	}
	if !seq.Empty() {
		var params cryptobyte.String
		if !readAnyElement(&seq, &params) || !seq.Empty() {
			return a, false
		}
		a.params = params
	}
	return a, true
}

func decodeSignerInfo(in *cryptobyte.String) (signerInfo, error) {
	var si signerInfo
	var seq cryptobyte.String
	if !in.ReadASN1(&seq, cbasn1.SEQUENCE) || !seq.ReadASN1Integer(&si.version) {
		return si, errDecode
	}
	switch {
	case seq.PeekASN1Tag(cbasn1.SEQUENCE):
		var ias, name cryptobyte.String
		si.serial = new(big.Int)
		if !seq.ReadASN1(&ias, cbasn1.SEQUENCE) || !ias.ReadASN1Element(&name, cbasn1.SEQUENCE) ||
			!ias.ReadASN1Integer(si.serial) || !ias.Empty() {
			return si, errDecode
		}
		si.byIssuer, si.issuer = true, name
	case seq.PeekASN1Tag(tagContext0P):
		if !seq.SkipASN1(tagContext0P) {
			return si, errDecode
		}
	default:
		return si, errDecode
	}
	var ok bool
	if si.digestAlg, ok = readAlgorithm(&seq); !ok {
		return si, errDecode
	}
	if seq.PeekASN1Tag(tagContext0) {
		var raw cryptobyte.String
		if !seq.ReadASN1Element(&raw, tagContext0) {
			return si, errDecode
		}
		si.signedRaw = raw
		if si.signed, ok = decodeAttributes(raw, tagContext0); !ok {
			return si, errDecode
		}
	}
	if si.sigAlg, ok = readAlgorithm(&seq); !ok {
		return si, errDecode
	}
	var sig cryptobyte.String
	if !seq.ReadASN1(&sig, cbasn1.OCTET_STRING) {
		return si, errDecode
	}
	si.signature = sig
	if seq.PeekASN1Tag(tagContext1) {
		var raw cryptobyte.String
		if !seq.ReadASN1Element(&raw, tagContext1) {
			return si, errDecode
		}
		if si.unsigned, ok = decodeAttributes(raw, tagContext1); !ok {
			return si, errDecode
		}
	}
	if !seq.Empty() {
		return si, errDecode
	}
	return si, nil
}

func decodeAttributes(raw []byte, tag cbasn1.Tag) ([]cmsAttribute, bool) {
	in := cryptobyte.String(raw)
	var set cryptobyte.String
	if !in.ReadASN1(&set, tag) {
		return nil, false
	}
	var attrs []cmsAttribute
	for !set.Empty() {
		var seq, values cryptobyte.String
		var a cmsAttribute
		if !set.ReadASN1(&seq, cbasn1.SEQUENCE) || !seq.ReadASN1ObjectIdentifier(&a.oid) ||
			!seq.ReadASN1(&values, cbasn1.SET) || !seq.Empty() {
			return nil, false
		}
		for !values.Empty() {
			var v cryptobyte.String
			if !readAnyElement(&values, &v) {
				return nil, false
			}
			a.values = append(a.values, v)
		}
		attrs = append(attrs, a)
	}
	return attrs, true
}

func decodeTSTInfo(der []byte) (*tstInfo, error) {
	in := cryptobyte.String(der)
	var seq, imprint, octets, gen cryptobyte.String
	var policy asn1.ObjectIdentifier
	t := &tstInfo{}
	var ok bool
	if !in.ReadASN1(&seq, cbasn1.SEQUENCE) || !in.Empty() || !seq.ReadASN1Integer(&t.version) ||
		!seq.ReadASN1ObjectIdentifier(&policy) || !seq.ReadASN1(&imprint, cbasn1.SEQUENCE) {
		return nil, errDecode
	}
	if t.imprintAlg, ok = readAlgorithm(&imprint); !ok || !imprint.ReadASN1(&octets, cbasn1.OCTET_STRING) || !imprint.Empty() {
		return nil, errDecode
	}
	t.imprint = octets
	if !seq.SkipASN1(cbasn1.INTEGER) || !seq.ReadASN1(&gen, cbasn1.GeneralizedTime) {
		return nil, errDecode
	}
	if t.genTime, ok = parseGeneralizedTime(string(gen)); !ok {
		return nil, errDecode
	}
	return t, nil
}

// parseGeneralizedTime reads YYYYMMDDHHMMSS[.f…]Z, as RFC 3161 allows; the
// fraction is cut to milliseconds.
func parseGeneralizedTime(s string) (time.Time, bool) {
	if len(s) < 15 || s[len(s)-1] != 'Z' {
		return time.Time{}, false
	}
	t, err := time.Parse("20060102150405", s[:14])
	if err != nil {
		return time.Time{}, false
	}
	frac := s[14 : len(s)-1]
	if frac != "" {
		if len(frac) < 2 || frac[0] != '.' || frac[len(frac)-1] == '0' {
			return time.Time{}, false
		}
		digits := frac[1:]
		for _, r := range digits {
			if r < '0' || r > '9' {
				return time.Time{}, false
			}
		}
		ms := (digits + "00")[:3]
		n, _ := strconv.Atoi(ms)
		t = t.Add(time.Duration(n) * time.Millisecond)
	}
	return t.UTC(), true
}

// ---------------------------------------------------------------------------
// The profile: what is outside it is UNSUPPORTED_VERSION

// profiled is what the profile check finds in a SignedData.
type profiled struct {
	leaf        *x509.Certificate
	alg         cmsAlg
	si          signerInfo
	digest      []byte      // the message-digest attribute
	essHash     crypto.Hash // signing-certificate-v2
	essCertHash []byte      //
	signingTime time.Time   // zero without the attribute
	token       *profiled   // the timestamp token's
	tokenData   *signedData //
	imprintHash crypto.Hash // the token's TSTInfo
	certs       []*x509.Certificate
}

var errProfile = errors.New("outside the profile")

func checkProfile(sd *signedData, token bool) (*profiled, error) {
	wantVersion, wantType := int64(1), oidData
	if token {
		wantVersion, wantType = 3, oidTSTInfo
	}
	if sd.version != wantVersion || !sd.eContentType.Equal(wantType) || sd.hasEContent != token ||
		!sd.hasCertField || sd.otherChoices || sd.certOutside || sd.hasCRLs || len(sd.signers) != 1 || len(sd.digestAlgs) != 1 {
		return nil, errProfile
	}
	si := sd.signers[0]
	if si.version != 1 || !si.byIssuer || si.signedRaw == nil {
		return nil, errProfile
	}
	h, ok := plainHash(si.digestAlg)
	if !ok || !sd.digestAlgs[0].oid.Equal(si.digestAlg.oid) || !nullOrAbsent(sd.digestAlgs[0].params) {
		return nil, errProfile
	}
	p := &profiled{si: si, certs: sd.certs}
	for _, cert := range sd.certs {
		if bytes.Equal(cert.RawIssuer, si.issuer) && cert.SerialNumber.Cmp(si.serial) == 0 {
			p.leaf = cert
			break
		}
	}
	if p.leaf == nil {
		return nil, errProfile
	}
	kind, ok := signatureKind(si.sigAlg, h)
	if !ok || !keyFits(kind, p.leaf.PublicKey) {
		return nil, errProfile
	}
	p.alg = cmsAlg{kind, h}
	// the signed attributes: each type once, with one value
	seen := map[string]bool{}
	var hasType, hasDigest, hasESS bool
	for _, a := range si.signed {
		key := a.oid.String()
		if seen[key] {
			return nil, errProfile
		}
		seen[key] = true
		// the value, read only if there is exactly one: an attribute with an
		// empty value set is outside the profile, as one with several is
		isOne := len(a.values) == 1
		var first []byte
		if isOne {
			first = a.values[0]
		}
		switch {
		case a.oid.Equal(oidContentType):
			var ct asn1.ObjectIdentifier
			v := cryptobyte.String(first)
			if !isOne || !v.ReadASN1ObjectIdentifier(&ct) || !v.Empty() || !ct.Equal(wantType) {
				return nil, errProfile
			}
			hasType = true
		case a.oid.Equal(oidMessageDigest):
			var md cryptobyte.String
			v := cryptobyte.String(first)
			if !isOne || !v.ReadASN1(&md, cbasn1.OCTET_STRING) || !v.Empty() {
				return nil, errProfile
			}
			p.digest, hasDigest = md, true
		case a.oid.Equal(oidSigningCertV2) && !token:
			if !isOne || !p.readESS(first) {
				return nil, errProfile
			}
			hasESS = true
		case a.oid.Equal(oidSigningTime) && !token:
			v := cryptobyte.String(first)
			var t time.Time
			switch {
			case !isOne:
				return nil, errProfile
			case v.PeekASN1Tag(cbasn1.UTCTime):
				ok = v.ReadASN1UTCTime(&t)
			default:
				ok = v.ReadASN1GeneralizedTime(&t)
			}
			if !ok || !v.Empty() {
				return nil, errProfile
			}
			p.signingTime = t.UTC()
		}
	}
	if !hasType || !hasDigest || (!token && !hasESS) {
		return nil, errProfile
	}
	if token {
		if sd.tst == nil || sd.tst.version != 1 {
			return nil, errProfile
		}
		if p.imprintHash, ok = plainHash(sd.tst.imprintAlg); !ok {
			return nil, errProfile
		}
		return p, nil
	}
	// unsigned attributes: none, or one timestamp token
	if len(si.unsigned) > 0 {
		if len(si.unsigned) != 1 || !si.unsigned[0].oid.Equal(oidTimeStampToken) || len(sd.tokens) != 1 {
			return nil, errProfile
		}
		t, err := checkProfile(sd.tokens[0], true)
		if err != nil {
			return nil, err
		}
		p.token, p.tokenData = t, sd.tokens[0]
	}
	return p, nil
}

// readESS reads signing-certificate-v2: the first ESSCertIDv2's hash
// algorithm (SHA-256 if absent) and hash.
func (p *profiled) readESS(value []byte) bool {
	v := cryptobyte.String(value)
	var sc, ids, id, hash cryptobyte.String
	if !v.ReadASN1(&sc, cbasn1.SEQUENCE) || !v.Empty() || !sc.ReadASN1(&ids, cbasn1.SEQUENCE) ||
		!ids.ReadASN1(&id, cbasn1.SEQUENCE) {
		return false
	}
	p.essHash = crypto.SHA256
	if id.PeekASN1Tag(cbasn1.SEQUENCE) {
		a, ok := readAlgorithm(&id)
		if !ok {
			return false
		}
		if p.essHash, ok = plainHash(a); !ok {
			return false
		}
	}
	if !id.ReadASN1(&hash, cbasn1.OCTET_STRING) {
		return false
	}
	p.essCertHash = hash
	return true
}

// plainHash is SHA-256, SHA-384 or SHA-512 with absent or NULL parameters.
func plainHash(a algorithmID) (crypto.Hash, bool) {
	h, ok := hashOf(a.oid, hashOIDs)
	return h, ok && nullOrAbsent(a.params)
}

func nullOrAbsent(params []byte) bool { return params == nil || bytes.Equal(params, derNull) }

// signatureKind checks a signatureAlgorithm against the digest algorithm h.
func signatureKind(a algorithmID, h crypto.Hash) (sigKind, bool) {
	if eh, ok := hashOf(a.oid, ecdsaOIDs); ok {
		return kindECDSA, eh == h && a.params == nil
	}
	if rh, ok := hashOf(a.oid, rsaOIDs); ok {
		return kindPKCS1, rh == h && nullOrAbsent(a.params)
	}
	if a.oid.Equal(oidRSA) {
		return kindPKCS1, nullOrAbsent(a.params)
	}
	if !a.oid.Equal(oidRSAPSS) || a.params == nil {
		return 0, false
	}
	// RSASSA-PSS-params: the hash, MGF1 with the same hash, a salt as long
	// as the hash, the trailer field 1
	in := cryptobyte.String(a.params)
	var seq, e cryptobyte.String
	if !in.ReadASN1(&seq, cbasn1.SEQUENCE) || !in.Empty() {
		return 0, false
	}
	if !seq.ReadASN1(&e, tagContext0) {
		return 0, false
	}
	hashAlg, ok := readAlgorithm(&e)
	if ph, ok2 := plainHash(hashAlg); !ok || !ok2 || ph != h || !e.Empty() {
		return 0, false
	}
	var mgf, mgfInner cryptobyte.String
	var mgfOID asn1.ObjectIdentifier
	if !seq.ReadASN1(&e, tagContext1) || !e.ReadASN1(&mgf, cbasn1.SEQUENCE) || !e.Empty() ||
		!mgf.ReadASN1ObjectIdentifier(&mgfOID) || !mgfOID.Equal(oidMGF1) {
		return 0, false
	}
	mgfInner = mgf
	mgfHash, ok := readAlgorithm(&mgfInner)
	if mh, ok2 := plainHash(mgfHash); !ok || !ok2 || mh != h || !mgfInner.Empty() {
		return 0, false
	}
	var salt int64
	if !seq.ReadASN1(&e, tagContext2) || !e.ReadASN1Integer(&salt) || !e.Empty() || salt != int64(h.Size()) {
		return 0, false
	}
	if seq.PeekASN1Tag(tagContext3) {
		var trailer int64
		if !seq.ReadASN1(&e, tagContext3) || !e.ReadASN1Integer(&trailer) || !e.Empty() || trailer != 1 {
			return 0, false
		}
	}
	return kindPSS, seq.Empty()
}

// keyFits says whether a public key is in the profile for an algorithm:
// ECDSA on P-256 or P-384, RSA of 2,048 to 8,192 bits.
func keyFits(kind sigKind, pub any) bool {
	switch k := pub.(type) {
	case *ecdsa.PublicKey:
		return kind == kindECDSA && (k.Curve == elliptic.P256() || k.Curve == elliptic.P384())
	case *rsa.PublicKey:
		bits := k.N.BitLen()
		return (kind == kindPKCS1 || kind == kindPSS) && bits >= minRSABits && bits <= maxRSABits
	}
	return false
}

func verifyRaw(pub any, a cmsAlg, message, sig []byte) bool {
	d := digest(a.hash, message)
	switch k := pub.(type) {
	case *ecdsa.PublicKey:
		return a.kind == kindECDSA && ecdsa.VerifyASN1(k, d, sig)
	case *rsa.PublicKey:
		switch a.kind {
		case kindPKCS1:
			return rsa.VerifyPKCS1v15(k, a.hash, d, sig) == nil
		case kindPSS:
			return rsa.VerifyPSS(k, a.hash, d, sig, &rsa.PSSOptions{SaltLength: a.hash.Size(), Hash: a.hash}) == nil
		}
	}
	return false
}

// verifies checks the cryptography of a profiled SignedData over content.
func (p *profiled) verifies(content []byte) bool {
	signed := append([]byte{0x31}, p.si.signedRaw[1:]...)
	return bytes.Equal(p.digest, digest(p.alg.hash, content)) && verifyRaw(p.leaf.PublicKey, p.alg, signed, p.si.signature)
}

// ---------------------------------------------------------------------------
// Certification paths

// issuedBy: p's subject is c's issuer and p's key verifies c's signature.
func issuedBy(c, p *x509.Certificate) bool {
	alg, ok := certAlg(c.SignatureAlgorithm)
	if !ok || !bytes.Equal(p.RawSubject, c.RawIssuer) {
		return false
	}
	kind := kindECDSA
	if _, ok := p.PublicKey.(*rsa.PublicKey); ok {
		kind = kindPKCS1
	}
	return keyFits(kind, p.PublicKey) && verifyRaw(p.PublicKey, alg, c.RawTBSCertificate, c.Signature)
}

// buildPath builds a path greedily, without backtracking: from the last
// certificate, the first anchor that issued it ends the path; else the first
// certificate of pool that issued it and is not on the path yet comes next.
// At most maxChainCerts certificates with the anchor. ok is false if no
// anchor was reached; path is then as far as it got.
func buildPath(anchors, pool []*x509.Certificate, leaf *x509.Certificate) (path []*x509.Certificate, ok bool) {
	path = []*x509.Certificate{leaf}
	for len(path) < maxChainCerts {
		last := path[len(path)-1]
		for _, a := range anchors {
			if a != nil && issuedBy(last, a) {
				return append(path, a), true
			}
		}
		var next *x509.Certificate
		for _, p := range pool {
			if !slices.ContainsFunc(path, func(q *x509.Certificate) bool { return bytes.Equal(q.Raw, p.Raw) }) && issuedBy(last, p) {
				next = p
				break
			}
		}
		if next == nil {
			return path, false
		}
		path = append(path, next)
	}
	return path, false
}

func hasExtension(c *x509.Certificate, oid asn1.ObjectIdentifier) bool {
	return slices.ContainsFunc(c.Extensions, func(e pkix.Extension) bool { return e.Id.Equal(oid) })
}

func unknownCritical(c *x509.Certificate) bool {
	return slices.ContainsFunc(c.Extensions, func(e pkix.Extension) bool {
		return e.Critical && !slices.ContainsFunc(knownCritical, e.Id.Equal)
	})
}

// pathAllowed checks the constraints of a path, anchor last (of which only
// name and key count).
func pathAllowed(path []*x509.Certificate, tsa bool) bool {
	leaf := path[0]
	usage := !hasExtension(leaf, oidKeyUsage) ||
		leaf.KeyUsage&(x509.KeyUsageDigitalSignature|x509.KeyUsageContentCommitment) != 0
	if tsa {
		usage = slices.Contains(leaf.ExtKeyUsage, x509.ExtKeyUsageTimeStamping)
	}
	if !usage || unknownCritical(leaf) {
		return false
	}
	for i, c := range path[1 : len(path)-1] {
		limited := c.MaxPathLen > 0 || (c.MaxPathLen == 0 && c.MaxPathLenZero)
		certSign := !hasExtension(c, oidKeyUsage) || c.KeyUsage&x509.KeyUsageCertSign != 0
		if !c.BasicConstraintsValid || !c.IsCA || !certSign || unknownCritical(c) || (limited && i > c.MaxPathLen) {
			return false
		}
	}
	return true
}

// pathTimeStatus is "" if every certificate but the anchor is valid at t
// (both ends included, in milliseconds); else, for the first that is not,
// from the end certificate up, SignatureNotYetValid or SignatureExpired by
// the side of its validity t falls on.
func pathTimeStatus(path []*x509.Certificate, t time.Time) SignatureStatus {
	ms := t.UnixMilli()
	for _, c := range path[:len(path)-1] {
		switch {
		case ms < c.NotBefore.UnixMilli():
			return SignatureNotYetValid
		case ms > c.NotAfter.UnixMilli():
			return SignatureExpired
		}
	}
	return ""
}

// ---------------------------------------------------------------------------
// Verifying

// verifyCMS verifies a stored SignedData over payload in the order of README
// 2.10 (spec/Amqhora/Signatures.lean, State.cmsStatus). now compares the
// payload with the container, for a signature that is correct.
func verifyCMS(der, payload []byte, opts VerifyOptions, now func() (SignatureStatus, error)) (Verification, error) {
	var res Verification
	// 1. CORRUPT: size, decoding, number of certificates
	if len(der) > maxCMSBytes {
		return res, fail(CodeCorrupt, "the CMS signature is longer than %d bytes", maxCMSBytes)
	}
	sd, err := decodeContentInfo(der, false)
	if err != nil {
		return res, fail(CodeCorrupt, "the CMS signature does not decode")
	}
	if sd.nCerts > maxCMSCerts || slices.ContainsFunc(sd.tokens, func(t *signedData) bool { return t.nCerts > maxCMSCerts }) {
		return res, fail(CodeCorrupt, "the CMS signature has more than %d certificates", maxCMSCerts)
	}
	// 2. UNSUPPORTED_VERSION: the profile
	p, err := checkProfile(sd, false)
	if err != nil {
		return res, fail(CodeUnsupportedVersion, "the CMS signature is outside the profile this package supports")
	}
	res.Signer, res.SigningTime = p.leaf, p.signingTime
	// 3. invalid: the cryptography, then the payload against the container
	res.Status = SignatureInvalid
	if !p.verifies(payload) || !bytes.Equal(p.essCertHash, digest(p.essHash, p.leaf.Raw)) {
		return res, nil
	}
	if t := p.token; t != nil {
		res.Timestamp = p.tokenData.tst.genTime
		if !t.verifies(p.tokenData.eContent) ||
			!bytes.Equal(p.tokenData.tst.imprint, digest(t.imprintHash, p.si.signature)) {
			return res, nil
		}
	}
	status, err := now()
	if err != nil || status == SignatureInvalid {
		return res, err
	}
	// 4. untrusted: the signer's path, then the TSA's
	res.Status = SignatureUntrusted
	path, ok := buildPath(opts.Anchors, p.certs, p.leaf)
	res.Chain = path
	if !ok || !pathAllowed(path, false) {
		return res, nil
	}
	res.ValidatedAt = opts.Time
	if t := p.token; t != nil {
		tsaPath, ok := buildPath(opts.Anchors, t.certs, t.leaf)
		res.TSAChain = tsaPath
		if !ok || !pathAllowed(tsaPath, true) {
			return res, nil
		}
		// 5. not_yet_valid or expired: the TSA's path at the caller's time,
		// then the signer's at genTime
		if st := pathTimeStatus(tsaPath, opts.Time); st != "" {
			res.Status = st
			return res, nil
		}
		res.ValidatedAt = res.Timestamp
	}
	res.Status = status
	if st := pathTimeStatus(path, res.ValidatedAt); st != "" {
		res.Status = st
	}
	return res, nil
}
