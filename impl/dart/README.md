# amqhora (Dart)

The Dart implementation of [Amqhora](../../README.md): one SQLite database
that holds a tree of folders and versioned files. The format is defined in
[SPECIFICATION.md](../../SPECIFICATION.md). For Flutter on mobile and desktop
and for the command line; the web is not supported.

## Install

The package is not on pub.dev. Depend on it from the repository:

```yaml
dependencies:
  amqhora:
    git:
      url: https://github.com/ulbrich/amqhora
      path: impl/dart
```

Dart 3.10 or later. `package:sqlite3` brings a current SQLite. Signatures and
encryption need libsodium (below); plain containers do not.

## Quick start

```dart
import 'dart:convert';

import 'package:amqhora/amqhora.dart';

void main() {
  final c = createContainer('notes.amqhora'); // openContainer for an existing file
  try {
    final docs = c.createFolder('Docs'); // in the root
    final readme = c.createFile(
      'readme.md',
      into: docs,
      content: utf8.encode('# Notes'), // the first version, in the same transaction
      mediaType: 'text/markdown',
      comment: 'First draft',
    );

    c.setKeepCopies(readme, null); // keep every version; a new file keeps 3 per branch
    final v1 = c.node(readme).head!; // NOT_FOUND for an unknown ID
    c.write(readme, utf8.encode('# Notes\n\nMilk.')); // the media type stays text/markdown
    print(utf8.decode(c.read(readme)!)); // null while a file has no content
    c.setHead(readme, v1); // back to "1"
    c.write(readme, utf8.encode('# Ideas'), author: 'Jane'); // a branch: "1.1.1"
    print(c.versions(readme).map((v) => v.label)); // (1, 2, 1.1.1)

    c.trash.delete(docs); // to the trash, with everything in it
    c.trash.restore(docs); // and back; newName: takes a new name

    c.nodeProperties.set(readme, propertyPurpose, 'Shopping notes. Append items; never delete the history.');
    for (final hit in c.search.query('shopping')) {
      print('${hit.path} ${hit.snippet}');
    }

    c.createFolder('Docs');
  } on AmqhoraException catch (e) {
    print(e.code.value); // NAME_TAKEN, the same code in every language
  } finally {
    c.close();
  }
}
```

Two verbs write content, each in two forms: `createFile` makes a file, and
with `content:` also its first version, in one transaction, so a failed
write leaves no empty file behind; `write` adds a version. Both take bytes
(`List<int>`) and are synchronous; `createFileFrom` and `writeFrom` take a
`Stream<List<int>>` and return a `Future`, as a synchronous call cannot read
a stream. `createFile` and `createFileFrom` return the new file's ID (its
first version is its head), `write` and `writeFrom` the new version's.

## API groups

The tree and the content are methods of `AmqhoraContainer`: `createFolder`,
`createFile`, `createFileFrom`, `rename`, `move`, `copy`, `node`, `role`
(the app's role of a node, if any), `root`, `children` (with
`includeDeleted: true` also what is in the trash), `nodeAt`, `pathOf`,
`setWritable`, `setDeletable`, `write`, `writeFrom`,
`read`, `openRead` (a byte range as a `Stream`), `openReader` (the same,
pulled chunk by chunk), `version`,
`versions`, `setHead`, `revert`, `setKeepCopies`, `merge`,
`readTransaction` (several reads in one transaction) and `info`. The rest
is grouped in view classes, reached through a getter of the container; no
extension needs an import.

The arguments follow one pattern: the node an operation works on comes
first; where a node goes is `into:` (the root if left out, for creating);
a new name is `newName:` (`rename` takes it positionally, as it is its only
argument); a version is positional (`setHead(file, version)`,
`revert(file, version)`, `trash.deleteVersion(file, version)`).

`node`, `nodeAt` and `version` throw `NOT_FOUND` where there is no such
node or version, as in the other libraries; `node` also finds a node in the
trash, `nodeAt` does not. Lookups of what may be missing return `null`:
`read` of a file without content, `role`, and the `get` of properties,
extensions and previews.

