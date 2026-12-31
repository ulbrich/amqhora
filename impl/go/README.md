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
c, err := amqhora.Create(ctx, "notes.amqhora") // Open for an existing file; amqhora.Memory as the path for one in memory
if err != nil {
	return err
}
defer c.Close()

docs, err := c.CreateFolder(ctx, amqhora.RootID, "Docs")
readme, err := c.CreateFile(ctx, docs, "readme.md", // with its first version, "1"
	amqhora.WithContent(amqhora.Bytes([]byte("# Notes"))), amqhora.WithMediaType("text/markdown"),
	amqhora.WithComment("First draft"), amqhora.WithAuthor("Jane Doe"))
node, err := c.Node(ctx, readme)
v1 := *node.Head // the first version is the file's current one

err = c.SetKeepCopies(ctx, readme, amqhora.KeepAll) // a new file keeps 3 previous versions per branch
_, err = c.Write(ctx, readme, amqhora.Bytes([]byte("# Notes\n\nMilk."))) // "2", text/markdown like "1"
content, err := c.Read(ctx, readme) // nil while a file has no content
fmt.Printf("%s\n", content)
err = c.SetHead(ctx, readme, v1)                                // back to "1"
_, err = c.Write(ctx, readme, amqhora.Bytes([]byte("# Ideas"))) // a branch: "1.1.1"
draft, err := os.Open("draft.md")
defer draft.Close()
_, err = c.Write(ctx, readme, amqhora.Stream(draft)) // read chunk by chunk: "1.1.2"
versions, err := c.Versions(ctx, readme)             // oldest first
for _, v := range versions {
	fmt.Println(v.Label, v.Comment) // 1 First draft, 2, 1.1.1, 1.1.2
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

Content is `amqhora.Bytes(b)` in memory or `amqhora.Stream(r)`, read from an
`io.Reader` chunk by chunk so that it never has to fit in memory. `CreateFile`
with `WithContent` makes a file with its first version in one transaction,
so a failed write leaves no empty file behind; without it, the file has no
content yet, and a version option (`WithMediaType`, …) is
`ErrInvalidArgument`. Without `WithMediaType`, a version gets the media type of the
file's current one (`application/octet-stream` for the first).

## API groups

The tree and the content are methods of `*Container`: `CreateFolder`,
`CreateFile`, `Rename`, `Move`,
`MoveAs`, `Copy`, `CopyAs`, `Root`, `Node`, `Role`, `Children`, `AllChildren`,
`NodeAt`, `PathOf`, `SetWritable`, `SetDeletable`, `Write`,
`Read`, `ReadVersion`, `OpenReader` (with
`ByteRange`, `StartAt`, `OfVersion`; a `*ContentReader` is an
`io.ReadCloser`, tells the size of the whole content with `ContentSize`,
hands out whole chunks with `NextChunk`, and
`TakeCheck` moves the hash check of a whole read to the caller, to run in
another goroutine), `Version`, `Versions`, `SetHead`,
`Revert`, `SetKeepCopies`, `Export`, `Import`, `Merge` and `Info`.
`WithTransaction` writes your own rows in a new version's transaction (see
"Your own tables and SQL"). `PortableName` and `PortableNameKey` tell whether a name can be
exported to a folder (the same rule in every library). `ValidName`,
`ValidMediaType` and `ValidExtensionName` tell whether a value meets the
format's rules before a call does, `PreviewMediaType` names the media type of
a preview image from its first bytes, and `ParseID` reads an ID in its text
form. The rest is grouped:

| Group | Methods |
|---|---|
| `Trash()` | `Delete`, `Restore`, `RestoreAs`, `Purge`, `Empty`, `Contains`, `DeleteVersion`, `RestoreVersion` |
| `Properties()` | `Get`, `All`, `Set`, `Remove`: the app's metadata of the container |
| `NodeProperties()` | `Get`, `All`, `Set`, `Remove`: metadata per node; keys `PropertyTitle`, `PropertyPurpose`, … |
| `Previews()` | `Set`, `Get`, `All`, `Remove`, `SetContainer`, `Container`, `UseAsContainer` |
| `Encryption()` | `AddPassword`, `AddKey`, `Unlock`, `UnlockWithKey`, `Lock`, `IsUnlocked`, `Keys`, `RemoveKey`, `Seal`, `RekeyWithPassword`, `RekeyWithKey`, `SealValue`, `OpenValue` |
| `Signatures()` | `SignVersion`, `SignContainer` (any `crypto.Signer` with an Ed25519 key), `Verify`, `All`, `OfVersion` |
| `Extensions()` | `Register`, `Get`, `All`, `Remove`: the register of `x_…` and `cache_…` tables |
| `Search()` | `Query`, `Refresh`, `Drop` |
| `Maintenance()` | `Check`, `Repair`, `Compact`, `CleanCopy`, `CollectGarbage` |

