package amqhora

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ed25519"
	"crypto/x509"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"filippo.io/edwards25519"
)

// SignatureStatus is what Verify finds.
type SignatureStatus string

const (
	// SignatureValid: the signature is correct and its payload is what the
	// version or the container is now.
	SignatureValid SignatureStatus = "valid"
	// SignatureChanged: a correct signature of the container, which changed
	// since it was signed.
	SignatureChanged SignatureStatus = "changed"
	// SignatureInvalid: the signature is wrong, or the version no longer
	// matches it (its metadata was changed outside this package).
	SignatureInvalid SignatureStatus = "invalid"
	// SignatureUntrusted: a correct CMS signature without a certification
	// path to one of the caller's trust anchors, or with one that breaks a
	// constraint (key usage, basic constraints, path length), for the signer
	// or the timestamp authority.
	SignatureUntrusted SignatureStatus = "untrusted"
	// SignatureExpired: a correct and trusted CMS signature with a
	// certificate whose validity ended before the time it is validated at.
	SignatureExpired SignatureStatus = "expired"
	// SignatureNotYetValid: as SignatureExpired, for a certificate whose
	// validity begins after that time.
	SignatureNotYetValid SignatureStatus = "not_yet_valid"
)

const (
	schemeEd25519 = "ed25519"
	schemeCMS     = "cms"
)

// signFunc signs a payload; it runs outside any transaction (signTwice).
type signFunc func(ctx context.Context, payload []byte) ([]byte, error)

// Signature is a signature of one version or of the whole container.
// Whether its key is trusted is the app's decision.
type Signature struct {
	ID        ID
	Version   *ID    // nil for a signature of the container
	Scheme    string // "ed25519" or "cms"
	Signer    string // display name; empty if none
	PublicKey []byte // Ed25519 only; nil for CMS
	Payload   []byte // the exact signed bytes: RFC 8785 JSON
	Signature []byte // Ed25519: 64 bytes; CMS: a detached SignedData (DER)
	CreatedAt time.Time
}

// SignVersion signs one version of a file with an Ed25519 key, such as an
// ed25519.PrivateKey, and returns the signature's ID. signer is a display
// name (at most 1 KiB; empty means none). A version in the trash cannot be
// signed (ErrInTrash). A signed version is never pruned. A key that is not
// Ed25519 returns a plain error.
func (c *Container) SignVersion(ctx context.Context, file, version ID, key crypto.Signer, signer string) (ID, error) {
	pub, err := ed25519Public(key)
	if err != nil {
		return ID{}, err
	}
	return c.signVersion(ctx, file, version, signer, schemeEd25519, pub, ed25519Sign(key))
}

// signVersion runs the checks of signing a version and stores what sign
// makes of its payload.
func (c *Container) signVersion(ctx context.Context, file, version ID, signer, scheme string, pub []byte,
	sign signFunc) (ID, error) {
	return c.signTwice(ctx, &version, signer, scheme, pub, sign, func(int64) ([]byte, error) {
		if err := checkSigner(signer); err != nil {
			return nil, err
		}
		n, err := c.file(ctx, file)
		if err != nil {
			return nil, err
		}
		v, err := c.versionOf(ctx, n, version)
		if err != nil {
			return nil, err
		}
		if v.IsDeleted() {
			return nil, fail(CodeInTrash, "version %s is in the trash", version)
		}
		if v.Sealed && v.hasText {
			if err := c.requireKey(ctx); err != nil {
				return nil, err
			}
		}
		return c.versionPayload(v)
	})
}

// signTwice runs the checks of a signing operation (after the new ID's) in a
// read transaction, calls sign on the payload outside any transaction, so
// that a slow signer or timestamper holds no lock of the file, and then runs
// the same checks again in the write transaction before storing. A check
// that fails there wins, and the signature is discarded; so is one of a
// payload that changed in between.
func (c *Container) signTwice(ctx context.Context, version *ID, signer, scheme string, pub []byte, sign signFunc,
	checks func(now int64) ([]byte, error)) (ID, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	sid := c.ids.NextID()
	now := c.now()
	var payload []byte
	pass := func() error {
		if err := c.checkNewID(ctx, sid); err != nil {
			return err
		}
		var err error
		payload, err = checks(now)
		return err
	}
	if err := c.transaction(ctx, false, pass); err != nil {
		return ID{}, err
	}
	signed := payload
	sig, err := sign(ctx, signed)
	if err != nil {
		return ID{}, err
	}
	err = c.transaction(ctx, true, func() error {
		if err := pass(); err != nil {
			return err
		}
		if !bytes.Equal(payload, signed) {
			return errors.New("amqhora: the container changed while signing; sign again")
		}
		return c.addSignature(ctx, sid, version, scheme, pub, sig, signer, payload, now)
	})
	if err != nil {
		return ID{}, err
	}
	return sid, nil
}