The options of a new version are named arguments of `write`, `writeFrom`,
`createFile` (with `content:`) and `createFileFrom`: `mediaType:` (by
default the media type of the file's current version, or
`application/octet-stream` for a file without one), `comment:`, `author:`,
`sealing:` and `transaction:`. `createFile` without content takes none of
them (an `ArgumentError`), so a callback is never skipped. `revert` takes
`comment:`, `author:` and `sealing:` only: its media type is the old
version's.

Every operation that adds a version (`write`, `writeFrom`, `createFile`
with content, `createFileFrom`, `revert`) takes `sealing:`, a `Sealing`. The default, `Sealing.likeCurrent`,
seals the new version if the file's current version is sealed, so writing
over sealed content needs the key; a new file gets a plain version, and
`revert` also seals the copy of a sealed version. `Sealing.sealed` always
seals, `Sealing.plain` always stores plain content, also over sealed
content. A streamed write decides when its checks first run, before it
reads the stream; a default media type is taken when the version is made.

`openReader` reads what `openRead` streams, for a caller that pulls:
`nextChunk()` hands over each chunk as it was read, without a copy, and
`null` at the end; `readInto(buffer)` copies; the two mix. Reading the whole
content checks its hash at the end (`CORRUPT`). `takeCheck()`, before the
first read of the whole content, moves that check to the caller: feed every
byte to the `AmqhoraContentCheck` it returns and call `finish()`. Hashing
costs about as much as reading, so a server can hash on another isolate
while it sends the chunks. It gives `null` for a range, for a file without
content and once the reader has read.

`transaction:` is a callback that runs in the transaction that makes the
version, after it: what it writes commits with the version, or neither
does. It works with bytes and with streams. An exception of the callback
rolls everything back and comes through; the callback must be synchronous,
and must not call the container (an `ArgumentError`, which fails the write
even if the callback catches it). A statement of the callback that fails,
refused by the guard below or failed in SQLite (a broken constraint,
`RAISE(ABORT)` in a trigger, a full disk), fails the whole write too, even
if the callback catches its error and carries on, and so does any error of
`setKeepCopies`, a failed check (`NOT_FOUND`, `NOT_A_FILE`, …) included:
every later `execute` and `setKeepCopies` is refused without running (an
`ArgumentError`), and the write rolls back and fails with the first error
(a `SqliteException` or `AmqhoraException` stays one), whatever the
callback returned or threw. SQLite undoes only the failed statement, so carrying on would
otherwise commit the version with part of its rows. A statement whose
failure you expect is written so that it does not fail: `INSERT … ON
CONFLICT DO NOTHING` or `DO UPDATE`. A change of the schema is refused in
the callback, so `CREATE TABLE IF NOT EXISTS` for the app's tables belongs
on its own connection (below). The callback returns
nothing: a value reaches the caller through a variable the closure
captures (on `AmqhoraIsolate` the
callback runs on the container's isolate, so only what it writes to the
database comes back). Its `AmqhoraWriteTransaction` names the `file` and
the new `version`, and offers `execute(sql, parameters)` and
`setKeepCopies(file, copies)` with its usual checks:

```dart
final version = await c.writeFrom(
  file,
  File('report.pdf').openRead(),
  mediaType: 'application/pdf',
  transaction: (tx) =>
      tx.execute('INSERT INTO x_acme_reviews (version_id, state) VALUES (?, ?)', [tx.version.bytes, 'open']),
);
```