Options are functional: `WithMediaType`, `WithComment`, `WithAuthor`,
`WithSealing(SealingLikeCurrent | SealingSealed | SealingPlain)` and
`WithTransaction` for versions, of `Write` and of the first version of
`CreateFile` (the default seals a new version like the file's current one,
and `Revert` also like the old one; `Revert` copies the old version's media
type and refuses `WithMediaType` and `WithTransaction`), `WithSealedName()`
for folders and files, `WithContent` for files, `ImportSealed()` (names
and content), `ImportWithSealing` (content alone), `ImportUpdatingExisting()`,
`ImportWithComment`, `ImportWithAuthor` and `WithMediaTypeOf` for imports,
`WithChunkSize`, `WithDocumentType` and `WithCreatedBy` for `Create`, and
`WithFullSync` (which makes every commit reach the disk on macOS and iOS,
for the package's connection and those of `OpenAppDB`) for `Create` and
`Open`. `ReadOnly()` opens a
file for reading only: SQLite's read-only mode and `PRAGMA query_only`, so
every write fails with the driver's error (`SQLITE_READONLY`) before its
own checks (a streamed write and `Compact` too, a streamed write before it
reads its source, `Import` before it checks its target or reads its archive
or folder), and the file is never written, not even
by `Close` switching it back from WAL. `Search().Query` works: it keeps its
index in a temporary database of its own instead of the file's
`cache_search`, closed with the container; `Search().Drop` fails as a write.
Unlocking works, so sealed content can be read. `OpenAppDB` then opens read-only connections and
refuses `WithWAL()`. SQLite does not check CHECK constraints on a read-only
connection, so such an open lets a row that breaks one through (rule R10);
every read checks the values it takes from a row against the schema's
constraints instead and gives `ErrCorrupt` for one outside them, a `Merge`
from such a copy too.

`Import` adds a folder, ZIP file or SQLite Archive to a folder of the
container in one transaction. A file whose name is taken fails with
`ErrNameTaken`, unless `ImportUpdatingExisting()` lets the entry give that
file a new version: exactly what `Write` does with the import's sealing,
comment, author and media type, its checks and pruning included. A failure
at any entry undoes the whole import, updates and the versions their pruning
removed included. `Import` returns the number of files it created or
updated.

```go
n, err := c.Import(ctx, "site.zip", amqhora.ArchiveZIP, docs,
	amqhora.ImportUpdatingExisting(),
	amqhora.ImportWithComment("nightly sync"),
	amqhora.ImportWithSealing(amqhora.SealingPlain)) // plain also over sealed content
```

A write of a `Stream` returns an error of its reader as it is. An error of this package that the reader returns, such as
`ErrContentChanged` or an `*Error` from a `*ContentReader` of another
container, keeps its identity and code, as in every library.

## Errors

Errors come in three kinds:

- A broken rule of the format returns an `*amqhora.Error`. Its `Code` (such
  as `NAME_TAKEN`) is the same in every implementation. Compare with
  `errors.Is(err, amqhora.ErrNameTaken)`, or read it with `errors.As`. Its
  `Err` field holds the error behind the code, if any, such as SQLite's
  error about a damaged file; `errors.Is` and `errors.As` reach it.
- An argument that no container accepts (an option out of range, a byte
  range outside the content, an unknown archive format, a key that is not
  Ed25519, a signer whose signature does not verify with its public key)
  matches `amqhora.ErrInvalidArgument`. It is not an `*Error`.
- Everything else comes from the file system, SQLite or the context, or is
  one of the package's other sentinels: `ErrClosed` after `Close`,
  `ErrContentChanged` for a reader whose content went, `ErrSignedChanged`
  when the container changed while a signer ran, and the archive errors
  (`ErrDamagedArchive`, `ErrUnportableName`, `ErrTooLargeForZIP`).

A failed operation changes nothing. An operation that would change nothing
(renaming to the same name) succeeds without a new timestamp or change count.

Every operation that changes the container runs its checks first, in the
order of SPECIFICATION 3.3, in a function of its own (`checkMove`,
`checkWrite`, …) that only reads. Its writes follow in the same transaction
and draw IDs and random bytes only then. Nothing is written to be rolled
back.

## Concurrency

A `Container` is safe to use from several goroutines. Its operations take
turns on one SQLite connection, slow work (streams, imports, Argon2id,
signing) runs without its lock, and writes that arrive together share one
commit. Nothing below needs a setting; it explains what you may observe.

### Details

- Every operation takes a `context.Context`; cancelling it rolls the
  operation back. A caller waiting for another operation returns
  `ctx.Err()` as soon as its context ends.
- A `Container` is safe for concurrent use. Its operations run one at a time
  on one SQLite connection. After `Close`, which waits for the operation
  that runs, every method that returns an error returns `ErrClosed`, except
  `Close`, which does nothing the second time. `Encryption().Lock()` then
  does nothing, `Encryption().IsUnlocked()` reports false, and `Info()`
  still returns what it did.
- Work that takes long runs without the container's lock, so other callers
  go on meanwhile:
  - `Write` and `CreateFile` with a `Stream` draw their IDs and the time,
    check in a read transaction, read the stream into a temporary table,
    then check again and write in one write transaction.
  - `Import` checks the target folder in a read transaction, reads and
    inflates the archive into a temporary table, then checks and writes
    entry by entry in one write transaction. An error reading an entry comes
    at the place it would in one transaction.
  - Signing checks in a read transaction, calls the key, then checks again
    and stores the signature.
  - Argon2id runs outside any transaction, after a check of the context.
    `AddPassword` and `RekeyWithPassword` check in a read transaction, draw
    the new data key (if any) and the salt, derive once, then check again
    and read the data key to wrap again in the write transaction: the
    key-encryption key depends only on the password and the salt they drew,
    so they never derive twice nor under the lock. `Unlock` derives at most
    twice without the lock, each time checking afterwards that the wrapping
    it opened is unchanged; if it changed both times, the third derivation
    runs holding the lock, in a read transaction. So `Unlock` never gives
    up, but can hold the lock for one derivation when keys change
    concurrently.
  - `Merge` reads the other copy in one read transaction that lasts until
    its writes are done, so another connection cannot purge or rekey it in
    between. It holds a read lock on the other file all that time: with
    SQLite's rollback journal, a writer to that file waits for the merge, up
    to its busy timeout (5 s for this package), and then fails with
    `SQLITE_BUSY`.
- Writes from several goroutines at the same time share commits (group
  commit, in `commit.go`): a write that finishes while others are waiting
  for the lock or reading their content leaves its transaction open for
  them, each write in a savepoint of its own, and returns only once the
  group is committed. A failed write, or one that panics, rolls back only
  itself; a failed commit fails every write of the group. A write that
  fails while others are in its group commits them first, since its checks
  saw their changes: its error holds only if they commit, and it returns
  the commit's error if they do not (a streamed write's first checks run
  again instead). A statement of a write in a group runs to its end even
  if the write's context ends meanwhile, since SQLite may answer the
  interrupt by rolling back the whole transaction, the others' writes with
  it; the write then fails at its next statement, alone. A group stays open
  at most about as long as one commit takes, and any other call that takes
  the lock commits it first, so reads see only committed state. With syncs
  of milliseconds (`WithFullSync`, or a disk without a write cache), this
  multiplies what concurrent writers get done. The writes that group are
  those that run as one step under the lock (`Write`, `CreateFolder`,
  `CreateFile` without content or with a `Stream`, `Rename`, `Seal`, …);
  `CreateFile` with content in memory, `Import`,
  signing, merging, and adding a password, a key or a new data key commit
  on their own.
