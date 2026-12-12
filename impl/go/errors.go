package amqhora

import (
	"errors"
	"fmt"
)

// Code identifies why an operation failed. The values are the same in every
// implementation of the format.
type Code string

const (
	CodeNotFound           Code = "NOT_FOUND"
	CodeIDTaken            Code = "ID_TAKEN"
	CodeHardDeleted        Code = "HARD_DELETED"
	CodeInvalidName        Code = "INVALID_NAME"
	CodeNotAFolder         Code = "NOT_A_FOLDER"
	CodeIsRoot             Code = "IS_ROOT"
	CodeNameTaken          Code = "NAME_TAKEN"
	CodeCycle              Code = "CYCLE"
	CodeInTrash            Code = "IN_TRASH"
	CodeNotInTrash         Code = "NOT_IN_TRASH"
	CodeNotDeletable       Code = "NOT_DELETABLE"
	CodeNotAFile           Code = "NOT_A_FILE"
	CodeNestedTooDeep      Code = "NESTED_TOO_DEEP" // a node would be more than 255 levels below the root
	CodeNotWritable        Code = "NOT_WRITABLE"
	CodeInvalidMediaType   Code = "INVALID_MEDIA_TYPE"
	CodeInvalidText        Code = "INVALID_TEXT"
	CodeVersionTooLong     Code = "VERSION_TOO_LONG" // the new version string would be longer than 255 bytes
	CodeCorrupt            Code = "CORRUPT"          // content does not match its hash or size, or quick_check found damage (a broken CHECK constraint, too)
	CodeInvalidProperty    Code = "INVALID_PROPERTY"
	CodeNotAContainer      Code = "NOT_A_CONTAINER"
	CodeUnsupportedVersion Code = "UNSUPPORTED_VERSION"
	CodeIsHead             Code = "IS_HEAD" // the current version cannot go to the trash
	CodeInvalidPreview     Code = "INVALID_PREVIEW"
	CodeNotEncrypted       Code = "NOT_ENCRYPTED"   // sealing needs a password or key first
	CodeLocked             Code = "LOCKED"          // the data key is needed: Unlock first
	CodeWrongKey           Code = "WRONG_KEY"       // the password or key unlocks nothing
	CodeLastKey            Code = "LAST_KEY"        // the last password or key cannot be removed
	CodeInvalidKey         Code = "INVALID_KEY"     // a password of 1 to 1,024 bytes, a key of 32
	CodeSigned             Code = "SIGNED"          // a signed version cannot be sealed (again): its signature covers what is stored
	CodeOtherContainer     Code = "OTHER_CONTAINER" // a merge needs two copies of one container
	CodeInvalidTable       Code = "INVALID_TABLE"   // an extension table's name is not x_… or cache_… with a-z, 0-9 and _
	CodeInvalidQuery       Code = "INVALID_QUERY"   // a search query or limit that cannot be run
)

// Error is a failed operation that broke a rule of the format, with the code
// of the rule. The container is unchanged.
//
// Compare with the Err values using errors.Is, or read Code with errors.As.
// Err, if set, is the error behind the code, such as SQLite's error about a
// damaged file; errors.Is and errors.As reach it too.
type Error struct {
	Code    Code
	Message string
	Err     error
}

func (e *Error) Error() string {
	s := "amqhora: " + string(e.Code)
	if e.Message != "" {
		s += ": " + e.Message
	}
	if e.Err != nil {
		s += ": " + e.Err.Error()
	}
	return s
}

// Unwrap returns the error behind the code, if any.
func (e *Error) Unwrap() error { return e.Err }

// Is reports whether target is an *Error with the same code, so that
// errors.Is(err, ErrNameTaken) works for every NAME_TAKEN error.
func (e *Error) Is(target error) bool {
	t, ok := target.(*Error)
	return ok && t.Code == e.Code
}

// Sentinel errors for errors.Is.
var (
	ErrNotFound           = &Error{Code: CodeNotFound}
	ErrIDTaken            = &Error{Code: CodeIDTaken}
	ErrHardDeleted        = &Error{Code: CodeHardDeleted}
	ErrInvalidName        = &Error{Code: CodeInvalidName}
	ErrNotAFolder         = &Error{Code: CodeNotAFolder}
	ErrIsRoot             = &Error{Code: CodeIsRoot}
	ErrNameTaken          = &Error{Code: CodeNameTaken}
	ErrCycle              = &Error{Code: CodeCycle}
	ErrInTrash            = &Error{Code: CodeInTrash}
	ErrNotInTrash         = &Error{Code: CodeNotInTrash}
	ErrNotDeletable       = &Error{Code: CodeNotDeletable}
	ErrNotAFile           = &Error{Code: CodeNotAFile}
	ErrNestedTooDeep      = &Error{Code: CodeNestedTooDeep}
	ErrNotWritable        = &Error{Code: CodeNotWritable}
	ErrInvalidMediaType   = &Error{Code: CodeInvalidMediaType}
	ErrInvalidText        = &Error{Code: CodeInvalidText}
	ErrVersionTooLong     = &Error{Code: CodeVersionTooLong}
	ErrCorrupt            = &Error{Code: CodeCorrupt}
	ErrInvalidProperty    = &Error{Code: CodeInvalidProperty}
	ErrNotAContainer      = &Error{Code: CodeNotAContainer}
	ErrUnsupportedVersion = &Error{Code: CodeUnsupportedVersion}
	ErrIsHead             = &Error{Code: CodeIsHead}
	ErrInvalidPreview     = &Error{Code: CodeInvalidPreview}
	ErrNotEncrypted       = &Error{Code: CodeNotEncrypted}
	ErrLocked             = &Error{Code: CodeLocked}
	ErrWrongKey           = &Error{Code: CodeWrongKey}
	ErrLastKey            = &Error{Code: CodeLastKey}
	ErrInvalidKey         = &Error{Code: CodeInvalidKey}
	ErrSigned             = &Error{Code: CodeSigned}
	ErrOtherContainer     = &Error{Code: CodeOtherContainer}
	ErrInvalidTable       = &Error{Code: CodeInvalidTable}
	ErrInvalidQuery       = &Error{Code: CodeInvalidQuery}
)

// ErrInvalidArgument is the cause of an error about an argument that no
// container could accept, such as an option out of range or a byte range
// outside the content: errors.Is(err, ErrInvalidArgument). It is not an
// *Error: the format has no code for it. Most are found before anything is
// read from the container; a signer whose signature does not verify with
// its public key only after the signing checks, since the signer runs after
// them.
var ErrInvalidArgument = errors.New("amqhora: invalid argument")

// invalidArgument returns an error about an argument that matches
// ErrInvalidArgument.
func invalidArgument(format string, args ...any) error {
	return fmt.Errorf("%w: %s", ErrInvalidArgument, fmt.Sprintf(format, args...))
}

// ErrClosed is returned after Close by every method of a container, or of
// its groups, that returns an error, except Close itself, which does
// nothing the second time. Encryption.Lock does nothing and
// Encryption.IsUnlocked reports false; Info still returns what it did. It
// is not an *Error: it says nothing about the file.
var ErrClosed = errors.New("amqhora: the container is closed")

func fail(code Code, format string, args ...any) error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...)}
}

// failWith is fail with the error behind the code.
func failWith(code Code, cause error, format string, args ...any) error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...), Err: cause}
}
