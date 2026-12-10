package amqhora

// The certificate profile of CMS signatures (README 2.10): certificates are
// read by the format's own rules, not by crypto/x509, whose acceptance
// changes with Go's version and GODEBUG settings (negative serial numbers,
// URL parsing, new key types).

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"math/big"
	"time"

	"golang.org/x/crypto/cryptobyte"
	cbasn1 "golang.org/x/crypto/cryptobyte/asn1"
)

// DER of the object identifiers the profile reads.
var (
	derOIDECPublicKey = []byte{0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01}
	derOIDP256        = []byte{0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07}
	derOIDP384        = []byte{0x2b, 0x81, 0x04, 0x00, 0x22}
	derOIDRSA         = []byte{0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01}
	derOIDKeyUsage    = []byte{0x55, 0x1d, 0x0f}
	derOIDBasicCons   = []byte{0x55, 0x1d, 0x13}
	derOIDExtKeyUsage = []byte{0x55, 0x1d, 0x25}
	derOIDTimeStamp   = []byte{0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x08}
)

// certSignatureAlgorithms maps a certificate's signature algorithm in the
// profile to crypto/x509's name for it.
var certSignatureAlgorithms = map[cmsAlg]x509.SignatureAlgorithm{
	{kindECDSA, crypto.SHA256}: x509.ECDSAWithSHA256, {kindECDSA, crypto.SHA384}: x509.ECDSAWithSHA384,
	{kindECDSA, crypto.SHA512}: x509.ECDSAWithSHA512, {kindPKCS1, crypto.SHA256}: x509.SHA256WithRSA,
	{kindPKCS1, crypto.SHA384}: x509.SHA384WithRSA, {kindPKCS1, crypto.SHA512}: x509.SHA512WithRSA,
	{kindPSS, crypto.SHA256}: x509.SHA256WithRSAPSS, {kindPSS, crypto.SHA384}: x509.SHA384WithRSAPSS,
	{kindPSS, crypto.SHA512}: x509.SHA512WithRSAPSS,
}

// certAlg is the inverse of certSignatureAlgorithms.
func certAlg(a x509.SignatureAlgorithm) (cmsAlg, bool) {
	for k, v := range certSignatureAlgorithms {
		if v == a {
			return k, true
		}
	}
	return cmsAlg{}, false
}