`execute` runs one statement, on the same line in all seven libraries. It may
read any ordinary table of the `main` database except `cache_search` and its
shadow tables `cache_search_…`, and write only `x_…` tables and `cache_…`
tables other than those (rule R12); `sqlite_sequence` changes only for the
`AUTOINCREMENT` key of an app table it inserts into. It must not read a view
or anything of `temp`, use a virtual table at all (your own FTS5 table, a
pragma table function such as `pragma_table_info`, `cache_search`), a
recursive common table expression (with or without the keyword
`RECURSIVE`), a `PRAGMA`, `ATTACH`, `DETACH`, `EXPLAIN` or `VACUUM`, a
change of the schema, or a transaction or savepoint statement. It must be
one statement: the text must hold no NUL character, must not start with an
empty statement (`;`), and may have only white space (space, tab, line feed,
form feed, carriage return) and comments after the first statement, which
alone is compiled (compiling a `PRAGMA` after it would already apply it).
In front of it, white space is what SQLite's tokenizer skips: a vertical
tab only after one of those characters. Parameters are positional only
(`?` and `?NNN`; a named one such as `:a`, `@a`, `$a` or `#a` is refused), and
the statement must get as many values as it takes, each of a kind SQLite
can bind. Anything else is an `ArgumentError`
before it runs, and the whole write fails with it and changes nothing, even
if the callback catches it. The search index is off limits because writes
on the library's own connection do not change `PRAGMA data_version`, so its refresh
would trust an index it did not write. `package:sqlite3` offers no SQLite
authorizer (the Go and Rust libraries use one), so the statement is checked
by its first keyword (only `SELECT`, `VALUES`, `WITH`, `INSERT`, `REPLACE`,
`UPDATE` and `DELETE` are compiled) and then by its program as `EXPLAIN`
lists it, with the subprograms of triggers and foreign key actions: the
tables it opens, by their root pages, and its opcodes. A view leaves no trace
there, so a name of a view in the statement, or in a trigger it runs, is
refused (also as a column name or an alias, and as a string literal where
SQLite takes one for a name: `FROM 'v'`). A table that does not exist
is found while the statement is compiled, so it is an `ArgumentError` too,
as is any other statement SQLite cannot compile.

Opcode names, flag bits and the shape of a recursive query in `EXPLAIN` are
SQLite internals that a release may change. So on its first statement in an
isolate the guard checks itself: it classifies a fixed set of probe
statements on a private database in memory, at least one for each rule it
reads from a program and for the cases it lets through (a recursive query
with and without `RECURSIVE`, each use of a virtual table, the search index,
a view, `temp`, a trigger's own write of `sqlite_sequence`, a write of a
core table, foreign key actions; reads and writes of `x_…` tables, an
`AUTOINCREMENT` key, a plain `WITH`, window functions). If it classifies
every probe as expected, it trusts what it reads from this SQLite, whatever
its version, the system's library included. If not, every `execute` is an
`ArgumentError` naming the probe it misread, and the write changes nothing.
The probes are `_guardProbes` in `lib/src/streaming.dart`;
`test/write_guard_test.dart` runs them, and also turns each one's
expectation around to see the self-test fail.

