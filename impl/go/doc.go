// Package amqhora reads and writes Amqhora containers: one SQLite database
// that holds a tree of folders and versioned files.
//
// Every operation runs in its own transaction and either succeeds completely
// or changes nothing. An operation that would change nothing, such as
// renaming a node to its own name, succeeds without counting a change.
//
// A broken rule of the format returns an *Error. The checks, and their order,
// follow the specification (spec/Amqhora/Tree.lean and Content.lean), so the
// error codes are the same in every implementation. Any other error comes
// from the file system, SQLite or the context:
//
//	c, err := amqhora.Create(ctx, "notes.amqhora")
//	if err != nil { ... }
//	defer c.Close()
//	docs, err := c.CreateFolder(ctx, amqhora.RootID, "Docs")
//	...
//	if errors.Is(err, amqhora.ErrNameTaken) { ... }
//
// A Container is safe for concurrent use; its operations run one at a time.
package amqhora