- A connection that holds the data key checks, in each operation, that
  the key is still stored. If another connection has rekeyed, it forgets
  the key and the operation fails with `ErrLocked`: unlock again with the
  new secret.
- The lock is released also when an operation panics. `Close` wipes the
  data key.
- `OpenReader` returns a reader whose later `Read` calls use the context
  given to `OpenReader`: cancelling it ends them. Each chunk is read in
  its own read transaction.

## Your own tables and SQL

The library runs no SQL on your app's tables. `OpenAppDB` opens a
`database/sql` handle of your own on the container's file, with foreign keys
on, `trusted_schema` off and a busy timeout of 5 s on every connection of
its pool. It uses this module's driver, `modernc.org/sqlite`, so both share
one copy of SQLite: Go builds one version of a module into a binary. Do not
open the file with another driver that has SQLite of its own, such as
`github.com/mattn/go-sqlite3`, in the same process: two copies of SQLite can
corrupt the file.

```go
c, err := amqhora.Create(ctx, "site.amqhora") // first: the file and its schema
db, err := c.OpenAppDB(ctx)
defer db.Close()
_, err = db.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS x_acme_uploads (
  node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, -- the file's 16-byte ID
  owner   TEXT NOT NULL
) STRICT`)
file, err := c.CreateFile(ctx, amqhora.RootID, "report.pdf")
_, err = db.ExecContext(ctx, "INSERT INTO x_acme_uploads VALUES (?, ?)", file[:], "jane")
```

A pragma run with `Exec` applies only to the pooled connection that ran it;
set further ones in a DSN of your own, `file:…?_pragma=…`, as `OpenAppDB`
does. A container in memory has no file to connect to
(`ErrInvalidArgument`).

- **Secrets in your tables.** Encryption covers files, not your rows. Seal
  single values with `Encryption().SealValue` and read them with
  `OpenValue`; the password and the data key stay in the library, and a
  rekey by any program that uses an Amqhora library seals them again. The
  table is `STRICT` with a primary key, the column a `BLOB`. Seal and store
  in one write transaction, so that no rekey comes between them:

  ```go
  conn, err := db.Conn(ctx) // BEGIN and COMMIT on one connection of the pool
  defer conn.Close()
  _, err = conn.ExecContext(ctx, "BEGIN IMMEDIATE")
  body, err := c.Encryption().SealValue(ctx, "x_acme_notes", "body", []any{id}, []byte("secret"))
  _, err = conn.ExecContext(ctx, "INSERT INTO x_acme_notes (id, body) VALUES (?, ?)", id, body)
  _, err = conn.ExecContext(ctx, "COMMIT")
  ```

  `id` is the row's primary key (an `int`, `int64`, `string` or `[]byte`).
- **Two transactions, not one.** A file operation and your SQL run on two
  connections, so they cannot commit together. Create the file first, then
  the row that refers to it: if the process stops in between, a file without
  a row is left, which a clean-up at start can find; the reverse cannot
  happen. For rows that belong to a new version, `WithTransaction` runs your
  statements in the version's own transaction (`WriteTx.Exec`), with the
  content in memory or streamed, so both commit or neither does. The
  function learns the IDs from `tx.File()` and `tx.Version()`; a value it
  computes leaves through its closure:

  ```go
  var rows int64
  v, err := c.Write(ctx, file, amqhora.Stream(r), amqhora.WithMediaType("application/pdf"),
  	amqhora.WithTransaction(func(tx *amqhora.WriteTx) (err error) {
  		version := tx.Version()
  		rows, err = tx.Exec(ctx, "INSERT INTO x_acme_reviews VALUES (?, 'pending')", version[:])
  		return err
  	}))
  ```

  Every library draws the same line for these statements. Each call takes
  exactly one statement: text with a NUL character, an empty statement
  first (`;INSERT …`) or anything but white space and comments after its
  `;` is refused before anything after the first statement is compiled
  (white space is SQLite's: space, tab, newline, form feed and carriage
  return, not a vertical tab). White space before the statement follows
  SQLite's tokenizer: a run that starts with one of those may go on with
  vertical tabs, so ` \vSELECT 1` runs and ` \vVACUUM` is refused like
  `VACUUM`, while `\vSELECT 1` is refused. Parameters are positional
  only: `?` and `?NNN`; a named one (`:a`, `@a`, `$a`, `#a`) is refused, and so
  is a `sql.NamedArg` value. It takes exactly as many values as the
  statement has parameters, too few or too many being refused, and a value
  the driver cannot bind is refused too. SQLite's
  authorizer enforces the rest as the statement is compiled: reads of
  ordinary tables of the main database (no view, no temporary table)
  other than the search index (`cache_search` and `cache_search_…`);
  writes only to `x_…` and other `cache_…` tables (SQLite updates
  `sqlite_sequence` for their `AUTOINCREMENT` columns itself); no virtual
  table at all (FTS5 tables of your own, or `pragma_table_info` and other
  table-valued functions), no recursive query (with or without `RECURSIVE`), `PRAGMA`, `ATTACH`,
  transaction, savepoint or schema change, and no `EXPLAIN` or `VACUUM`,
  which are refused by their first word. A refused statement returns an
  error matching `ErrInvalidArgument`, and so does a statement SQLite
  cannot compile (a missing table, a syntax error), as the package compiles
  it before it runs; a statement that fails in SQLite (a broken constraint,
  `RAISE(ABORT)` in a trigger, a full disk) returns SQLite's error. Either way the whole write fails, even if the callback
  ignores the error or carries on: every later statement of the callback
  is refused without running, and the write rolls back and returns the
  error of the first statement that failed, whatever the callback returns.
  Nothing of it is committed, neither the version nor any of the
  callback's rows. SQLite undoes only the failed statement, so a write
  that committed anyway would keep part of the callback's rows. Write a
  statement whose failure you expect so that it does not fail: `INSERT …
  ON CONFLICT DO NOTHING` or `DO UPDATE`. A schema change is refused in the
  callback, so `CREATE TABLE IF NOT EXISTS` belongs on your own connection. Once SQLite has rolled back the whole transaction on its own
  (`SQLITE_FULL`, `IOERR`, an interrupt, `OR ROLLBACK`, `RAISE(ROLLBACK)`
  in a trigger), which the package learns from SQLite's rollback hook, a
  later statement would commit alone, which is one more reason it is
  refused. `tx.SetKeepCopies` follows the same rule: any error it
  returns, a failed check such as `ErrNotFound` included, fails the whole
  write with the first error, and it is refused once a call of the
  callback failed.
  The callback must not call the container, whose lock it holds: a call
  from the callback's goroutine fails with `ErrInvalidArgument` (and so does
  the write), but a call from another goroutine that the callback waits
  for cannot be told apart from any other caller, and deadlocks. Go has no
  goroutine-local state; the package reads the goroutine's number from
  its stack trace while a callback runs.