// parseCMSCertificate reads a certificate of a SignedData by the certificate
// profile. It returns errDecode if the DER does not decode, errProfile if it
// decodes but is outside the profile. Of the certificate it returns these
// fields are set: Raw, RawTBSCertificate, RawSubjectPublicKeyInfo,
// RawSubject, RawIssuer, Signature, SignatureAlgorithm, PublicKeyAlgorithm,
// PublicKey, Version, SerialNumber, Issuer and Subject (as far as
// encoding/asn1 reads them; they are never used to decide anything),
// NotBefore, NotAfter, Extensions, KeyUsage, ExtKeyUsage (only
// id-kp-timeStamping; the others in UnknownExtKeyUsage), and the basic
// constraints. x509.ParseCertificate(c.Raw) reads the rest, if it can.
func parseCMSCertificate(der []byte) (*x509.Certificate, error) {
	c := &x509.Certificate{Raw: der, MaxPathLen: -1}
	inProfile := true
	in := cryptobyte.String(der)
	var cert, tbsRaw, tbs cryptobyte.String
	if !in.ReadASN1(&cert, cbasn1.SEQUENCE) || !in.Empty() || !cert.ReadASN1Element(&tbsRaw, cbasn1.SEQUENCE) {
		return nil, errDecode
	}
	c.RawTBSCertificate = tbsRaw
	if !tbsRaw.ReadASN1(&tbs, cbasn1.SEQUENCE) {
		return nil, errDecode
	}
	// version
	if tbs.PeekASN1Tag(tagContext0) {
		var v cryptobyte.String
		if !tbs.ReadASN1(&v, tagContext0) {
			return nil, errDecode
		}
		n, ok := readInteger(&v)
		if !ok || !v.Empty() {
			return nil, errDecode
		}
		inProfile = bytes.Equal(n, []byte{2})
		c.Version = 3
	} else {
		inProfile = false
	}
	// serial number: positive, at most 20 octets
	serial, ok := readInteger(&tbs)
	if !ok {
		return nil, errDecode
	}
	c.SerialNumber = new(big.Int).SetBytes(serial)
	if serial[0]&0x80 != 0 {
		c.SerialNumber.Sub(c.SerialNumber, new(big.Int).Lsh(big.NewInt(1), uint(8*len(serial))))
	}
	inProfile = inProfile && c.SerialNumber.Sign() > 0 && len(serial) <= 20
	// signature algorithm
	var sigAlgRaw cryptobyte.String
	if !tbs.ReadASN1Element(&sigAlgRaw, cbasn1.SEQUENCE) {
		return nil, errDecode
	}
	sigOID, sigParams, ok := readAlgorithmID(sigAlgRaw)
	if !ok {
		return nil, errDecode
	}
	if alg, ok := certSignature(sigOID, sigParams); ok {
		c.SignatureAlgorithm = certSignatureAlgorithms[alg]
	} else {
		inProfile = false
	}
	// names, validity
	var issuer, validity, subject cryptobyte.String
	if !readName(&tbs, &issuer) || !tbs.ReadASN1(&validity, cbasn1.SEQUENCE) {
		return nil, errDecode
	}
	if c.NotBefore, ok = readCertTime(&validity); !ok {
		return nil, errDecode
	}
	if c.NotAfter, ok = readCertTime(&validity); !ok || !validity.Empty() || !readName(&tbs, &subject) {
		return nil, errDecode
	}
	c.RawIssuer, c.RawSubject = issuer, subject
	c.Issuer, c.Subject = displayName(issuer), displayName(subject)
	// subject public key
	var spkiRaw, spki, keyAlg cryptobyte.String
	var keyBits asn1.BitString
	if !tbs.ReadASN1Element(&spkiRaw, cbasn1.SEQUENCE) {
		return nil, errDecode
	}
	c.RawSubjectPublicKeyInfo = spkiRaw
	if !spkiRaw.ReadASN1(&spki, cbasn1.SEQUENCE) || !spki.ReadASN1Element(&keyAlg, cbasn1.SEQUENCE) ||
		!spki.ReadASN1BitString(&keyBits) || !spki.Empty() {
		return nil, errDecode
	}
	keyOID, keyParams, ok := readAlgorithmID(keyAlg)
	if !ok {
		return nil, errDecode
	}
	if c.PublicKey = profileKey(keyOID, keyParams, keyBits); c.PublicKey == nil {
		inProfile = false
	} else if _, isRSA := c.PublicKey.(*rsa.PublicKey); isRSA {
		c.PublicKeyAlgorithm = x509.RSA
	} else {
		c.PublicKeyAlgorithm = x509.ECDSA
	}
	// unique identifiers: they decode, but are outside the profile
	for _, tag := range []cbasn1.Tag{cbasn1.Tag(1).ContextSpecific(), cbasn1.Tag(2).ContextSpecific()} {
		if tbs.PeekASN1Tag(tag) {
			if !tbs.SkipASN1(tag) {
				return nil, errDecode
			}
			inProfile = false
		}
	}
	// extensions
	if tbs.PeekASN1Tag(tagContext3) {
		var explicit, list cryptobyte.String
		if !tbs.ReadASN1(&explicit, tagContext3) || !explicit.ReadASN1(&list, cbasn1.SEQUENCE) ||
			!explicit.Empty() || list.Empty() {
			return nil, errDecode
		}
		var seen [][]byte
		for !list.Empty() {
			var ext cryptobyte.String
			var value cryptobyte.String
			critical := false
			if !list.ReadASN1(&ext, cbasn1.SEQUENCE) {
				return nil, errDecode
			}
			id, ok := readOID(&ext)
			if !ok {
				return nil, errDecode
			}
			if ext.PeekASN1Tag(cbasn1.BOOLEAN) && !ext.ReadASN1Boolean(&critical) {
				return nil, errDecode
			}
			if !ext.ReadASN1(&value, cbasn1.OCTET_STRING) || !ext.Empty() {
				return nil, errDecode
			}
			for _, s := range seen {
				inProfile = inProfile && !bytes.Equal(s, id)
			}
			seen = append(seen, id)
			oid, _ := oidOf(id)
			c.Extensions = append(c.Extensions, pkix.Extension{Id: oid, Critical: critical, Value: value})
			inProfile = readExtension(c, id, value) && inProfile
		}
	}
	if !tbs.Empty() {
		return nil, errDecode
	}
	// the signature
	var outerAlg cryptobyte.String
	var sig asn1.BitString
	if !cert.ReadASN1Element(&outerAlg, cbasn1.SEQUENCE) || !cert.ReadASN1BitString(&sig) || !cert.Empty() {
		return nil, errDecode
	}
	if _, _, ok := readAlgorithmID(outerAlg); !ok {
		return nil, errDecode
	}
	c.Signature = sig.Bytes
	if !inProfile || !bytes.Equal(outerAlg, sigAlgRaw) || sig.BitLength != 8*len(sig.Bytes) {
		return c, errProfile
	}
	return c, nil
}