| Group | Methods |
|---|---|
| `trash` | `delete`, `restore`, `purge`, `empty`, `contains`, `deleteVersion`, `restoreVersion` |
| `properties` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `nodeProperties` | `get`, `all`, `set`, `remove`: metadata per node; keys `propertyTitle`, `propertyPurpose`, … |
| `previews` | `set`, `get`, `all`, `remove`, `setContainer`, `container`, `useAsContainer` |
| `encryption` | `addPassword`, `addKey`, `unlock`, `unlockWithKey`, `lock`, `isUnlocked`, `keys`, `removeKey`, `seal`, `rekeyWithPassword`, `rekeyWithKey`, `sealValue`, `openValue` |
| `signatures` | `signVersion`, `signContainer` (with an `AmqhoraSigningKey`), `verify`, `all`, `ofVersion` |
| `extensions` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search` | `query`, `refresh`, `drop` |
| `maintenance` | `check`, `repair`, `compact`, `cleanCopy`, `collectGarbage` |
| `exchange` | `exportTo`, `importFrom`: folders, ZIP files and SQLite Archives; a folder import leaves out links, FIFOs, sockets and devices |

`importFrom` adds a folder, ZIP file or SQLite Archive to a folder of the
container in one transaction: all of it or nothing. Its options:
`updateExisting: true` gives a file whose name an entry takes a new version,
exactly as `write` would (its checks, its pruning), instead of failing with
`NAME_TAKEN`; `sealed: true` seals the names of what it makes and all
content; without it, `sealing` chooses for the content alone, as for `write`
(`Sealing.sealed` for sealed content under plain names, `Sealing.plain` to
write plain content also over sealed content); `comment` and `author` go on
every version it writes; `mediaTypeOf` gives each file's media type.

`createContainer` and `openContainer` work on files by path;
`AmqhoraContainer.create` and `.open` take any database of `package:sqlite3`,
for example one in memory. Creating takes `createdBy` (the app's name, by
default `amqhora-dart` and its version), `documentType` (which kind of app
document this is, such as `application/vnd.example.project`) and
`chunkSize` (1 byte to 64 MiB); `info` shows them. IDs are `NodeId` and
`VersionId` (UUIDv7; `NodeId.parse` reads the UUID form, `bytes` gives the
16 bytes); times are Unix milliseconds, UTC.

Tests and benchmarks import `package:amqhora/testing.dart`, which apps do not
need. Its `createContainerForTesting`, `openContainerForTesting`,
`createContainerOnDatabaseForTesting` and
`openContainerOnDatabaseForTesting` take the ordinary parameters and fix the
clock (`clock`), the ID source (`ids`), the random source (`random`) and the
Argon2id cost of new passwords (`argon2MemoryKiB`, `argon2Passes`; lower it
only in tests, the cost is stored with each password), so that the same steps
give the same bytes. `dumpForTesting` gives a container's state in the
canonical form of the conformance tests.

`openContainer(path, readOnly: true)` opens the file read-only (and sets
`PRAGMA query_only`): every operation that writes fails with
`SqliteException` as it begins, before its checks, a streamed write before
it reads its stream, an import before it reads the archive or folder. That
includes `search.drop`, `repair`, `collectGarbage` and `compact`; reading,
`check`, `unlock` and `lock` work, and so does `search.query`, which keeps
its index in a temporary database of its own instead of the file's
`cache_search` (on any connection with `query_only` on), closed with the
container; `openAppDatabase` opens a read-only connection (`wal: true` is a
`StateError`). The file itself is never written, but in WAL mode SQLite
creates its `-wal` and `-shm` files if they are missing, and closing leaves
the file in WAL mode (rule R6 would need a write). SQLite does not check
CHECK constraints on a read-only connection, so the open lets a row through
whose values lie outside the schema's; every read that touches such a value
(nodes, versions, content, properties, previews, signatures, keys, the
register of extension tables, and the other copy in `merge`) throws
`CORRUPT`.

`requireLimits: true` makes the open throw `UnsupportedError` before
reading the file when the SQLite library cannot set the length limits of
R10; `info.limitsEnforced` tells whether they are set.

`fullSync: true` (on all four ways to create or open, and on
`AmqhoraIsolate.open` and `.create`) makes every commit reach the disk itself
on macOS and iOS, not only the drive's cache (`PRAGMA fullfsync` and
`checkpoint_fullfsync`): there a plain `fsync` leaves the data in the drive's
cache, where a power failure loses it. A full sync takes milliseconds instead
of microseconds; other systems flush with every `fsync` already and ignore
it. It is off by default, as in SQLite, and `openAppDatabase` gives its
connections the same setting.

## Errors

- Every failure the library reports by a class of its own is an
  `AmqhoraFailure`, a sealed class: `on AmqhoraFailure` catches them all,
  and a `switch` over one covers every case.
- A broken rule of the format throws `AmqhoraException`. Its
  `AmqhoraErrorCode` has a `value` such as `NAME_TAKEN`, the same in every
  implementation.
- Errors of SQLite itself (a busy or full database) pass through as
  `SqliteException`, file system errors as `FileSystemException`. An
  archive to import that cannot be read (missing, without permission, a
  folder) is the `FileSystemException` of opening it, for a ZIP file and an
  SQLite Archive alike; a folder to import that is missing or a file is
  that of listing it (`PathNotFoundException`, or a `FileSystemException`
  whose OS error is `ENOTDIR`).
- Failures the format does not cover have classes of their own, named as in
  Kotlin: `ContainerClosedException` for any call after `close`,
  `ContentChangedException` when content goes while `openRead` reads it
  (also when a rekey by another connection seals it again under another
  hash),
  `ChangedWhileSigningException` when the container changed while a key
  signed (sign again), `DamagedArchiveException` for an archive to import
  that is damaged or not supported, or a file of a folder that changes while
  it is imported, `UnportableNameException` for a folder export with a name
  not every file system holds (`portableName(name)` tells beforehand; two
  names in one folder must also differ in `portableNameKey(name)`), and
  `TooLargeForZipException` for a ZIP
  export that would need ZIP64. Each has a `message`; only
  `AmqhoraException` has a code. A wrong argument the library detects (an
  option or a range out of bounds) is an `ArgumentError` or `RangeError`,
  outside `AmqhoraFailure`: in Dart these are programming errors to fix, not
  failures to catch. Kotlin's `InvalidArgumentException` is the same case.
- A failed operation changes nothing. An operation that would change nothing
  succeeds without a new timestamp or change count.

## Concurrency

The API is synchronous. In an app with a UI, run the container on an
isolate of its own with `AmqhoraIsolate`, so that large reads and writes,
imports and Argon2id do not drop frames. The details below explain what you
may observe.

### Details

- The API is synchronous, like `package:sqlite3`: every call does its file
  I/O, hashing and encryption on the calling isolate.
- `AmqhoraIsolate` runs a container on a long-lived isolate of its own and
  offers the same operations and groups as `Future`s. Use it in an app
  with a UI, where a large read or write, an import or Argon2id would drop
  frames; a command-line tool or server code that may block needs no
  isolate. Open with `AmqhoraIsolate.open`, `.create`, or `.spawn` with a
  function that opens the container on the new isolate (tests fix the
  clock and the sources there, with `package:amqhora/testing.dart`). Errors come back as the same
  exceptions, `AmqhoraException` with the same code. Each call is a
  message to the other isolate and back, so batch many small reads into
  one `run((c) => c.readTransaction(() => …))`; the function must be
  sendable (a top-level function, or a closure that captures only data).
  `openRead`, `writeFrom` and `createFileFrom` stream one piece at a
  time between the isolates. `openReader` and `readTransaction` have no
  `Future` form: use `openRead`, or `run`. `merge` takes a function that
  opens the other copy, since two containers on two isolates cannot merge:
  it runs on the container's isolate, and the copy is closed afterwards. A
  `sodium:` given to `open` or `create` also hashes on the new isolate.
- Calls start in the order they are made. A synchronous call finishes
  before the next starts; an asynchronous one (`openRead`, `writeFrom`,
  `createFileFrom`, an `async` action of `run`) lets later calls run while
  it waits, so await a call before the next where order matters.
- `close` lets the synchronous calls made before it finish; calls still
  running then fail with a `ContainerClosedException`, and their writes
  roll back. Calls after it fail the same way; closing twice, also at once,
  returns the same `Future`.
  If closing the container fails, `close` throws that error once the
  isolate has ended. An action or result that cannot be sent fails its own
  call with an `ArgumentError`, and the container goes on serving.
  `writeFrom` or `createFileFrom` that fails before it reads its stream
  (a check failed) listens to the stream and cancels it, so its source is
  told.
- `AmqhoraIsolate.inline` gives the same API on the calling isolate, for
  Flutter widget tests, and closes as `spawn` does. It checks that actions
  and results could be sent to another isolate, so code tested inline also
  works on one; that check copies a result once, except bytes, text,
  numbers and `null`.
- Writes on one container are not grouped into one commit, as the Go, Rust
  and Kotlin libraries do for writes of several goroutines or threads:
  there, writes that wait for the container's lock at the same time share
  one sync of the disk. Here a
  container is used from one isolate and its calls are synchronous, so two
  writes are never waiting for it at once; a streamed write reads its
  content between events but makes its version in one synchronous step.
  Several isolates have several connections, which SQLite already lets
  write only one at a time. Batch writes that belong together into one
  operation (`createFile` with content, `importFrom`) instead.
- A container belongs to one isolate. Each keeps its prepared statements
  and, while unlocked, the data key until `close`; call `close` also when
  the container does not own the database. `close` wipes the key, and every
  later call, also a stream still reading, throws
  `ContainerClosedException`.
- `unlock` runs Argon2id with no lock held and takes the key only if its
  wrapping is still stored as it was read. After two tries that another
  connection overtook, the third runs in a read transaction, so unlocking
  can hold the lock for one derivation when keys change concurrently; it
  always ends with the key or an error code.
- An unlocked container checks, in each operation that uses the data key,
  that its `key_id` is still stored. If another connection replaced the key
  (`rekey`), it forgets the key and the operation fails with `LOCKED`.
- `merge` reads the other copy in one read transaction, from its checks to
  the last chunk it copies, and checks that copy's chunks (complete, in
  order, of their sizes) before it writes anything. A merge with a closed
  copy, also with itself, throws `ContainerClosedException`; a merge that
  fails leaves both copies with the keys they had.
- Signing checks in a read transaction, signs outside any transaction and
  checks again in the write transaction, so a slow key holds no lock of the
  file.

## Your own tables and SQL

The library runs no SQL on your app's tables. `openAppDatabase` opens a
database of your own on the container's file, with foreign keys on,
`trusted_schema` off and a busy timeout of 5 s; read-only if the container
is. It is a `Database` of `package:sqlite3`, the package this library uses
(`drift`'s `NativeDatabase` is built on it too), so both load the same
SQLite library. Do not use `sqflite` on the same file: it reaches SQLite
through the platform (Android's own SQLite, on iOS usually the system's), a
second copy in the same process unless `package:sqlite3` uses the system's
library too, and two copies of SQLite can corrupt the file.

```dart
final c = createContainer('site.amqhora'); // first: the file and its schema
final db = c.openAppDatabase()
  ..execute('''CREATE TABLE IF NOT EXISTS x_acme_uploads (
                 node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, -- the file's 16-byte ID
                 owner   TEXT NOT NULL
               ) STRICT''');
