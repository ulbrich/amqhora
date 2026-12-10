# amqhora (Go)

The Go implementation of [Amqhora](../../README.md), an open file format that
stores a tree of versioned files in a single SQLite database.

> Early development: the folder tree, content and versions are implemented and
> pass all conformance tests. Streaming, merging, encryption, signatures and
> previews follow.

```go
import amqhora "github.com/ulbrich/amqhora/impl/go"

ctx := context.Background()
c, err := amqhora.Create(ctx, "notes.amqhora") // amqhora.Open for an existing file
if err != nil {
	return err
}
defer c.Close()

docs, err := c.CreateFolder(ctx, amqhora.RootID, "Docs")
readme, err := c.CreateFile(ctx, docs, "readme.md")
err = c.SoftDelete(ctx, docs) // to the trash
err = c.Restore(ctx, docs)    // and back; RestoreAs takes a new name
path, err := c.PathOf(ctx, readme) // "Docs/readme.md"

v1, err := c.Write(ctx, readme, []byte("# Notes"), "text/markdown",
	amqhora.WithComment("First draft"), amqhora.WithAuthor("Jane Doe"))
v2, err := c.Write(ctx, readme, []byte("# Notes\n"), "text/markdown")
err = c.SetHead(ctx, readme, v1)          // back to "1"; the next Write branches: "1.1.1"
_, err = c.Revert(ctx, readme, v2)        // or copy v2 as a new version on top
content, err := c.Read(ctx, readme)       // nil while a file has no content
versions, err := c.Versions(ctx, readme)  // oldest first; Label is "1", "2", "1.1.1", …
// a file with version "1" in one transaction: no empty file if the write fails;
// takes NodeOption and VersionOption values
todo, err := c.CreateFileWithContent(ctx, docs, "todo.txt", []byte("milk"), "text/plain",
	amqhora.WithComment("First"))

if errors.Is(err, amqhora.ErrNameTaken) { ... }
```

- Failed operations change nothing. A broken rule of the format returns an
  `*amqhora.Error`; its `Code` (such as `NAME_TAKEN`) is the same in every
  implementation. Compare with `errors.Is(err, amqhora.ErrNameTaken)` or read
  it with `errors.As`. Other errors come from the file system, SQLite or the
  context.
- An operation that would change nothing (renaming to the same name, say)
  succeeds and changes nothing: no timestamp, no change count.
- Every operation takes a `context.Context`; cancelling it rolls the operation
  back.
- A `Container` is safe for concurrent use; its operations run one at a time
  on one SQLite connection.
- `WithClock` and `WithIDSource` replace the clock and the ID source, which
  the conformance tests use. New IDs are UUIDv7.
- `modernc.org/sqlite` is a pure-Go build of a current SQLite, so the minimum
  version the format needs is always met, and no C compiler is needed.
- Content is stored once per SHA-256 and split into chunks of
  `WithChunkSize` bytes (default 4 MiB, at most 64 MiB), fixed when the
  container is created.
- `Info` returns the typed container metadata (ID, creation time, creator,
  document type set with `WithDocumentType`, chunk size). Apps keep their own metadata
  as text with `SetProperty`, `Property`, `Properties` and `RemoveProperty`.
- `amqhora.Memory` as the path makes a container in memory.

## Tests

```sh
make go-test    # from the repository root
```

`conformance_test.go` runs every case in `../../conformance/`.

License: MIT or Apache-2.0, at your option.