// readAnyElement reads one element of any type whose tag is one octet.
func readAnyElement(in *cryptobyte.String, out *cryptobyte.String) bool {
	if len(*in) > 0 && (*in)[0]&0x1f == 0x1f {
		return false
	}
	return in.ReadAnyASN1Element(out, new(cbasn1.Tag))
}

// readInteger reads the content octets of a DER INTEGER: at least one, and
// minimal.
func readInteger(in *cryptobyte.String) ([]byte, bool) {
	var n cryptobyte.String
	if !in.ReadASN1(&n, cbasn1.INTEGER) || len(n) == 0 {
		return nil, false
	}
	if len(n) > 1 && ((n[0] == 0 && n[1]&0x80 == 0) || (n[0] == 0xff && n[1]&0x80 != 0)) {
		return nil, false
	}
	return n, true
}

// readOID reads the DER of an OBJECT IDENTIFIER: at least one octet, the
// last below 0x80, no subidentifier starting with 0x80.
func readOID(in *cryptobyte.String) ([]byte, bool) {
	var o cryptobyte.String
	if !in.ReadASN1(&o, cbasn1.OBJECT_IDENTIFIER) || len(o) == 0 || o[len(o)-1]&0x80 != 0 {
		return nil, false
	}
	start := true
	for _, b := range o {
		if start && b == 0x80 {
			return nil, false
		}
		start = b&0x80 == 0
	}
	return o, true
}

// oidOf is an OBJECT IDENTIFIER's arcs, if they fit encoding/asn1's ints.
func oidOf(der []byte) (asn1.ObjectIdentifier, bool) {
	var o asn1.ObjectIdentifier
	s := cryptobyte.String(append([]byte{0x06, byte(len(der))}, der...))
	if len(der) > 127 || !s.ReadASN1ObjectIdentifier(&o) {
		return nil, false
	}
	return o, true
}

// readAlgorithmID reads an AlgorithmIdentifier: an OBJECT IDENTIFIER and at
// most one element of parameters (nil if absent).
func readAlgorithmID(raw []byte) (oid, params []byte, ok bool) {
	in := cryptobyte.String(raw)
	var seq, p cryptobyte.String
	if !in.ReadASN1(&seq, cbasn1.SEQUENCE) || !in.Empty() {
		return nil, nil, false
	}
	if oid, ok = readOID(&seq); !ok {
		return nil, nil, false
	}
	if seq.Empty() {
		return oid, nil, true
	}
	if !readAnyElement(&seq, &p) || !seq.Empty() {
		return nil, nil, false
	}
	return oid, p, true
}