final file = c.createFile('report.pdf');
db.execute('INSERT INTO x_acme_uploads VALUES (?, ?)', [file.bytes, 'jane']);
```

`AmqhoraIsolate.openAppDatabase` opens it on the calling isolate, since a
`Database` cannot move between isolates; any isolate may hold one. A
container in memory has no file to connect to (`StateError`).

- **Secrets in your tables.** Encryption covers files, not your rows. Seal
  single values with `encryption.sealValue` and read them with
  `encryption.openValue`; the password and the data key stay in the library, and a
  rekey by any program that uses an Amqhora library seals them again. The
  table is `STRICT` with a primary key, the column a `BLOB`. Seal and store
  in one write transaction, so that no rekey comes between them:

  ```dart
  db.execute('BEGIN IMMEDIATE');
  final body = c.encryption.sealValue('x_acme_notes', 'body', [id], utf8.encode('secret'));
  db.execute('INSERT INTO x_acme_notes (id, body) VALUES (?, ?)', [id, body]);
  db.execute('COMMIT');
  ```

  `id` is the row's primary key (an `int`, a `String` or a `Uint8List`).
- **Two transactions, not one.** A file operation and your SQL run on two
  connections, so they cannot commit together. Create the file first, then
  the row that refers to it: if the process stops in between, a file without
  a row is left, which a clean-up at start can find; the reverse cannot
  happen. Rows that belong to a new version can commit with it instead:
  the `transaction:` callback of `write` and its kin (see "API groups").
- **One writer at a time.** Reads on both sides run in parallel; a write
  waits for the other side's write, up to the busy timeout. A streamed write
  stores its content in one transaction at the end, and your writes wait for
  it.
- **Journal mode.** The library uses SQLite's rollback journal, where a
  commit and readers block each other briefly. Under parallel load, open your
  connection in WAL mode: `c.openAppDatabase(wal: true)`. It switches and opens
  the WAL at once; a connection that only runs `PRAGMA journal_mode = WAL`
  holds no lock until its first read, and a container closing before that
  switches the file back. WAL mode is stored in the
  file; `close` (when the container owns its database) switches it back to `DELETE` (rule R6) when no other
  connection has the file open any more, so close your connections first.
  For a backup of an open file, `VACUUM INTO` a new file and check its
  journal mode, as `amqhora backup` does.
- **Your tables** follow rule R12: named `x_<vendor>_<name>`, no triggers or
  views, foreign keys to core tables on their primary key with `ON DELETE
  CASCADE`. The next open refuses other names, triggers and views. Only
  `c.maintenance.check(content: false)` reports a table missing from the register and a
  foreign key that breaks the rule (one to columns that are not unique makes
  every delete fail), so run it in a test after your migrations. Leave
  `auto_vacuum` alone (R5).

The rules in full: [SPECIFICATION.md, "Writing app tables through your own
connection"](../../SPECIFICATION.md#56-extensions).

## Platform notes

- **libsodium** provides Ed25519, XChaCha20-Poly1305 and Argon2id through
  `dart:ffi`, loaded the first time they are needed. Install it with the
  system's package manager (`brew install libsodium`, `apt install
  libsodium23`), or bundle it with the app, load it with
  `Sodium.open(path)` and pass it as `sodium:` when creating or opening.
- **Hashing** uses the system's library where there is one (CommonCrypto on
  macOS and iOS, OpenSSL's `libcrypto` on Linux and Android, CNG's `bcrypt`
  on Windows), else libsodium, else `package:crypto`. The choice is made once, on first use.
- **zlib.** Importing a ZIP file or an SQLite Archive inflates with the
  system's zlib through `dart:ffi` where there is one, else with an
  inflater in Dart; both report data that is cut off or goes on after its
  end, which `dart:io`'s `ZLibDecoder` lets through. Exporting deflates with
  `dart:io`.
- **SQLite.** Use the library `package:sqlite3` downloads, the one this
  package is built and tested with: SQLite 3.54 with `sqlite3` 3.9. Another
  release, or the system's library (`source: system` in the app's hook
  options), works as far as its SQLite does: the guard of
  `transaction:` callback checks on first use with its
  probe statements that it reads that SQLite's programs right, and refuses
  callback SQL if not. The system's library differs between systems, in
  version and in compile-time options (a SQLite without FTS5 fails the
  probes, and has no search), so the downloaded one is the safer choice.
- **SQLite limits.** Opening applies `SQLITE_DBCONFIG_DEFENSIVE` always, and
  the `sqlite3_limit()` values of rule R10 only with a SQLite library that
  exports `sqlite3_limit`. The one `package:sqlite3` downloads does not, so
  a value or statement may be as long as SQLite's own maximum (1 GB) and
  `ContainerInfo.limitsEnforced` is `false`. Opening with `requireLimits:
  true` refuses every file then; leave it off, and read files from elsewhere
  in a process (or isolate) that can afford SQLite's maximum.

## Tests

```sh
make dart-test       # from the repository root
make dart-analyze    # dart format --set-exit-if-changed (page width 120, analysis_options.yaml), dart analyze --fatal-infos
dart format .        # in this folder: formats what dart-analyze would refuse
```

The tests need libsodium; `dart test -x slow` in this folder skips the
timing tests. `test/conformance_test.dart` runs every case in
[`../../conformance/`](../../conformance/README.md) but those of
`open.json` (damaged and foreign files), which
`test/conformance_open_test.dart` runs. Tests fix the clock and
the sources through `package:amqhora/testing.dart`, and reach the library's
internal hooks through `package:amqhora/src/testing.dart`; the public
library exports neither; `test/merge_reference.dart` holds the
straightforward algorithms that the merge's faster ones are compared with.

## Example app

[`example/`](example/README.md) is **Amqhora Browser**, a Flutter app (state
with Riverpod) that opens a container from a bundled example, a file or a
URL, and shows its folder tree, the version tree of every file, previews and
metadata. It opens every container read-only on an `AmqhoraIsolate` and
never unlocks one, so it shows sealed names and content as sealed.
`example/bin/amqhora_cli.dart` shows the API on the command line.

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
