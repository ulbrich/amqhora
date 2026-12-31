# amqhora (Rust)

The Rust implementation of [Amqhora](../../README.md): one SQLite database
that holds a tree of folders and versioned files. The format is defined in
[SPECIFICATION.md](../../SPECIFICATION.md).

## Install

The crate is not on crates.io. Depend on it from the repository:

```toml
[dependencies]
amqhora = { git = "https://github.com/ulbrich/amqhora" }
```

Rust 1.88 or later (edition 2024). SQLite is compiled into the crate
(`rusqlite` with the `bundled` feature), so the minimum SQLite version the
format needs (3.38) is always met; a C compiler is needed to build it.

## Quick start

```rust
use amqhora::{Code, Container, CreateOptions, FileOptions, Id, PROPERTY_PURPOSE, VersionOptions};

fn main() -> amqhora::Result<()> {
    let c = Container::create("notes.amqhora", CreateOptions::new())?; // Container::open for an existing file, create_in_memory for one in memory

    let docs = c.create_folder(Id::ROOT, "Docs")?;
    let readme = c.create_file(docs, "readme.md", FileOptions::new())?;

    c.set_keep_copies(readme, None)?; // keep every version; a new file keeps 3 per branch
    let v1 = c.write(readme, b"# Notes", VersionOptions::new().media_type("text/markdown").comment("First draft"))?;
    c.write(readme, b"# Notes\n\nMilk.", VersionOptions::new())?; // the media type of the current version
    let content = c.read(readme)?; // None while a file has no content
    assert_eq!(content.as_deref(), Some(&b"# Notes\n\nMilk."[..]));
    c.set_head(readme, v1)?; // back to "1"
    c.write(readme, b"# Ideas", VersionOptions::new())?; // a branch: "1.1.1"
    let labels: Vec<String> = c.versions(readme)?.into_iter().map(|v| v.label).collect();
    assert_eq!(labels, ["1", "2", "1.1.1"]);

    c.trash().delete(docs)?; // to the trash, with everything in it
    c.trash().restore(docs)?; // and back; restore_as takes a new name

    c.node_properties().set(readme, PROPERTY_PURPOSE, "Shopping notes. Append items; never delete the history.")?;
    for hit in c.search().query("shopping", 10)? {
        println!("{} {}", hit.path, hit.snippet);
    }

    assert!(c.create_folder(Id::ROOT, "Docs").unwrap_err().is(Code::NameTaken));
    Ok(())
}
```

Content goes in through two methods. `create_file(parent, name,
FileOptions)` makes a file: without `FileOptions::content` an empty one with
no version; with content, the file and its first version in one
transaction, so a failed write leaves no empty file behind. It returns the
file's ID; the first version is its head. `write(file, content,
VersionOptions)` adds a version and returns its ID. Content is
`impl Into<Content>`: bytes (`&[u8]`, `&Vec<u8>`, `&[u8; N]`) or
`Content::stream(reader)`, read chunk by chunk without the container's lock,
so it never has to fit in memory.

```rust
use amqhora::{Content, FileOptions, VersionOptions};

let pdf = VersionOptions::new().media_type("application/pdf").author("Jane Doe <jane@example.com>");
let report = c.create_file(docs, "report.pdf", FileOptions::new().content(Content::stream(file)).version(pdf))?;
c.write(report, &bytes, VersionOptions::new().comment("Signed copy"))?;
```

`VersionOptions` holds the new version's media type (by default the current
version's; `application/octet-stream` for a file's first), comment, author,
sealing, and `transaction`, a function that runs in the transaction that
makes the version (see "Your own tables and SQL"). `FileOptions::version`
without content, and `revert` with a media type or a transaction (its copy
takes the old version's media type), are `Error::InvalidArgument`.

## API groups

The tree and the content are methods of `Container`: `create_folder`,
`create_folder_with` (with `NodeOptions`), `create_file` (with `FileOptions`),
`rename`, `move_node`, `move_as`
(a move under a new name, in one transaction), `copy`, `copy_as`, `root`, `node`, `role` (the app's role of a node, if any), `children`, `all_children`, `node_at`,
`path_of`, `set_writable`,
`set_deletable`, `write`, `read`, `read_version`, `open_reader` (with `ReadOptions`; a
`ContentReader` is a `Read`; for streaming to a server it also hands out
whole chunks with `next_chunk`, and `take_check` moves the hash check of a
whole read to the caller, to run on another thread), `version`, `versions`, `set_head`, `revert`,
`set_keep_copies`, `export`, `import`, `merge` and `info`. The rest is
grouped:

| Group | Methods |
|---|---|
| `trash()` | `delete`, `restore`, `restore_as`, `purge`, `empty`, `contains`, `delete_version`, `restore_version` |
| `properties()` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `node_properties()` | `get`, `all`, `set`, `remove`: metadata per node; keys `PROPERTY_TITLE`, `PROPERTY_PURPOSE`, … |
| `previews()` | `set`, `get`, `all`, `remove`, `set_container`, `container`, `use_as_container` |
| `encryption()` | `add_password`, `add_key`, `unlock`, `unlock_with_key`, `lock`, `is_unlocked`, `keys`, `remove_key`, `seal`, `rekey_with_password`, `rekey_with_key`, `seal_value`, `open_value` |
| `signatures()` | `sign_version`, `sign_container` (any `Ed25519Signer`, such as the crate's `SigningKey`), `verify`, `all`, `of_version` |
| `extensions()` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search()` | `query`, `refresh`, `drop` |
| `maintenance()` | `check`, `repair`, `compact`, `clean_copy`, `collect_garbage` |