- **One writer at a time.** Reads on both sides run in parallel; a write
  waits for the other side's write, up to the busy timeout. A streamed write
  stores its content in one transaction at the end, and your writes wait for
  it.
- **Journal mode.** The library uses SQLite's rollback journal, where a
  commit and readers block each other briefly. Under parallel load, open your
  connection in WAL mode: `c.OpenAppDB(ctx, amqhora.WithWAL())`. It switches and opens
  the WAL at once; a connection that only runs `PRAGMA journal_mode = WAL`
  holds no lock until its first read, and a container closing before that
  switches the file back. WAL mode is stored in the
  file; `Close` switches it back to `DELETE` (rule R6) when no other
  connection has the file open any more, so close your connections first.
  For a backup of an open file, `VACUUM INTO` a new file and check its
  journal mode, as `amqhora backup` does.
- **Your tables** follow rule R12: named `x_<vendor>_<name>`, no triggers or
  views, foreign keys to core tables on their primary key with `ON DELETE
  CASCADE`. The next open refuses other names, triggers and views. Only
  `c.Maintenance().Check(ctx, false)` reports a table missing from the register and a
  foreign key that breaks the rule (one to columns that are not unique makes
  every delete fail), so run it in a test after your migrations. Leave
  `auto_vacuum` alone (R5).

