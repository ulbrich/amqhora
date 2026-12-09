package amqhora

import (
	"fmt"
	"time"
)

// Kind is what a node is.
type Kind string

const (
	KindRoot   Kind = "root"
	KindFolder Kind = "folder"
	KindFile   Kind = "file"
)

// Node is one entry of the tree: the root, a folder or a file.
type Node struct {
	ID          ID
	Parent      *ID // nil only for the root
	Kind        Kind
	Name        string // empty only for the root, and for a sealed name while locked
	NameSealed  bool   // whether the name is sealed (stored encrypted)
	Head        *ID    // files only: the current version; nil while the file has no content
	IsWritable  bool   // whether the content may change; renaming and moving are always allowed
	IsDeletable bool
	KeepCopies  int       // files only: previous versions kept per branch when pruning; KeepAll keeps every version
	ChangeCount int64     // counts every change to this node
	CreatedAt   time.Time // UTC, millisecond precision
	UpdatedAt   time.Time // last content change
	ChangedAt   time.Time // last change of name, parent, flags or trash state
	DeletedAt   time.Time // zero unless the node itself is in the trash

	nameMac []byte // sealed names only
}

// IsRoot reports whether n is the root folder.
func (n Node) IsRoot() bool { return n.Kind == KindRoot }

// IsFolder reports whether n is a folder other than the root.
func (n Node) IsFolder() bool { return n.Kind == KindFolder }

// IsFile reports whether n is a file.
func (n Node) IsFile() bool { return n.Kind == KindFile }

// IsDeleted reports whether n itself is soft-deleted; see Container.IsInTrash
// for nodes inside a soft-deleted folder.
func (n Node) IsDeleted() bool { return !n.DeletedAt.IsZero() }

func (n Node) String() string {
	return fmt.Sprintf("Node(%s %q %s)", n.Kind, n.Name, n.ID)
}
