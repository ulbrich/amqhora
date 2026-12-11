# amqhora (Go)

The Go implementation of [Amqhora](../../README.md): one SQLite database that
holds a tree of folders and versioned files. The format is defined in
[SPECIFICATION.md](../../SPECIFICATION.md).

## Install

```sh
go get github.com/ulbrich/amqhora/impl/go
```

Go 1.26 or later. SQLite comes from `modernc.org/sqlite`, a pure-Go build of a
current SQLite, so no C compiler is needed and the minimum SQLite version the
format needs (3.38) is always met.

## Quick start

```go
import amqhora "github.com/ulbrich/amqhora/impl/go"

ctx := context.Background()
c, err := amqhora.Create(ctx, "notes.amqhora") // Open for an existing file, Memory for one in memory
if err != nil {
	return err
}
defer c.Close()

docs, err := c.CreateFolder(ctx, amqhora.RootID, "Docs")
readme, err := c.CreateFile(ctx, docs, "readme.md")

err = c.SetKeepCopies(ctx, readme, amqhora.KeepAll) // the default keeps only the newest per branch
v1, err := c.Write(ctx, readme, []byte("# Notes"), "text/markdown",
	amqhora.WithComment("First draft"), amqhora.WithAuthor("Jane Doe"))
_, err = c.Write(ctx, readme, []byte("# Notes\n\nMilk."), "text/markdown")
content, err := c.Read(ctx, readme) // nil while a file has no content
fmt.Printf("%s\n", content)
err = c.SetHead(ctx, readme, v1)                                  // back to "1"
_, err = c.Write(ctx, readme, []byte("# Ideas"), "text/markdown") // a branch: "1.1.1"
versions, err := c.Versions(ctx, readme)                          // oldest first
for _, v := range versions {
	fmt.Println(v.Label, v.Comment) // 1 First draft, 2, 1.1.1
}

err = c.Trash().Delete(ctx, docs)  // to the trash, with everything in it
err = c.Trash().Restore(ctx, docs) // and back; RestoreAs takes a new name

err = c.NodeProperties().Set(ctx, readme, amqhora.PropertyPurpose,
	"Shopping notes. Append items; never delete the history.")
hits, err := c.Search().Query(ctx, "shopping", 10)
for _, h := range hits {
	fmt.Println(h.Path, h.Snippet) // Docs/readme.md [Shopping] notes. …
}

_, err = c.CreateFolder(ctx, amqhora.RootID, "Docs")
if errors.Is(err, amqhora.ErrNameTaken) { /* the same code in every language */ }
```

`CreateFileWithContent` creates a file with its first version in one
transaction, so a failed write leaves no empty file behind.

## API groups

The tree and the content are methods of `*Container`: `CreateFolder`,
`CreateFile`, `CreateFileWithContent`, `CreateFileFrom`, `Rename`, `Move`,
`MoveAs`, `Copy`, `CopyAs`, `Node`, `Role`, `Children`, `AllChildren`,
`NodeAt`, `PathOf`, `SetWritable`, `SetDeletable`, `Write`, `WriteFrom`, `Read`, `ReadVersion`, `OpenReader`
(with `ByteRange`, `StartAt`, `OfVersion`), `Version`, `Versions`, `SetHead`,
`Revert`, `SetKeepCopies`, `Export`, `Import`, `Merge` and `Info`. The rest is
grouped:

| Group | Methods |
|---|---|
| `Trash()` | `Delete`, `Restore`, `RestoreAs`, `Purge`, `Empty`, `Contains`, `DeleteVersion`, `RestoreVersion` |
| `Properties()` | `Get`, `All`, `Set`, `Remove`: the app's metadata of the container |
| `NodeProperties()` | `Get`, `All`, `Set`, `Remove`: metadata per node; keys `PropertyTitle`, `PropertyPurpose`, … |
| `Previews()` | `Set`, `Get`, `All`, `Remove`, `SetContainer`, `Container`, `UseAsContainer` |
| `Encryption()` | `AddPassword`, `AddKey`, `Unlock`, `UnlockWithKey`, `Lock`, `IsUnlocked`, `Keys`, `RemoveKey`, `Seal`, `RekeyWithPassword`, `RekeyWithKey` |
| `Signatures()` | `SignVersion`, `SignContainer` (any `crypto.Signer` with an Ed25519 key), `Verify`, `All`, `OfVersion` |
| `Extensions()` | `Register`, `Get`, `All`, `Remove`: the register of `x_…` and `cache_…` tables |
| `Search()` | `Query`, `Refresh`, `Drop` |
| `Maintenance()` | `Check`, `Repair`, `Compact`, `CleanCopy`, `CollectGarbage`, `Dump` |

Options are functional: `WithComment`, `WithAuthor` and `Sealed()` for
versions, `SealedName()` for nodes, `ImportSealed()` for imports, and
`WithChunkSize`, `WithDocumentType`, `WithCreatedBy`, `WithClock`,
`WithIDSource`, `WithRandom` and `WithArgon2` for `Create` and `Open`.

## Errors

- A broken rule of the format returns an `*amqhora.Error`. Its `Code` (such
  as `NAME_TAKEN`) is the same in every implementation. Compare with
  `errors.Is(err, amqhora.ErrNameTaken)`, or read it with `errors.As`.
- Other errors come from the file system, SQLite or the context.
- A failed operation changes nothing. An operation that would change nothing
  (renaming to the same name) succeeds without a new timestamp or change
  count.

## Concurrency

- Every operation takes a `context.Context`; cancelling it rolls the
  operation back.
- A `Container` is safe for concurrent use. Its operations run one at a time
  on one SQLite connection.
- Signing calls the key outside any transaction of the file: the checks run
  in a read transaction, the key signs, and the checks run again in the write
  transaction. Argon2id runs outside the write transaction in the same way.

## Platform notes

- `modernc.org/sqlite` is a translation of SQLite's C code to Go. It applies
  `SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()` values of rule R10 on
  every connection, and has FTS5 for search.
- Cryptography comes from the standard library (`crypto/ed25519`,
  `crypto/hkdf`, `crypto/hmac`) and `golang.org/x/crypto` (XChaCha20-Poly1305,
  Argon2id).
- Folder exports keep file times to the millisecond where the file system
  can.

## Tests

```sh
make go-test    # from the repository root; make go-vet for gofmt and go vet
```

`conformance_test.go` runs every case in [`../../conformance/`](../../conformance/README.md);
unit tests cover what the conformance tests cannot reach, such as damaged
files and rollback.

Licence: MIT or Apache-2.0, at your option.