Options are builders passed by value as the last argument: `VersionOptions`,
`FileOptions`, `NodeOptions`, `ImportOptions`, `CleanCopyOptions`, `CreateOptions` and
`OpenOptions` (`full_sync`, which makes every commit reach the disk on
macOS and iOS, and `read_only`). `CreateOptions::from` takes the
`OpenOptions` of a new container.

`VersionOptions::sealing` chooses how a new version is sealed:
`Sealing::LikeCurrent` (the default) seals it if the file's current version
is sealed, and for `revert` also if the old version is; `Sealing::Sealed`
always seals it; `Sealing::Plain` never does, which is how a file is
unsealed. A write over sealed content therefore needs the key unless it is
plain on purpose.

`import` adds a folder, ZIP file or SQLite Archive to a folder in one
transaction: all of it or nothing (SPECIFICATION 2.13). By default a file
whose name is taken fails with `NAME_TAKEN`;
`ImportOptions::update_existing(true)` gives that file a new version
instead, exactly as `write` would, with its checks, so a whole folder can be
brought up to date at once. `ImportOptions::sealed(true)` seals the names
of what the import creates and the content of every version it writes;
`ImportOptions::sealing` chooses for the content alone, as for `write`
(`Sealing::Sealed`: plain names, sealed content; `Sealing::Plain`: plain
also over sealed content). `ImportOptions::comment` and `author` go on
every version it writes, and `media_type_of` gives the media type of each
file from its path, for new and updated files alike.

`OpenOptions::new().read_only(true)` opens a container for reading only, as
for a file from elsewhere or a server that must not change it: SQLite opens
the file read-only and with `PRAGMA query_only`, so every change fails with
`Error::Sqlite` (code 8, `SQLITE_READONLY`), a streamed write and an import
before their checks and before they read their source, and
`search().drop` too. `search().query` works: it keeps its index in a
temporary database of its own instead of the file's `cache_search`, closed
with the container. The file is never
written, not even on closing: a file in WAL mode stays so (rule R6 would switch it back). Unlocking works, so
sealed content can be read. SQLite skips CHECK constraints on a read-only
connection, so `open` lets a file whose rows break them through (R10); every
read checks the values it uses against the schema's CHECK constraints and
gives `CORRUPT` for one outside them, a merge from such a copy too.
`Container::is_read_only` tells which. App
connections of such a container are read-only too and refuse WAL mode
(`Error::InvalidArgument`); `create` refuses the option.
`Container::create_in_memory` makes a container in memory.

Apart from your own SQL (`open_app_connection` returns a
`rusqlite::Connection`, `WriteTx::execute` takes values that are
`rusqlite::ToSql`, and the crate re-exports `rusqlite` for both), the public API uses no types or
traits of its dependencies: `SigningKey`,
`SignerError` and `SqliteError` are the crate's own, and `Id`,
`ContentHash`, `Scheme` and `Kdf` implement no trait of `rusqlite` (the
conversions to and from SQL are crate-private). Result structs (`Node`,
`Version`, `Info`, `Signature`, …) and the enums `Error`, `Code`,
`ConflictKind`, `SignatureStatus`, `Scheme`, `Kdf` and `Archive` are
`#[non_exhaustive]`, so fields and variants can be added without a
breaking change.

`valid_name`, `valid_media_type` and `valid_extension_name` tell whether a
value meets the format's rules before a call does, `preview_media_type` names
the media type of a preview image from its first bytes, and `Id::parse`
reads an ID in its text form.

