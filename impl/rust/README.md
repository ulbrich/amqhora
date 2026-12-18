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
use amqhora::{Code, Container, CreateOptions, Id, PROPERTY_PURPOSE, VersionOptions};

fn main() -> amqhora::Result<()> {
    let c = Container::create("notes.amqhora", CreateOptions::new())?; // Container::open for an existing file

    let docs = c.create_folder(Id::ROOT, "Docs")?;
    let readme = c.create_file(docs, "readme.md")?;

    c.set_keep_copies(readme, None)?; // keep every version; the default keeps only the newest per branch
    let v1 = c.write(readme, b"# Notes", "text/markdown", VersionOptions::new().comment("First draft"))?;
    c.write(readme, b"# Notes\n\nMilk.", "text/markdown", VersionOptions::new())?;
    let content = c.read(readme)?; // None while a file has no content
    assert_eq!(content.as_deref(), Some(&b"# Notes\n\nMilk."[..]));
    c.set_head(readme, v1)?; // back to "1"
    c.write(readme, b"# Ideas", "text/markdown", VersionOptions::new())?; // a branch: "1.1.1"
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

`create_file_with_content` creates a file with its first version in one
transaction, so a failed write leaves no empty file behind;
`create_file_from` does the same with content streamed from a reader, as
`write_from` writes it. Both return the file's ID; the version is its head.

## API groups

The tree and the content are methods of `Container`: `create_folder`,
`create_file` (and `…_with` variants that take `NodeOptions`),
`create_file_with_content`, `create_file_from`, `rename`, `move_node`, `move_as`
(a move under a new name, in one transaction), `copy`, `root`, `node`, `role` (the app's role of a node, if any), `children`, `all_children`, `node_at`,
`path_of`, `set_writable`,
`set_deletable`, `write`, `write_from` (and `write_from_with`,
`create_file_from_with`, which write your own rows in the version's
transaction), `read`, `read_version`, `open_reader` (with `ReadOptions`; a
`ContentReader` is a `Read` and also hands out whole chunks with
`next_chunk`, and `take_check` moves the hash check of a whole read to the
caller, to run on another thread), `version`, `versions`, `set_head`, `revert`,
`set_keep_copies`, `export`, `import`, `merge` and `info`. The rest is
grouped:

| Group | Methods |
|---|---|
| `trash()` | `delete`, `restore`, `restore_as`, `purge`, `empty`, `contains`, `delete_version`, `restore_version` |
| `properties()` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `node_properties()` | `get`, `all`, `set`, `remove`: metadata per node; keys `PROPERTY_TITLE`, `PROPERTY_PURPOSE`, … |
| `previews()` | `set`, `get`, `all`, `remove`, `set_container`, `container`, `use_as_container` |
| `encryption()` | `add_password`, `add_key`, `unlock`, `unlock_with_key`, `lock`, `is_unlocked`, `keys`, `remove_key`, `seal`, `rekey_with_password`, `rekey_with_key` |
| `signatures()` | `sign_version`, `sign_container` (any `Ed25519Signer`, such as the crate's `SigningKey`), `verify`, `all`, `of_version` |
| `extensions()` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search()` | `query`, `refresh`, `drop` |
| `maintenance()` | `check`, `repair`, `compact`, `clean_copy`, `collect_garbage`; `dump` with the `testing` feature |

Options are builders passed by value as the last argument: `VersionOptions`,
`NodeOptions`, `ImportOptions`, `CleanCopyOptions`, `CreateOptions` and
`OpenOptions` (clock, ID source, random source, Argon2id cost,
`full_sync`, which makes every commit reach the disk on macOS and iOS, and
`read_only`). `CreateOptions::from` takes the `OpenOptions` of a new
container.

`OpenOptions::new().read_only(true)` opens a container for reading only, as
for a file from elsewhere or a server that must not change it: SQLite opens
the file read-only and with `PRAGMA query_only`, so every change fails with
`Error::Sqlite` (code 8, `SQLITE_READONLY`), a streamed write before it
reads its source. The file is never written, not even on closing: a file in
WAL mode stays so (rule R6 would switch it back). Unlocking works, so
sealed content can be read. `Container::is_read_only` tells which. App
connections of such a container are read-only too and refuse WAL mode
(`Error::InvalidArgument`); `create` refuses the option.
`Container::create_in_memory` makes a container in memory.

The public API uses no types or traits of its dependencies: `SigningKey`,
`SignerError` and `SqliteError` are the crate's own, and `Id`,
`ContentHash`, `Scheme` and `Kdf` implement no trait of `rusqlite` (the
conversions to and from SQL are crate-private). Result structs (`Node`,
`Version`, `Info`, `Signature`, …) and the enums `Error`, `Code`,
`ConflictKind`, `SignatureStatus`, `Scheme`, `Kdf` and `Archive` are
`#[non_exhaustive]`, so fields and variants can be added without a
breaking change. The `testing` feature adds `maintenance().dump()` and
`Dump::to_json`, the canonical state the conformance tests compare.

## Errors

- A broken rule of the format is `Error::Format`; `Error::code` gives its
  `Code` (such as `NAME_TAKEN`), the same in every implementation, and
  `err.is(Code::NameTaken)` checks it. `Error::subject` gives the ID of the
  node the error is about, if there is one, so that a caller can name it
  by path.
- Other errors come from SQLite (`Error::Sqlite`, with the primary result
  code in `SqliteError::code`), the file system, a wrong argument, a
  damaged archive on import (`Error::DamagedArchive`), an export
  (`UnportableName`, `TooLargeForZip`) or signing: `Error::Signer` carries
  the error of an `Ed25519Signer` (its `sign` returns a `SignerError`, any
  boxed error) as its source; `Error::Signing` is a signature discarded
  because the container changed while the signer ran. A signer whose
  signature does not verify against its own public key fails with
  `Error::InvalidArgument` before anything is stored. A `ContentReader`
  whose content another call replaced or removed while it read (sealing, a
  new data key, `gc_blobs`) fails with `Error::ContentChanged`; open a new
  reader. A reader's errors arrive inside an `io::Error`; `Error::from`
  takes the library's error out again. A streamed write
  (`write_from`, `create_file_from`) does so with its source's error: a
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

- The API is synchronous. A `Container` is `Send` and `Sync`; its operations
  run one at a time on one SQLite connection.
- Every changing operation checks first and then applies: the checks read,
  the writes come after the last check, in one write transaction.
- The clock and the ID and random sources are called while the container's
  lock is held: they must not call that container.
- Slow work runs without the container's lock and outside any transaction:
  an `Ed25519Signer`, the reader of `create_file_from` and `write_from`,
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
let c = Container::create("site.amqhora", CreateOptions::new())?; // first: the file and its schema
let db = c.open_app_connection()?;
db.execute_batch(
    "CREATE TABLE IF NOT EXISTS x_acme_uploads (
       node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, -- the file's 16-byte ID
       owner   TEXT NOT NULL
     ) STRICT;",
)?;
let file = c.create_file(Id::ROOT, "report.pdf")?;
db.execute("INSERT INTO x_acme_uploads VALUES (?, ?)", (&file.as_bytes()[..], "jane"))?;
```

`Container` is `Send` and `Sync`; `rusqlite::Connection` is `Send` only, so
give each thread its own connection (call `open_app_connection` again) or
put one behind a mutex or a pool. A container in memory has no file to
connect to (`Error::InvalidArgument`).

- **Two transactions, not one.** A file operation and your SQL run on two
  connections, so they cannot commit together. Create the file first, then
  the row that refers to it: if the process stops in between, a file without
  a row is left, which a clean-up at start can find; the reverse cannot
  happen. For rows that belong to a new version, `write_from_with` and
  `create_file_from_with` run your statements in the version's own
  transaction (`WriteTx::execute`), so both commit or neither does. Every
  library draws the same line for these statements, which SQLite's
  authorizer enforces as each is compiled: one statement per call; reads of
  ordinary tables other than the search index (`cache_search` and
  `cache_search_…`); writes only to `x_…` and other `cache_…` tables; no
  virtual table at all (FTS5 tables of your own, or `pragma_table_info` and
  other table-valued functions), no `WITH RECURSIVE`, `PRAGMA`, `ATTACH`,
  transaction, savepoint, schema change, `EXPLAIN` or `VACUUM`. A refused statement fails with
  `Error::InvalidArgument`, and the whole write fails with it even if the
  callback ignores it. So does a statement after one that made SQLite roll
  back the whole transaction, which would otherwise commit alone. The
  callback must not call the container, whose lock it holds: a call from
  the callback's thread fails with `Error::InvalidArgument` (and so does
  the write; `Encryption::lock` does nothing and `is_unlocked` returns
  false there), but a call from another thread that the callback waits for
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
connection"](../../SPECIFICATION.md#extensions).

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
`crypto_vectors` checks `conformance/crypto.json`.

## Working on this library

This library is one of four that must behave identically. What an
operation does, which checks it runs and in which order, and which error it
reports are defined by the Lean model in [`../../spec/`](../../spec/README.md)
and fixed by the conformance tests; change the model first, then all four
libraries ([CLAUDE.md](../../CLAUDE.md), "Changing behaviour: spec first").
Speed, internals and platform details are this library's own.
[CLAUDE.md](../../CLAUDE.md), "Where things live", maps each subject to its
file here and in the other three.

Licence: MIT or Apache-2.0, at your option.
