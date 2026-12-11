package amqhora

import "fmt"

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

// Error is a failed operation. The container is unchanged.
//
// Compare with the Err values using errors.Is, or read Code with errors.As.
type Error struct {
	Code    Code
	Message string
}

func (e *Error) Error() string {
	if e.Message == "" {
		return "amqhora: " + string(e.Code)
	}
	return fmt.Sprintf("amqhora: %s: %s", e.Code, e.Message)
}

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

func fail(code Code, format string, args ...any) error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...)}
}