The rules in full: [SPECIFICATION.md, "Writing app tables through your own
connection"](../../SPECIFICATION.md#56-extensions).

## Platform notes

- `modernc.org/sqlite` is a translation of SQLite's C code to Go. It applies
  `SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()` values of rule R10 on
  every connection, and has FTS5 for search.
- Cryptography comes from the standard library (`crypto/ed25519`,
  `crypto/hkdf`, `crypto/hmac`) and `golang.org/x/crypto` (XChaCha20-Poly1305,
  Argon2id); `filippo.io/edwards25519` adds the point checks of strict
  Ed25519 verification (libsodium's rule, SPECIFICATION 2.10).
- Folder exports keep file times to the millisecond where the file system
  can.

## Tests

```sh
make go-test    # from the repository root; make go-vet for gofmt and go vet
```

`conformance_test.go` runs every case in [`../../conformance/`](../../conformance/README.md);
unit tests cover what the conformance tests cannot reach, such as damaged
files and rollback. `faults_internal_test.go` runs every operation once per
SQL statement it runs, with that statement failing, and checks that the
operation reports the error, changes nothing and succeeds when run again;
`Create` and `Open` likewise. With `AMQHORA_RAW_DUMP_DIR` set, the
conformance tests write each case's raw dump there, which `make
conformance-cross` compares with the other libraries'.

Package `amqhoratest` holds what tests and benchmarks need beyond the API:
`WithClock`, `WithIDSource`, `WithRandom` and `WithArgon2` fix the clock,
the IDs, the random bytes and the cost of new passwords, so that the same
steps give the same bytes on every run and in every language, and `DumpOf`
returns the canonical dump of a container that the conformance tests
compare.

```go
c, err := amqhora.Create(ctx, path, amqhoratest.WithClock(clock), amqhoratest.WithArgon2(8, 1))
```

## Working on this library

This library is one of seven that must behave identically. What an
operation does, which checks it runs and in which order, and which error it
reports are defined by the Lean model in [`../../spec/`](../../spec/README.md)
and fixed by the conformance tests; change the model first, then all seven
libraries ([CLAUDE.md](../../CLAUDE.md), "Changing behaviour: spec first").
Speed, internals and platform details are this library's own.
[CLAUDE.md](../../CLAUDE.md), "Where things live", maps each subject to its
file here and in the other six.

Licence: MIT or Apache-2.0, at your option.