// certSignature is a certificate signature algorithm of the profile.
func certSignature(oidDER, params []byte) (cmsAlg, bool) {
	oid, ok := oidOf(oidDER)
	if !ok || oid.Equal(oidRSA) {
		return cmsAlg{}, false
	}
	a := algorithmID{oid: oid, params: params}
	for _, h := range []crypto.Hash{crypto.SHA256, crypto.SHA384, crypto.SHA512} {
		if kind, ok := signatureKind(a, h); ok {
			return cmsAlg{kind, h}, true
		}
	}
	return cmsAlg{}, false
}

// readName reads a Name: a SEQUENCE OF SET OF SEQUENCE of an OBJECT
// IDENTIFIER and one element. raw is the whole Name.
func readName(in *cryptobyte.String, raw *cryptobyte.String) bool {
	var rdns cryptobyte.String
	if !in.ReadASN1Element(raw, cbasn1.SEQUENCE) {
		return false
	}
	r := *raw
	if !r.ReadASN1(&rdns, cbasn1.SEQUENCE) {
		return false
	}
	for !rdns.Empty() {
		var set cryptobyte.String
		if !rdns.ReadASN1(&set, cbasn1.SET) {
			return false
		}
		for !set.Empty() {
			var atv, value cryptobyte.String
			if !set.ReadASN1(&atv, cbasn1.SEQUENCE) {
				return false
			}
			if _, ok := readOID(&atv); !ok || !readAnyElement(&atv, &value) || !atv.Empty() {
				return false
			}
		}
	}
	return true
}

// displayName is a Name as encoding/asn1 reads it, for display only.
func displayName(raw []byte) pkix.Name {
	var rdns pkix.RDNSequence
	var name pkix.Name
	if rest, err := asn1.Unmarshal(raw, &rdns); err == nil && len(rest) == 0 {
		name.FillFromRDNSequence(&rdns)
	}
	return name
}

// readCertTime reads a UTCTime YYMMDDHHMMSSZ (YY below 50 is 20YY, else
// 19YY) or a GeneralizedTime YYYYMMDDHHMMSSZ: a real date, hours below 24,
// minutes and seconds below 60.
func readCertTime(in *cryptobyte.String) (time.Time, bool) {
	var v cryptobyte.String
	var digits string
	switch {
	case in.PeekASN1Tag(cbasn1.UTCTime):
		if !in.ReadASN1(&v, cbasn1.UTCTime) || len(v) != 13 {
			return time.Time{}, false
		}
		century := "20"
		if v[0] >= '5' {
			century = "19"
		}
		digits = century + string(v)
	case in.PeekASN1Tag(cbasn1.GeneralizedTime):
		if !in.ReadASN1(&v, cbasn1.GeneralizedTime) || len(v) != 15 {
			return time.Time{}, false
		}
		digits = string(v)
	default:
		return time.Time{}, false
	}
	if digits[14] != 'Z' {
		return time.Time{}, false
	}
	var f [6]int // year, month, day, hour, minute, second
	widths := [6]int{4, 2, 2, 2, 2, 2}
	pos := 0
	for i, w := range widths {
		for _, ch := range digits[pos : pos+w] {
			if ch < '0' || ch > '9' {
				return time.Time{}, false
			}
			f[i] = f[i]*10 + int(ch-'0')
		}
		pos += w
	}
	year, month, day := f[0], f[1], f[2]
	if month < 1 || month > 12 || day < 1 || day > daysIn(year, month) || f[3] > 23 || f[4] > 59 || f[5] > 59 {
		return time.Time{}, false
	}
	return time.Date(year, time.Month(month), day, f[3], f[4], f[5], 0, time.UTC), true
}

func daysIn(year, month int) int {
	switch month {
	case 2:
		if year%4 == 0 && (year%100 != 0 || year%400 == 0) {
			return 29
		}
		return 28
	case 4, 6, 9, 11:
		return 30
	}
	return 31
}