// SignContainer signs the whole container as it is now with an Ed25519 key:
// every file outside the trash that has content, with its current version.
// Later changes do not make the signature wrong; Verify reports them as
// SignatureChanged.
func (c *Container) SignContainer(ctx context.Context, key crypto.Signer, signer string) (ID, error) {
	pub, err := ed25519Public(key)
	if err != nil {
		return ID{}, err
	}
	return c.signContainer(ctx, signer, schemeEd25519, pub, ed25519Sign(key))
}

// signContainer runs the checks of signing the container and stores what
// sign makes of its payload.
func (c *Container) signContainer(ctx context.Context, signer, scheme string, pub []byte, sign signFunc) (ID, error) {
	return c.signTwice(ctx, nil, signer, scheme, pub, sign, func(now int64) ([]byte, error) {
		if err := checkSigner(signer); err != nil {
			return nil, err
		}
		return c.containerPayload(ctx, now)
	})
}

func ed25519Sign(key crypto.Signer) signFunc {
	return func(_ context.Context, payload []byte) ([]byte, error) {
		return key.Sign(nil, payload, crypto.Hash(0))
	}
}

// Verify checks a signature and compares what it covers with the container
// as it is now. Whether an Ed25519 key is trusted is the app's decision. A
// CMS signature needs trust anchors and a time (VerifyWith); without them it
// is at best SignatureUntrusted.
func (c *Container) Verify(ctx context.Context, id ID) (SignatureStatus, error) {
	v, err := c.VerifyWith(ctx, id, VerifyOptions{})
	return v.Status, err
}

// VerifyOptions are what verifying a CMS signature needs from the caller;
// Ed25519 ignores them.
type VerifyOptions struct {
	// Anchors are the trust anchors: of each only the subject and the public
	// key count, not its validity or extensions.
	Anchors []*x509.Certificate
	// Time is when the certificates must be valid, unless the signature has
	// an RFC 3161 timestamp; needed with Anchors. The library has no clock of
	// its own for this.
	Time time.Time
}

// Verification is what VerifyWith finds. Besides Status, the fields are
// set for CMS signatures only, as far as verifying got.
type Verification struct {
	Status SignatureStatus
	// Signer is the signer's certificate; Chain the certification path from
	// it to an anchor (signer first, anchor last), or as far as it was built.
	// Revocation (OCSP, CRL) is the caller's to check with these. The
	// certificates of the SignedData are read by the certificate profile
	// (README 2.10), not by crypto/x509: only the fields the profile reads
	// are set (and Subject and Issuer); x509.ParseCertificate(c.Raw) reads
	// the others, if it accepts the certificate.
	Signer *x509.Certificate
	Chain  []*x509.Certificate
	// SigningTime is the signing-time attribute, zero without one: what the
	// signer claims, not used for validation.
	SigningTime time.Time
	// Timestamp is the genTime of the RFC 3161 timestamp, zero without one;
	// TSAChain the path of the timestamp authority's certificate.
	Timestamp time.Time
	TSAChain  []*x509.Certificate
	// ValidatedAt is the time the signer's path was validated at:
	// Timestamp if there is one, else VerifyOptions.Time.
	ValidatedAt time.Time
}

// VerifyWith checks a signature as Verify does; a CMS signature also against
// the trust anchors and at the time of opts (README 2.10). A SignedData that
// does not decode or is over a limit gives ErrCorrupt, one outside the
// profile ErrUnsupportedVersion.
func (c *Container) VerifyWith(ctx context.Context, id ID, opts VerifyOptions) (result Verification, err error) {
	if len(opts.Anchors) > 0 && opts.Time.IsZero() {
		return result, errors.New("amqhora: VerifyOptions with anchors needs a time")
	}
	err = c.view(ctx, func() error {
		found, err := c.signatures(ctx, "WHERE id = ?", id[:])
		if err != nil {
			return err
		}
		if len(found) == 0 {
			return fail(CodeNotFound, "no signature %s", id)
		}
		g := found[0]
		var v Version
		if g.Version != nil {
			if v, err = c.version(ctx, *g.Version); err != nil {
				return err
			}
			if v.Sealed && v.hasText {
				if err := c.requireKey(ctx); err != nil {
					return err
				}
			}
		}
		now := func() (SignatureStatus, error) { return c.payloadStatus(ctx, g, v) }
		switch g.Scheme {
		case schemeEd25519:
			result.Status = SignatureInvalid
			if verifyEd25519(g.PublicKey, g.Payload, g.Signature) {
				result.Status, err = now()
			}
			return err
		case schemeCMS:
			result, err = verifyCMS(g.Signature, g.Payload, opts, now)
			return err
		}
		return fail(CodeUnsupportedVersion, "%s signatures need a newer version of this package", g.Scheme)
	})
	return result, err
}

