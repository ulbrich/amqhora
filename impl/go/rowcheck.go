package amqhora

import (
	"database/sql"
	"strings"
)

// The checks of this file hold every value a read takes from a row to the
// schema's domain: its CHECK constraints, which SQLite does not check on a
// connection opened read-only (SPECIFICATION R10). A value outside it is
// damage (ErrCorrupt), whether a read hands it on or acts on it. Times and
// change_count may hold any 64-bit value (SPECIFICATION 2.7).

const (
	sealedCipher       = "xchacha20poly1305" // blobs.encryption and previews.encryption of a sealed row
	compressionDeflate = "deflate"           // blobs.compression a newer format version reads
	maxSignerBytes     = 1 << 10
	maxKeyLabelBytes   = 1 << 10
)

// nullText is a nullable TEXT column scanned into any.
func nullText(v any) sql.NullString {
	switch t := v.(type) {
	case string:
		return sql.NullString{String: t, Valid: true}
	case []byte:
		return sql.NullString{String: string(t), Valid: true}
	}
	return sql.NullString{}
}

func corruptRow(table string) error {
	return fail(CodeCorrupt, "a row of %s is outside the schema's domain", table)
}

// checkNodeRow checks the values of a node row that the schema's CHECK
// constraints cover; the IDs are checked where they are read.
func checkNodeRow(kind string, parent, head []byte, name any, mac []byte, writable, deletable int64,
	keep, deleted sql.NullInt64) error {
	root := kind == string(KindRoot)
	ok := (root || kind == string(KindFolder) || kind == string(KindFile)) && root == (parent == nil) &&
		(writable == 0 || writable == 1) && (deletable == 0 || deletable == 1) && (!keep.Valid || keep.Int64 >= 0) &&
		(kind == string(KindFile) || head == nil && keep.Valid && keep.Int64 == 0)
	if ok && root {
		s, text := name.(string)
		ok = text && s == "" && !deleted.Valid
	} else if ok {
		switch n := name.(type) {
		case string:
			ok = ValidName(n) && mac == nil
		case []byte:
			ok = len(mac) == 32
		default:
			ok = false
		}
	}
	if !ok {
		return corruptRow("nodes")
	}
	return nil
}

// checkVersionRow checks a version's label, media type, comment and author.
func checkVersionRow(label, mediaType string, comment, createdBy any) error {
	if !storedLabel(label) || !storedMediaType(mediaType) || !storedNote(comment, maxCommentBytes) ||
		!storedNote(createdBy, maxCreatedByBytes) {
		return corruptRow("versions")
	}
	return nil
}

// storedLabel is the schema's CHECK of versions.version: at most 255 bytes,
// numbers from 1 without leading zeros, separated by single dots.
func storedLabel(s string) bool {
	if len(s) == 0 || len(s) > maxVersionBytes || s[0] < '1' || s[0] > '9' || s[len(s)-1] == '.' ||
		strings.Contains(s, "..") || strings.Contains(s, ".0") {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] != '.' && (s[i] < '0' || s[i] > '9') {
			return false
		}
	}
	return true
}

// storedMediaType is the schema's CHECK of versions.media_type, which is
// looser than ValidMediaType: at most 255 bytes, GLOB
// '[A-Za-z0-9]*/[A-Za-z0-9]*'.
func storedMediaType(s string) bool {
	if len(s) == 0 || len(s) > maxMediaTypeBytes || !isAlnum(s[0]) {
		return false
	}
	for i := 1; i+1 < len(s); i++ {
		if s[i] == '/' && isAlnum(s[i+1]) {
			return true
		}
	}
	return false
}

// storedNote reports whether a comment or author is NULL, sealed (a BLOB)
// or text of at most limit bytes.
func storedNote(v any, limit int) bool {
	switch t := v.(type) {
	case nil, []byte:
		return true
	case string:
		return len(t) <= limit
	}
	return false
}

// checkBlobRow checks a blob's size, compression and encryption.
func checkBlobRow(size int64, compression, encryption sql.NullString) error {
	if size < 0 || compression.Valid && compression.String != compressionDeflate ||
		encryption.Valid && encryption.String != sealedCipher {
		return corruptRow("blobs")
	}
	return nil
}

// checkChunkRow checks a chunk's position and size.
func checkChunkRow(seq, size int64) error {
	if seq < 0 || size < 1 || size > MaxChunkSize {
		return corruptRow("blob_chunks")
	}
	return nil
}

// checkPropertyRow checks a property of the container or of a node: a key
// of 1 to 255 bytes and a text value of at most 64 KiB.
func checkPropertyRow(table, key string, value any) error {
	if s, text := value.(string); len(key) < 1 || len(key) > maxPropertyKeyBytes || text && len(s) > maxPropertyValueBytes {
		return corruptRow(table)
	}
	return nil
}

// checkPreviewRow checks a preview's size, media type and encryption.
func checkPreviewRow(maxPx int64, mediaType string, encryption sql.NullString) error {
	if maxPx < MinPreviewPx || maxPx > MaxPreviewPx ||
		mediaType != "image/png" && mediaType != "image/jpeg" && mediaType != "image/webp" ||
		encryption.Valid && encryption.String != sealedCipher {
		return corruptRow("previews")
	}
	return nil
}

// checkSignatureRow checks a signature's scope, scheme, version, key and
// signer.
func checkSignatureRow(scope, scheme string, version []byte, signer sql.NullString, publicKey, signature []byte) error {
	ok := (scope == "version" || scope == "container") && (scheme == "ed25519" || scheme == "cms") &&
		(scope == "version") == (version != nil) && (!signer.Valid || len(signer.String) <= maxSignerBytes) &&
		(scheme != "ed25519" || publicKey != nil && len(publicKey) == 32 && len(signature) == 64)
	if !ok {
		return corruptRow("signatures")
	}
	return nil
}

// checkTombstoneRow checks a tombstone's kind against its file and version.
func checkTombstoneRow(kind string, node []byte, version sql.NullString) error {
	ok := kind == "node" && node == nil && !version.Valid || kind == "version" && node != nil && version.Valid
	if !ok {
		return corruptRow("tombstones")
	}
	return nil
}

// checkExtensionRow checks an entry of the register of extension tables.
func checkExtensionRow(name, purpose string, owner sql.NullString) error {
	ok := ValidExtensionName(name) && len(purpose) >= 1 && len(purpose) <= maxExtensionPurposeBytes &&
		(!owner.Valid || len(owner.String) >= 1 && len(owner.String) <= maxExtensionOwnerBytes)
	if !ok {
		return corruptRow("extension_tables")
	}
	return nil
}

// checkKeyRow checks a key wrapping's IDs, key derivation and label.
func checkKeyRow(id, keyID []byte, kdf string, params, label sql.NullString) error {
	ok := len(id) == 16 && len(keyID) == 16 && (kdf == "argon2id" || kdf == "raw") &&
		(kdf == "argon2id") == params.Valid && (!label.Valid || len(label.String) <= maxKeyLabelBytes)
	if !ok {
		return corruptRow("encryption_keys")
	}
	return nil
}