// profileKey is the subject public key if it is in the profile: ECDSA on
// P-256 or P-384 (an uncompressed point on the curve), or RSA with NULL
// parameters, an odd modulus of 2,048 to 8,192 bits and an odd exponent from
// 3 to 2^31 - 1. Else nil.
func profileKey(oid, params []byte, bits asn1.BitString) any {
	if bits.BitLength != 8*len(bits.Bytes) {
		return nil
	}
	switch {
	case bytes.Equal(oid, derOIDECPublicKey):
		p := cryptobyte.String(params)
		curveOID, ok := readOID(&p)
		if !ok || !p.Empty() {
			return nil
		}
		var curve elliptic.Curve
		switch {
		case bytes.Equal(curveOID, derOIDP256):
			curve = elliptic.P256()
		case bytes.Equal(curveOID, derOIDP384):
			curve = elliptic.P384()
		default:
			return nil
		}
		key, err := ecdsa.ParseUncompressedPublicKey(curve, bits.Bytes)
		if err != nil {
			return nil
		}
		return key
	case bytes.Equal(oid, derOIDRSA):
		if !bytes.Equal(params, derNull) {
			return nil
		}
		in := cryptobyte.String(bits.Bytes)
		var seq cryptobyte.String
		if !in.ReadASN1(&seq, cbasn1.SEQUENCE) || !in.Empty() {
			return nil
		}
		n, ok1 := readInteger(&seq)
		e, ok2 := readInteger(&seq)
		if !ok1 || !ok2 || !seq.Empty() || n[0]&0x80 != 0 || e[0]&0x80 != 0 || len(e) > 4 {
			return nil
		}
		modulus := new(big.Int).SetBytes(n)
		exponent := int(new(big.Int).SetBytes(e).Int64())
		bitLen := modulus.BitLen()
		if modulus.Bit(0) == 0 || bitLen < minRSABits || bitLen > maxRSABits || exponent&1 == 0 || exponent < 3 {
			return nil
		}
		return &rsa.PublicKey{N: modulus, E: exponent}
	}
	return nil
}

// readExtension reads the value of an extension the paths use into c, and
// says whether it is well formed; the values of others are not read.
func readExtension(c *x509.Certificate, id, value []byte) bool {
	v := cryptobyte.String(value)
	switch {
	case bytes.Equal(id, derOIDKeyUsage):
		var bits asn1.BitString
		if !v.ReadASN1BitString(&bits) || !v.Empty() {
			return false
		}
		c.KeyUsage = 0
		for i := range 9 {
			if bits.At(i) != 0 {
				c.KeyUsage |= x509.KeyUsage(1 << i)
			}
		}
	case bytes.Equal(id, derOIDBasicCons):
		var seq cryptobyte.String
		if !v.ReadASN1(&seq, cbasn1.SEQUENCE) || !v.Empty() {
			return false
		}
		isCA := false
		if seq.PeekASN1Tag(cbasn1.BOOLEAN) && !seq.ReadASN1Boolean(&isCA) {
			return false
		}
		maxPathLen := -1
		if seq.PeekASN1Tag(cbasn1.INTEGER) {
			n, ok := readInteger(&seq)
			if !ok || n[0]&0x80 != 0 || len(n) > 4 {
				return false
			}
			maxPathLen = int(new(big.Int).SetBytes(n).Int64())
		}
		if !seq.Empty() {
			return false
		}
		c.BasicConstraintsValid, c.IsCA, c.MaxPathLen, c.MaxPathLenZero = true, isCA, maxPathLen, maxPathLen == 0
	case bytes.Equal(id, derOIDExtKeyUsage):
		var seq cryptobyte.String
		if !v.ReadASN1(&seq, cbasn1.SEQUENCE) || !v.Empty() || seq.Empty() {
			return false
		}
		c.ExtKeyUsage, c.UnknownExtKeyUsage = nil, nil
		for !seq.Empty() {
			o, ok := readOID(&seq)
			if !ok {
				return false
			}
			if bytes.Equal(o, derOIDTimeStamp) {
				c.ExtKeyUsage = append(c.ExtKeyUsage, x509.ExtKeyUsageTimeStamping)
			} else if arcs, ok := oidOf(o); ok {
				c.UnknownExtKeyUsage = append(c.UnknownExtKeyUsage, arcs)
			}
		}
	}
	return true
}