The `testing` feature holds what tests and benchmarks need and apps do not,
outside the stable API. Its module `amqhora::testing` has the extension
trait `OpenOptionsExt`, which fixes the clock, the ID source, the random
source and the Argon2id cost of `OpenOptions` and `CreateOptions`, so that
the same steps give the same bytes in every language; and the types of
`maintenance().dump()`, the canonical state the conformance tests compare
(`Dump::to_json`).

```toml
[dev-dependencies]
amqhora = { git = "https://github.com/ulbrich/amqhora", features = ["testing"] }
```

```rust
use amqhora::testing::OpenOptionsExt;

let options = OpenOptions::new().clock(clock).argon2(8, 1);
```

## Errors

- A broken rule of the format is `Error::Format`; `Error::code` gives its
  `Code` (such as `NAME_TAKEN`), the same in every implementation, and
  `err.is(Code::NameTaken)` checks it. `Error::subject` gives the ID of the
  node the error is about, if there is one, so that a caller can name it
  by path.
- Other errors come from SQLite (`Error::Sqlite`, with the primary result
  code in `SqliteError::code`), the file system, a wrong argument, a
  damaged archive on import (`Error::DamagedArchive`; a ZIP file or
  SQLite Archive that cannot be read at all, such as a folder or a file
  without read permission, is an `Error::Io`), an export
  (`UnportableName`, `TooLargeForZip`) or signing: `Error::Signer` carries
  the error of an `Ed25519Signer` (its `sign` returns a `SignerError`, any
  boxed error) as its source; `Error::Signing` is a signature discarded
  because the container changed while the signer ran. A signer whose
  signature does not verify against its own public key fails with
  `Error::InvalidArgument` before anything is stored. A `ContentReader`
  whose content another call replaced or removed while it read (sealing, a
  new data key, `maintenance().collect_garbage`) fails with `Error::ContentChanged`; open a new
  reader. A reader's errors arrive inside an `io::Error`; `Error::from`
  takes the library's error out again. A streamed write
  (`write` or `create_file` with a `Content::stream`) does so with its source's error: a
  `ContentReader` of another file as the source fails the write with the
  reader's error, such as `CORRUPT` or `ContentChanged`.
- `portable_name` and `portable_name_key` are the rules an export to a
  folder applies to each name, on every platform: a name it accepts, and
  the key two names in one folder must not share. A caller that makes
  local file names from container names itself (as the command line's
  `cp … host:` does) can apply the same rules.
- Messages carry no prefix such as `amqhora:`; the caller adds its own.
- A failed operation changes nothing. An operation that would change nothing
  succeeds without a new timestamp or change count.
- Files are untrusted: damage is `CORRUPT`, never a panic, and no walk over a
  tree, a version chain or an archive path recurses per level.

## Concurrency

A `Container` is `Send` and `Sync`. Its operations take turns on one
SQLite connection, slow work (streams, imports, Argon2id, signing) runs
without its lock, and writes that arrive together share one commit.
Nothing below needs a setting; it explains what you may observe.

### Details

- The API is synchronous; a container's operations run one at a time on
  one SQLite connection.
- Every changing operation checks first and then applies: the checks read,
  the writes come after the last check, in one write transaction.
- The clock and the ID and random sources are called while the container's
  lock is held: they must not call that container.
- Slow work runs without the container's lock and outside any transaction:
  an `Ed25519Signer`, the reader of a `Content::stream`,
  reading and inflating an archive in `import`, and Argon2id in `unlock`,
  `add_password` and `rekey_with_password`. The operation checks in a read
  transaction, does the slow work, then checks again and stores in one
  write transaction; if the state changed in between, the second check
  decides. `import` checks its target first, then reads every file into a
  temporary table, then creates the entries in order in one write
  transaction, each with its checks where they were: an entry's checks
  depend on the entries before it, so they cannot all run before the
  content is read. `add_password`, `add_key` and `rekey_*` derive once,
  without the lock: the key-encryption key depends only on the secret and
  the salt they draw. The data key to wrap is read again in the write
  transaction, which also draws the wrapping's nonce. `unlock` derives at
  most twice without the lock, re-checking the wrapping that matched; if
  it changed both times, the third derivation runs inside the transaction,
  so `unlock` can hold the lock for one derivation when keys change
  concurrently.
