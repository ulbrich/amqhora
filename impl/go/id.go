package amqhora

import (
	"encoding/hex"
	"fmt"
)

// ID identifies a node: a UUID, stored as 16 bytes. New IDs are UUIDv7.
type ID [16]byte

// RootID is the ID of the root folder: the nil UUID.
var RootID ID

// ParseID parses a UUID with or without dashes, e.g.
// "0190f5e2-7b1c-7d3e-8f00-0123456789ab".
func ParseID(s string) (ID, error) {
	var id ID
	h := s
	if len(s) == 36 {
		if s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
			return id, fmt.Errorf("amqhora: invalid ID %q", s)
		}
		h = s[:8] + s[9:13] + s[14:18] + s[19:23] + s[24:]
	}
	if len(h) != 32 {
		return id, fmt.Errorf("amqhora: invalid ID %q", s)
	}
	if _, err := hex.Decode(id[:], []byte(h)); err != nil {
		return id, fmt.Errorf("amqhora: invalid ID %q", s)
	}
	return id, nil
}

// MustParseID is ParseID that panics on error, for constants and tests.
func MustParseID(s string) ID {
	id, err := ParseID(s)
	if err != nil {
		panic(err)
	}
	return id
}

// String returns the UUID in its usual form with dashes.
func (id ID) String() string {
	h := id.Hex()
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}

// Hex returns 32 lowercase hex digits, the form of the conformance tests.
func (id ID) Hex() string { return hex.EncodeToString(id[:]) }

// IsRoot reports whether id is RootID.
func (id ID) IsRoot() bool { return id == RootID }

// MarshalText and UnmarshalText make IDs work with encoding/json and friends.
func (id ID) MarshalText() ([]byte, error) { return []byte(id.String()), nil }

func (id *ID) UnmarshalText(b []byte) error {
	v, err := ParseID(string(b))
	if err != nil {
		return err
	}
	*id = v
	return nil
}

func idFromBytes(b []byte) (ID, error) {
	var id ID
	if len(b) != len(id) {
		return id, fmt.Errorf("amqhora: stored ID has %d bytes", len(b))
	}
	copy(id[:], b)
	return id, nil
}