// payloadStatus compares a correct signature's payload with the container as
// it is now: SignatureValid, else SignatureChanged for the container or
// SignatureInvalid for a version.
func (c *Container) payloadStatus(ctx context.Context, g Signature, v Version) (SignatureStatus, error) {
	var now []byte
	var err error
	status := SignatureInvalid
	if g.Version == nil {
		now, err = c.containerPayload(ctx, g.CreatedAt.UnixMilli())
		status = SignatureChanged
	} else {
		now, err = c.versionPayload(v)
	}
	if err != nil {
		return "", err
	}
	if string(now) == string(g.Payload) {
		status = SignatureValid
	}
	return status, nil
}

// Signatures returns every signature, oldest first.
func (c *Container) Signatures(ctx context.Context) (found []Signature, err error) {
	err = c.view(ctx, func() error {
		found, err = c.signatures(ctx, "ORDER BY created_at, id")
		return err
	})
	return found, err
}

// VersionSignatures returns the signatures of one version, oldest first.
func (c *Container) VersionSignatures(ctx context.Context, version ID) (found []Signature, err error) {
	err = c.view(ctx, func() error {
		if _, err := c.version(ctx, version); err != nil {
			return err
		}
		found, err = c.signatures(ctx, "WHERE version_id = ? ORDER BY created_at, id", version[:])
		return err
	})
	return found, err
}

// ---------------------------------------------------------------------------
// Helpers; the caller holds c.mu.

func ed25519Public(key crypto.Signer) (ed25519.PublicKey, error) {
	if key == nil {
		return nil, errors.New("amqhora: no signing key")
	}
	pub, ok := key.Public().(ed25519.PublicKey)
	if !ok || len(pub) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("amqhora: the signing key is not an Ed25519 key")
	}
	return pub, nil
}

// verifyEd25519 is libsodium's crypto_sign_verify_detached, the strict rule
// every implementation follows: crypto/ed25519 checks s < L and the
// cofactorless equation with R compared byte for byte; this adds that the
// public key is a canonical encoding (y < p) of a point that is not of small
// order, and that R is not a point of small order.
func verifyEd25519(public, message, signature []byte) bool {
	if len(public) != ed25519.PublicKeySize || len(signature) != ed25519.SignatureSize {
		return false
	}
	if !canonicalY(public) || smallOrder(public) || smallOrder(signature[:32]) {
		return false
	}
	return ed25519.Verify(public, message, signature)
}

// canonicalY reports whether the y coordinate of an encoded point, the
// sign bit cleared, is less than p = 2^255 - 19.
func canonicalY(b []byte) bool {
	if b[31]&0x7f != 0x7f {
		return true
	}
	for i := 30; i > 0; i-- {
		if b[i] != 0xff {
			return true
		}
	}
	return b[0] < 0xed
}

// smallOrder reports whether an encoding is of a point of small order (8P is
// the identity). One that is no point at all is not: verification fails for
// it later anyway.
func smallOrder(b []byte) bool {
	p, err := new(edwards25519.Point).SetBytes(b)
	if err != nil {
		return false
	}
	return new(edwards25519.Point).MultByCofactor(p).Equal(edwards25519.NewIdentityPoint()) == 1
}

func checkSigner(signer string) error {
	if len(signer) > maxCreatedByBytes || !utf8.ValidString(signer) {
		return fail(CodeInvalidText, "the signer's name is longer than %d bytes or not valid UTF-8", maxCreatedByBytes)
	}
	return nil
}

func (c *Container) addSignature(ctx context.Context, sid ID, version *ID, scheme string, pub, sig []byte,
	signer string, payload []byte, now int64) error {
	var publicKey any // NULL for CMS
	if pub != nil {
		publicKey = pub
	}
	var v any
	if version != nil {
		v = version[:]
	}
	scope := "version"
	if version == nil {
		scope = "container"
	}
	_, err := c.conn.ExecContext(ctx,
		"INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) "+
			"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
		sid[:], scope, v, scheme, nullIfEmpty(signer), publicKey, payload, sig, now)
	return err
}

