package amqhora

import (
	"strings"
	"unicode/utf8"
)

// Limits of the format, in bytes of UTF-8.
const (
	maxNameBytes          = 255
	maxMediaTypeBytes     = 255
	maxCommentBytes       = 64 << 10
	maxCreatedByBytes     = 1 << 10
	maxPropertyKeyBytes   = 255
	maxPropertyValueBytes = 64 << 10
	maxVersionBytes       = 255 // the schema's CHECK constraint enforces it too
)

// maxDepth is the deepest a node may be: the root has depth 0, a node in the
// root 1.
const maxDepth = 255

// ValidName reports whether a name is allowed: valid UTF-8 of 1 to 255 bytes,
// not "." or "..", no "/", no C0 control characters or DEL. Names are stored and
// compared exactly as given; pass them in Unicode NFC.
func ValidName(name string) bool {
	if len(name) < 1 || len(name) > maxNameBytes || name == "." || name == ".." || !utf8.ValidString(name) {
		return false
	}
	for _, r := range name {
		if r == '/' || r < 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}

// ValidMediaType reports whether s is "type/subtype", optionally followed by
// ";" and parameters in printable ASCII, at most 255 bytes.
func ValidMediaType(s string) bool {
	if len(s) > maxMediaTypeBytes {
		return false
	}
	main, params, _ := strings.Cut(s, ";")
	typ, sub, ok := strings.Cut(main, "/")
	if !ok || !mediaTypeName(typ) || !mediaTypeName(sub) {
		return false
	}
	for i := 0; i < len(params); i++ {
		if params[i] < 0x20 || params[i] > 0x7e {
			return false
		}
	}
	return true
}

func mediaTypeName(s string) bool {
	if s == "" || !isAlnum(s[0]) {
		return false
	}
	for i := 0; i < len(s); i++ {
		if !isAlnum(s[i]) && !strings.ContainsRune("!#$&^_.+-", rune(s[i])) {
			return false
		}
	}
	return true
}

func isAlnum(b byte) bool {
	return 'a' <= b && b <= 'z' || 'A' <= b && b <= 'Z' || '0' <= b && b <= '9'
}

func checkName(name string) error {
	if !ValidName(name) {
		return fail(CodeInvalidName, "invalid name (%d UTF-8 bytes)", len(name))
	}
	return nil
}