- `merge` reads the other copy in one read transaction, held from its
  first check to the last chunk it copies: a change to the other file
  through another connection meanwhile is not seen at all. Its checks
  read every chunk it will copy (numbered from 0 without gaps, uncompressed
  data as long as its size, plus 57 bytes if sealed, sizes adding up to the
  content's), so damaged content is `CORRUPT` before anything is written. A panic inside a merge gives
  both copies back the keys they had.
- While this connection holds the data key, every transaction, each chunk
  a `ContentReader` reads and `is_unlocked` first check that the key's ID
  is still in `encryption_keys`. If another connection made a new data key
  (`rekey_*`), this connection wipes and forgets its key, and what needs
  the key fails with `LOCKED` (SPECIFICATION 2.11); unlock again with a
  current secret. A merge compares the key it works with against both
  copies' key IDs in its checks, and wipes it in both copies if it is
  stale.
- Writes from several threads at the same time share commits (group
  commit, in `src/commit.rs`): a write that finishes while others are
  waiting for the lock or reading their content leaves its transaction open
  for them, each write in a savepoint of its own, and returns only once the
  group is committed. A failed write rolls back only itself; a failed commit
  fails every write of the group. A write that fails while others are in
  its group commits them first, since its checks saw their changes: its
  error holds only if they commit, and it returns the commit's error if
  they do not (a streamed write's first checks run again instead). If
  SQLite rolls back the whole transaction after a failed statement
  (`SQLITE_FULL`, `IOERR`, `BUSY`, `NOMEM`, `INTERRUPT`), the group fails at
  once. A group stays open at most about as long
  as one commit takes, and any other call that takes the lock commits it
  first, so reads see only committed state. With syncs of milliseconds
  (`full_sync`, or a disk without a write cache), this multiplies what
  concurrent writers get done.
- `close` takes the `Container`, so no call can follow it, and wipes the
  data key. Dropping a `Container` does the same without reporting errors.
- Streamed and imported content waits in a temporary table, sealed (if it
  is to be sealed) with a throw-away key from the operating system. That
  key is the one random value not drawn from the `RandomSource`: neither it
  nor what it seals is ever stored, and drawing it from the source would
  shift the draws that stored bytes depend on.

## Your own tables and SQL

The library runs no SQL on your app's tables. `open_app_connection` opens a
connection of your own on the container's file, with foreign keys on,
`trusted_schema` off and a busy timeout of 5 s; it is read-only if the
container is. It is a
`rusqlite::Connection` of the `rusqlite` this crate re-exports
(`amqhora::rusqlite`): use that one, not a `rusqlite` of your own. Cargo
builds only one crate that links SQLite (`libsqlite3-sys`), so both share
one copy of SQLite; another version makes the build fail rather than load a
second copy, which could corrupt the file.

```rust
// rusqlite's errors and the crate's meet in Box<dyn Error>
fn setup() -> Result<(), Box<dyn std::error::Error>> {
    let c = Container::create("site.amqhora", CreateOptions::new())?; // first: the file and its schema
    let db = c.open_app_connection()?;
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS x_acme_uploads (
           node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, -- the file's 16-byte ID
           owner   TEXT NOT NULL
         ) STRICT;",
    )?;
    let file = c.create_file(Id::ROOT, "report.pdf", FileOptions::new())?;
    db.execute("INSERT INTO x_acme_uploads VALUES (?, ?)", (&file.as_bytes()[..], "jane"))?;
    Ok(())
}
```

`Container` is `Send` and `Sync`; `rusqlite::Connection` is `Send` only, so
give each thread its own connection (call `open_app_connection` again) or
put one behind a mutex or a pool. A container in memory has no file to
connect to (`Error::InvalidArgument`).

- **Secrets in your tables.** Encryption covers files, not your rows. Seal
  single values with `encryption().seal_value` and read them with
  `open_value`; the password and the data key stay in the library, and a
  rekey by any program that uses an Amqhora library seals them again. The
  table is `STRICT` with a primary key, the column a `BLOB`. Seal and store
  in one write transaction, so that no rekey comes between them:

  ```rust,ignore
  db.execute_batch("BEGIN IMMEDIATE")?;
  let row = [KeyPart::Blob(&id)];
  let body = c.encryption().seal_value("x_acme_notes", "body", &row, b"secret")?;
  db.execute("INSERT INTO x_acme_notes (id, body) VALUES (?, ?)", (&id[..], body))?;
  db.execute_batch("COMMIT")?;
  ```

- **Two transactions, not one.** A file operation and your SQL run on two
  connections, so they cannot commit together. Create the file first, then
  the row that refers to it: if the process stops in between, a file without
  a row is left, which a clean-up at start can find; the reverse cannot
  happen. For rows that belong to a new version, `VersionOptions::transaction` runs
  your function in the version's own transaction, with a `WriteTx` whose
  `file` and `version` give the IDs and whose `execute` runs your statements,
  so both commit or neither does. It returns `Result<()>`; get a value out
  through what the function captures. Every
  library draws the same line for these statements, which SQLite's
  authorizer enforces as each is compiled: exactly one statement per call
  (no NUL character, no empty statement before it, nothing but white space
  and comments after it, which is never compiled; white space before it
  as SQLite reads it, where a vertical tab may go on a run that began with
  other white space); positional parameters only (`?`, `?NNN`; `:a`, `@a`,
  `$a` and `#a` are refused) with exactly as many values as it takes, given
  in order (`execute` takes a tuple, an array or a slice of `ToSql`
  values, or `params![…]`; values by name are refused, as is a value that
  cannot be bound); reads of
  ordinary tables other than the search index (`cache_search` and
  `cache_search_…`); writes only to `x_…` and other `cache_…` tables; no
  virtual table at all (FTS5 tables of your own, or `pragma_table_info` and
  other table-valued functions), no recursive query (with or without `RECURSIVE`), `PRAGMA`, `ATTACH`,
  transaction, savepoint, schema change, `EXPLAIN` or `VACUUM`. A refused statement fails with
  `Error::InvalidArgument`, and so does a statement SQLite cannot compile
  (a missing table, a syntax error), as the crate compiles it before it
  runs. Any statement that fails, refused or failed in
  SQLite (`Error::Sqlite` for a broken constraint, `RAISE(ABORT)` in a
  trigger or a full disk), fails the whole write with its error, even if
  the function catches the error and returns `Ok`: nothing of the write
  commits, every later statement is refused without running, and the write
  returns the error of the first statement that failed, whatever the
  function returns. SQLite undoes only the failed statement, so the version
  would otherwise commit with part of your rows. Write a statement whose
  failure you expect so that it cannot fail (`INSERT … ON CONFLICT DO
  NOTHING` or `DO UPDATE`). A schema change is refused in the function, so
  `CREATE TABLE IF NOT EXISTS` belongs on your own connection. `WriteTx::set_keep_copies` follows the same
  rule: any error it returns, a failed check such as `NOT_FOUND` included,
  fails the whole write, and later calls are refused. The
  function must not call the container, whose lock it holds: a call from
  the function's thread fails with `Error::InvalidArgument` (and so does
  the write; `Encryption::lock` does nothing and `is_unlocked` returns
  false there), but a call from another thread that the function waits for
  cannot be told apart from any other caller, and deadlocks.
- **One writer at a time.** Reads on both sides run in parallel; a write
  waits for the other side's write, up to the busy timeout. A streamed write
  stores its content in one transaction at the end, and your writes wait for
  it.
- **Journal mode.** The library uses SQLite's rollback journal, where a
  commit and readers block each other briefly. Under parallel load, open your
  connection in WAL mode: `c.open_app_connection_with(AppConnectionOptions::new().wal(true))`. It switches and opens
  the WAL at once; a connection that only runs `PRAGMA journal_mode = WAL`
  holds no lock until its first read, and a container closing before that
  switches the file back. WAL mode is stored in the
  file; `close` (or dropping the container) switches it back to `DELETE` (rule R6) when no other
  connection has the file open any more, so close your connections first.
  For a backup of an open file, `VACUUM INTO` a new file and check its
  journal mode, as `amqhora backup` does.
- **Your tables** follow rule R12: named `x_<vendor>_<name>`, no triggers or
  views, foreign keys to core tables on their primary key with `ON DELETE
  CASCADE`. The next open refuses other names, triggers and views. Only
  `c.maintenance().check(CheckOptions::new())` reports a table missing from the register and a
  foreign key that breaks the rule (one to columns that are not unique makes
  every delete fail), so run it in a test after your migrations. Leave
  `auto_vacuum` alone (R5).

The rules in full: [SPECIFICATION.md, "Writing app tables through your own
connection"](../../SPECIFICATION.md#56-extensions).

## Platform notes

- Connections apply `SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()`
  values of rule R10; the bundled SQLite has FTS5 for search.
- Cryptography comes from the RustCrypto crates (Ed25519, XChaCha20-Poly1305,
  Argon2id, HKDF, HMAC); `flate2` handles deflate in ZIP files.

## Tests

```sh
make rust-test    # from the repository root
make rust-lint    # cargo fmt --check and clippy -D warnings
```

`tests/conformance.rs` runs every case in
[`../../conformance/`](../../conformance/README.md); the unit test
`crypto_vectors` checks `conformance/crypto.json`. The other files in
`tests/` test one subject each through the public API, damaged files and
rollback included; `src/tests.rs` holds the unit tests that need the
crate's internals, such as an injected failure or an interrupted statement.
With `AMQHORA_RAW_DUMP_DIR` set, the conformance tests write each case's raw
dump there, which `make conformance-cross` compares with the other
libraries'.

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