func (c *Container) signatures(ctx context.Context, where string, args ...any) ([]Signature, error) {
	rows, err := c.conn.QueryContext(ctx,
		"SELECT id, version_id, scheme, signer, public_key, payload, signature, created_at FROM signatures "+where, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var found []Signature
	for rows.Next() {
		var g Signature
		var id, version []byte
		var signer sql.NullString
		var created int64
		if err := rows.Scan(&id, &version, &g.Scheme, &signer, &g.PublicKey, &g.Payload, &g.Signature, &created); err != nil {
			return nil, err
		}
		if g.ID, err = idFromBytes(id); err != nil {
			return nil, err
		}
		if g.Version, err = optionalID(version); err != nil {
			return nil, err
		}
		if err := storedText(signer.String); err != nil {
			return nil, err
		}
		g.Signer, g.CreatedAt = signer.String, millis(created)
		found = append(found, g)
	}
	return found, rows.Err()
}

// versionPayload is what a signature of v covers: of a sealed version's
// comment and author only their MACs, which need the key (ErrLocked without
// it, also in a damaged file that has sealed content but no keys).
func (c *Container) versionPayload(v Version) ([]byte, error) {
	fields := jcsObject{
		"scope": "version", "node_id": v.File.String(), "version_id": v.ID.String(), "blob_hash": v.Hash,
		"size": v.Size, "media_type": v.MediaType, "created_at": v.CreatedAt.UnixMilli(),
	}
	for key, text := range map[string]string{"comment": v.Comment, "created_by": v.CreatedBy} {
		switch {
		case text == "":
		case v.Sealed:
			if c.key == nil {
				return nil, fail(CodeLocked, "the container is locked")
			}
			fields[key+"_mac"] = hex.EncodeToString(mac(c.key.content, []byte(text)))
		default:
			fields[key] = text
		}
	}
	return []byte(fields.jcs()), nil
}

// containerPayload is what a signature of the container at the time now
// covers: every file outside the trash that has content, by node ID.
func (c *Container) containerPayload(ctx context.Context, now int64) ([]byte, error) {
	rows, err := c.conn.QueryContext(ctx, `SELECT n.id, n.head_version_id, v.blob_hash FROM nodes n
		JOIN versions v ON v.id = n.head_version_id WHERE n.type = 'file' ORDER BY n.id`)
	if err != nil {
		return nil, err
	}
	type file struct {
		node, head ID
		hash       []byte
	}
	var candidates []file
	for rows.Next() {
		var node, head []byte
		var f file
		if err := rows.Scan(&node, &head, &f.hash); err != nil {
			rows.Close()
			return nil, err
		}
		if f.node, err = idFromBytes(node); err == nil {
			f.head, err = idFromBytes(head)
		}
		if err != nil {
			rows.Close()
			return nil, err
		}
		candidates = append(candidates, f)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return nil, err
	}
	files := []any{}
	for _, f := range candidates {
		if t, err := c.inTrash(ctx, f.node); err != nil || t {
			if err != nil {
				return nil, err
			}
			continue
		}
		files = append(files, jcsObject{"node_id": f.node.String(), "version_id": f.head.String(), "blob_hash": hex.EncodeToString(f.hash)})
	}
	return []byte(jcsObject{
		"scope": "container", "container_id": c.info.ContainerID.String(), "signed_at": now, "files": files,
	}.jcs()), nil
}

// ---------------------------------------------------------------------------
// RFC 8785 canonical JSON for strings, integers, arrays and objects

type jcsObject map[string]any

func (o jcsObject) jcs() string {
	var b strings.Builder
	writeJCS(&b, o)
	return b.String()
}

func writeJCS(b *strings.Builder, v any) {
	switch v := v.(type) {
	case string:
		writeJCSString(b, v)
	case int64:
		b.WriteString(strconv.FormatInt(v, 10))
	case []any:
		b.WriteByte('[')
		for i, item := range v {
			if i > 0 {
				b.WriteByte(',')
			}
			writeJCS(b, item)
		}
		b.WriteByte(']')
	case jcsObject:
		keys := make([]string, 0, len(v))
		for k := range v {
			keys = append(keys, k)
		}
		sort.Strings(keys) // the keys are ASCII: byte order is UTF-16 order
		b.WriteByte('{')
		for i, k := range keys {
			if i > 0 {
				b.WriteByte(',')
			}
			writeJCSString(b, k)
			b.WriteByte(':')
			writeJCS(b, v[k])
		}
		b.WriteByte('}')
	default:
		panic(fmt.Sprintf("amqhora: no canonical JSON for %T", v))
	}
}

func writeJCSString(b *strings.Builder, s string) {
	b.WriteByte('"')
	for _, r := range s {
		switch r {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '\b':
			b.WriteString(`\b`)
		case '\t':
			b.WriteString(`\t`)
		case '\n':
			b.WriteString(`\n`)
		case '\f':
			b.WriteString(`\f`)
		case '\r':
			b.WriteString(`\r`)
		default:
			if r < 0x20 {
				fmt.Fprintf(b, `\u%04x`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte('"')
}
