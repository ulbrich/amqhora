# amqhora (Kotlin)

The Kotlin implementation of [Amqhora](../../README.md): one SQLite database
that holds a tree of folders and versioned files. The format is defined in
[SPECIFICATION.md](../../SPECIFICATION.md). It is a library for the JVM: it
builds with JDK 21 and runs on Java 17 or later, so Android can use it too.

## Install

The library is not published to a public repository. Its coordinates are
`org.amqhora:amqhora`. `./gradlew publishToMavenLocal` in this folder
puts the jar, a sources jar, a javadoc jar (made by Dokka from the KDoc
comments) and the POM into `~/.m2`. Or use it from another Gradle build as an
included build:

```kotlin
// settings.gradle.kts
includeBuild("path/to/amqhora/impl/kotlin")

// build.gradle.kts
dependencies { implementation("org.amqhora:amqhora") }
```

The version is set once, in `build.gradle.kts`; the build generates
`PACKAGE_VERSION` from it. Publications are signed only when a key is given:
the Gradle properties `signingKey` (ASCII-armoured) and `signingPassword`, for
example as `ORG_GRADLE_PROJECT_signingKey` and
`ORG_GRADLE_PROJECT_signingPassword`. The jar's manifest names the module
`org.amqhora` (`Automatic-Module-Name`) for the module path.

## Quick start

```kotlin
import org.amqhora.*
import java.nio.file.Path

Container.create(Path.of("notes.amqhora")).use { c -> // Container.open for an existing file
    val docs = c.createFolder(Id.ROOT, "Docs")
    val readme = c.createFile(docs, "readme.md")

    c.setKeepCopies(readme, null) // keep every version; a new file keeps 3 per branch
    val v1 = c.write(readme, "# Notes".toByteArray(), VersionOptions(mediaType = "text/markdown", comment = "First draft"))
    c.write(readme, "# Notes\n\nMilk.".toByteArray()) // the media type stays that of the current version
    val content = c.read(readme) // null while a file has no content
    c.setHead(readme, v1) // back to "1"
    c.write(readme, "# Ideas".byteInputStream()) // a stream works too; a branch: "1.1.1"
    check(c.versions(readme).map { it.label } == listOf("1", "2", "1.1.1"))

    c.trash.delete(docs) // to the trash, with everything in it
    c.trash.restore(docs) // and back; restore(docs, "New name") takes a new name

    c.nodeProperties.set(readme, PROPERTY_PURPOSE, "Shopping notes. Append items; never delete the history.")
    for (hit in c.search.query("shopping")) println("${hit.path} ${hit.snippet}")

    try {
        c.createFolder(Id.ROOT, "Docs")
    } catch (e: FormatException) {
        check(e.hasCode(Code.NAME_TAKEN)) // e.code is "NAME_TAKEN" in every language
    }
}
```

Two methods write: `createFile` and `write`. `createFile(parent, name,
FileOptions(content = Content.of(bytes)))` creates a file with its first
version in one transaction, so a failed write leaves no empty file behind;
`Content.of(inputStream)` streams the content instead, and
`FileOptions(version = VersionOptions(…))` sets the first version's options.
`write(file, content, options)` takes a `ByteArray` or an `InputStream`. A
stream is read chunk by chunk, outside the container's lock, so it never has
to fit in memory; the checks run before the first byte is read and again
when the version is made. `VersionOptions` holds `mediaType` (by default
that of the file's current version, `application/octet-stream` for a file
without content), `comment`, `author`, `sealing` and `transaction`.

## API groups

The tree and the content are methods of `Container`: `createFolder`,
`createFile`, `rename`, `move`
(with a `name`, a move under a new name in one transaction), `copy`, `root`,
`node`, `role` (the app's role of a node, if any), `children`, `allChildren`, `nodeAt`, `pathOf`, `setWritable`,
`setDeletable`, `write`, `read`, `readVersion`, `openReader` (with `ReadOptions`; a
`ContentReader` is an `InputStream` and also hands out whole chunks with
`nextChunk`, without copying them, and `takeCheck` moves the hash check of a
whole read to the caller, to run on another thread), `version`, `versions`,
`setHead`, `revert`,
`setKeepCopies`, `export`, `import`, `merge` and `info`. The rest is grouped:

| Group | Methods |
|---|---|
| `trash` | `delete`, `restore`, `purge`, `empty`, `contains`, `deleteVersion`, `restoreVersion` |
| `properties` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `nodeProperties` | `get`, `all`, `set`, `remove`: metadata per node; keys `PROPERTY_TITLE`, `PROPERTY_PURPOSE`, … |
| `previews` | `set`, `get`, `all`, `remove`, `setContainer`, `container`, `useAsContainer` |
| `encryption` | `addPassword`, `addKey`, `unlock`, `unlockWithKey`, `lock`, `isUnlocked`, `keys`, `removeKey`, `seal`, `rekeyWithPassword`, `rekeyWithKey`, `sealValue`, `openValue` |
| `signatures` | `signVersion`, `signContainer` (any `Ed25519Signer`, such as `SigningKey.generate()` or `SigningKey.fromSeed(seed)`), `verify`, `all`, `ofVersion` |
| `extensions` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search` | `query`, `refresh`, `drop` |
| `maintenance` | `check`, `repair`, `compact`, `cleanCopy`, `collectGarbage` |

Options are classes with defaults, passed as the last argument:
`createFile(parent, name)` uses the defaults, `createFile(parent, name,
FileOptions(sealedName = true))` does not. `CreateOptions` holds `createdBy`
(the app's name, by default `amqhora-kotlin` and its version),
`documentType` (which kind of app document this is, such as
`application/vnd.example.project`), `chunkSize` (1 byte to 64 MiB) and
`open`, the `OpenOptions` of the new container: `fullSync` makes every
commit reach the disk itself on macOS and iOS, not only the drive's cache
(app connections get it too). `info` shows what the container records.
`Container.createInMemory` makes a container in memory.
`Container.open(path, OpenOptions(readOnly = true))` opens the file read-only
(and sets `PRAGMA query_only`), as `isReadOnly` tells: every change fails with
a `DatabaseException` holding SQLite's error (`SQLITE_READONLY`) before its
own checks, a streamed write before it reads its input, an import before it
checks its target or reads the archive or folder, `compact` and
`search.drop` too. `search.query` works: it keeps its index in a temporary
database of its own instead of the file's `cache_search`, closed with the
container. The file is never
written, not even its journal mode on
close (rule R6). Its app connections are read-only too, and
`openAppConnection(wal = true)` is an `InvalidArgumentException`; creating a
container with `readOnly` is one as well. SQLite does not check CHECK
constraints on a read-only connection, so such an open lets a row that breaks
one through (rule R10); every read checks the rows it reads against the
schema's constraints instead, and a value outside them is `CORRUPT`, also in
a merge from that copy.

`VersionOptions(sealing = …)` chooses whether a new version is sealed, for
`write`, the first version of `createFile` and `revert` (which keeps the old
version's media type: a `mediaType` or `transaction` is an
`InvalidArgumentException`). Sealing is sticky: the default, `Sealing.LIKE_CURRENT`, seals the
new version if the file's current version is sealed, so writing over sealed
content needs the key (`LOCKED`) rather than storing it plain. A new file gets
a plain version, and a revert is also sealed if the old version is.
`Sealing.SEALED` always seals; `Sealing.PLAIN` always stores plain content,
also over sealed content, and is the way to unseal a file. A streamed write
decides when its checks first run, before it reads its input. Java gets
an overload of each options constructor for every number of leading
arguments.

`export(path, Archive.ZIP, from)` writes the current content of `from`
(the root by default) to a folder (`Archive.FOLDER`), a ZIP file or an
SQLite Archive (`Archive.SQLAR`) and returns the number of files written.
`import(path, format, into, options)` adds a folder, ZIP file or SQLite
Archive to a folder of the container in one transaction: all of it or
nothing. Its `ImportOptions`:
`updateExisting = true` gives a file whose name an entry takes a new version,
exactly as `write` would (its checks, its pruning), instead of failing with
`NAME_TAKEN`; `sealed = true` seals the names of what it makes and all
content; without it, `sealing` chooses for the content alone, as for `write`
(`Sealing.SEALED` for sealed content under plain names, `Sealing.PLAIN` to
write plain content also over sealed content); `comment` and `author` go on
every version it writes; `mediaTypeOf` gives each file's media type. The
top-level constants and functions (`MAX_CHUNK_SIZE`,
`PACKAGE_VERSION`, `isValidName`, …) are static members of the class
`Amqhora` in Java. `import` is a keyword in Java, so Java calls
`Container.import` as `importFrom`.

Results (`Node`, `Version`, `Info`, `KeyInfo`, …) and options are plain
classes with `equals`, `hashCode` and `toString`, not data classes: a data
class's `copy` and `componentN` would change their signatures whenever a field
is added. `toString` shows a sealed name, comment or author as `<sealed>`, so
logs do not hold what sealing hides. The public API is recorded in `api/amqhora.api` and checked by the
binary-compatibility validator (`./gradlew apiCheck`, part of `make
kotlin-lint`); after an intended change, `./gradlew apiDump` writes it again.

Tests and benchmarks use the package `org.amqhora.testing` (the class
`Testing` in Java), which apps do not need. `OpenOptions().withSources(clock =
…, idSource = …, random = …, argon2MemoryKib = 8, argon2Passes = 1)`, also on
`CreateOptions`, fixes the clock, the ID source, the random source and the
Argon2id cost of new passwords, so that the same steps give the same bytes;
lower the cost only in tests. `container.maintenance.dumpJson()` gives the
canonical dump that the conformance tests compare.

An `Id` is a UUID: `Id.of(uuid)` and `id.toUuid()` convert between the two,
`Id.parse(text)` reads the UUID form, `Id.of(bytes)` and `id.toBytes()`
convert from and to the 16 bytes stored in the file. Times are Unix
milliseconds, UTC.

## Errors

- Every failure is an `AmqhoraException`, a sealed class: `catch (e:
  AmqhoraException)` catches them all, and a `when` over one covers every
  case. It extends `RuntimeException`, so Java callers catch it without
  `throws` clauses.
- A broken rule of the format is a `FormatException`; its `code` (such as
  `"NAME_TAKEN"`) is the same in every implementation, `formatCode` is the
  `Code` constant, and `hasCode(Code.NAME_TAKEN)` tests for one. Only a
  `FormatException` has a code; for the others `code` is `null`.
- Failures the format does not cover have classes of their own: SQLite
  (`DatabaseException`, with SQLite's `sqliteCode`), the file system
  (`StorageException`), a wrong argument (`InvalidArgumentException`),
  content that went while a reader read it (`ContentChangedException`), a
  container that changed while a key signed (`ChangedWhileSigningException`:
  sign again), an archive to import that is damaged or not supported
  (`DamagedArchiveException`), a folder export with a name not every file
  system holds (`UnportableNameException`), a ZIP export that would need
  ZIP64 (`TooLargeForZipException`), an interrupted thread
  (`InterruptedOperationException`, below) and a bug of this library
  (`InternalException`).
- A call on a closed container throws `ContainerClosedException`, also one
  that was running and needs the lock again after a pass without it (a
  streamed write, an import, an unlock, signing), and `merge` when either
  container is closed, also `c.merge(c)`. A `ContentReader` whose
  container was closed fails with a `ContentReadException` holding one.
  A streamed write (`write` or `createFile` with an `InputStream`) whose
  input throws a `ContentReadException`, as a `ContentReader` of another
  file does, fails with the `AmqhoraException` inside, such as `CORRUPT`
  or `ContentChangedException`; any other `IOException` of the input is a
  `StorageException`.
- `isPortableName` and `portableNameKey` are the rules an export to a folder
  applies to each name, on every platform: a name it accepts, and the key two
  names in one folder must not share. An app that makes local file names
  from container names itself can apply the same rules.
- Calls that run Argon2id (`unlock`, `addPassword`, `rekeyWithPassword` and
  their variants with a key) throw `InterruptedOperationException` if the
  thread is interrupted: `unlock` checks before each password it tries, the
  others before and after the derivation, and `rekeyWithPassword` also
  between the sealed values it checks. Nothing changes, and the interrupt
  status stays set.
- A data key that another connection replaced (`rekeyWithPassword` there)
  is stale: every transaction starts by checking that a wrapping of the key
  is still stored, and forgets and wipes it if not. The operation then fails
  with `LOCKED` where it checks for the key, and `isUnlocked` is `false`.
  Unlock again with a secret of the new key.
- An `ImportOptions.mediaTypeOf` written in Java that returns `null` fails
  the import with `IllegalArgumentException` before any content is read.
- A signer whose signature its own public key does not verify fails with
  `InvalidArgumentException`, and nothing is stored.
- A failed operation changes nothing. An operation that would change nothing
  succeeds without a new timestamp or change count.
- Files are untrusted: damage is `CORRUPT`, never another exception, and
  no walk over a tree, a version chain or an archive path recurses per level.

## Checks and writes

Every operation that changes the container is a check function and an apply
function in one write transaction. The check function (`checkRename`,
`checkWrite`, `checkSeal`, …) only reads: it runs the checks in the order of
[SPECIFICATION.md 3.3](../../SPECIFICATION.md#33-which-error-wins), one per
line, each naming its error code, and returns what the writes need. The apply
function only writes: it draws the random bytes, seals and runs the SQL, and
fails only with SQLite, I/O or the caller's own errors. Nothing is written to
be rolled back, and nothing is sealed only to check.

Operations that run long or call the caller's code check twice: in a read
transaction first, then again in the write transaction that applies them. In
between they hold no lock of the container:

- `write` and `createFile` with an `InputStream` stage the stream in a
  temporary table;
- `signVersion` and `signContainer` call the signer;
- `addPassword`, `rekeyWithPassword` and `unlock` run Argon2id. The salt is
  drawn before it, the nonce of the wrapping after it, in the write
  transaction. `rekeyWithPassword` checks everything sealed before Argon2id
  and again in the write transaction. `unlock` installs the key only if the
  wrapping that opened is still stored as it was read (another password added
  or removed meanwhile does not matter); otherwise it reads the wrappings and
  derives again. If they changed twice, the third derivation runs holding the
  lock, in a read transaction, so `unlock` always ends with the key or a
  format error code: it can hold the lock for one derivation when keys change
  concurrently. `addPassword` and `rekeyWithPassword` never derive again: the
  key-encryption key depends only on the password and the salt, and the data
  key to wrap is read again in the write transaction;
- `import` reads, inflates and hashes every file of the archive into a
  temporary table, one piece at a time. The target is checked before, in a
  read transaction, and again in the write transaction that imports the
  entries in order. The checks of each entry (names, `NAME_TAKEN`, depth,
  media type) stay in that transaction, in the order they always had: an
  entry that failed to read fails where it is, so that an earlier entry's
  error wins, and nothing after it is read. Content whose sealing the file
  decides (`Sealing.LIKE_CURRENT` with `updateExisting`), and sealed content
  staged while the container was locked, is hashed again with the data key
  in the write transaction where its version is sealed, so unlocking during
  the import does not fail it.

`merge` is one write transaction that checks and writes step by step; if a
later step fails, the transaction rolls back the earlier ones. Everything it
reads from the other copy (the root check, the key ID, the rows and the
chunks of new content) comes from one read transaction on that copy, held
until the writes are done, so a change to it from another connection
meanwhile cannot be half seen. Before the first write it checks the chunks
of every blob it copies: numbered from 0 without gaps, adding up to the
content's size, and each as long as its size says (sealed: plus the overhead
of sealing; compressed chunks are not measured). Otherwise it is `CORRUPT`,
with nothing written. If the merge fails, or the caller's code throws, both
containers keep the key they had.

## Concurrency

A `Container` can be shared between threads. Its operations take turns on
one SQLite connection, slow work (streams, imports, Argon2id, signing) runs
without its lock, and writes that arrive together share one commit.
Nothing below needs a setting; it explains what you may observe.

### Details

- The API is synchronous and blocking. A `Container` is `Closeable` and can be
  shared between threads; its operations run one at a time on one SQLite
  connection.
- The clock and the ID and random sources are called while the container's
  lock is held: they must not call that container. Inside a write's
  transaction (a `VersionOptions.transaction`, or a source) a call fails with
  `InvalidArgumentException`, since the lock is reentrant and would not wait;
  a callback's call fails its write as well, also if the callback catches
  the error.
- Writes from several threads at the same time share commits (group
  commit, in `Commit.kt`): a write that finishes while others are waiting
  for the lock or reading their content leaves its transaction open for
  them, each write in a savepoint of its own, and returns only once the
  group is committed. A failed write, also one whose callback throws, rolls
  back only itself; a failed commit fails every write of the group, and so
  does an error after which SQLite rolls back the whole transaction (a full
  disk, an I/O error, `OR ROLLBACK`): the next write starts a new group. A
  write that streams its content makes its first checks inside an open
  group, so they see its writes before the commit. A write that fails while
  others are in its group commits them first, since its checks saw their
  changes: its error holds only if they commit, and it fails with the
  commit's error if they do not; a streamed write whose first checks fail
  that way checks again, outside the group. Waiting for the group's commit
  cannot be interrupted: an interrupted thread's write returns once the
  group is committed, and the interrupt status stays set. A group
  stays open at most about as long as one commit takes (10 ms at most), and
  any other call that takes the lock commits it first, so reads see only
  committed state. With syncs of milliseconds (`fullSync`, or a disk without
  a write cache), this multiplies what concurrent writers get done.
- A signer runs without the container's lock and outside any transaction of
  the file, so other calls and connections can work meanwhile; the checks of
  signing run before and again after it. An exception of the signer is passed
  on unchanged.

## Your own tables and SQL

The library runs no SQL on your app's tables. `openAppConnection` opens a
JDBC connection of your own on the container's file, with foreign keys on,
`trusted_schema` off and a busy timeout of 5 s. It uses this library's
driver, `org.xerial:sqlite-jdbc`, which comes with it as an `api`
dependency, so both share one copy of SQLite. Do not open the file with
another SQLite in the same process, such as Android's
`android.database.sqlite` or Room, or sqlite-jdbc loaded twice by two class
loaders: two copies of SQLite can corrupt the file.

```kotlin
val c = Container.create(Path.of("site.amqhora")) // first: the file and its schema
c.openAppConnection().use { db ->
    db.createStatement().use {
        it.execute(
            """CREATE TABLE IF NOT EXISTS x_acme_uploads (
                 node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, -- the file's 16-byte ID
                 owner   TEXT NOT NULL
               ) STRICT""",
        )
    }
    val file = c.createFile(Id.ROOT, "report.pdf")
    db.prepareStatement("INSERT INTO x_acme_uploads VALUES (?, ?)").use {
        it.setBytes(1, file.toBytes())
        it.setString(2, "jane")
        it.executeUpdate()
    }
}
```

A container in memory has no file to connect to
(`InvalidArgumentException`).

- **Secrets in your tables.** Encryption covers files, not your rows. Seal
  single values with `encryption.sealValue` and read them with
  `encryption.openValue`; the password and the data key stay in the library, and a
  rekey by any program that uses an Amqhora library seals them again. The
  table is `STRICT` with a primary key, the column a `BLOB`. Seal and store
  in one write transaction, so that no rekey comes between them
  (`BEGIN IMMEDIATE`). The row is its primary key, a list of `Long`, `Int`,
  `String` and `ByteArray`:

  ```kotlin
  val body = c.encryption.sealValue("x_acme_notes", "body", listOf(id), "secret".toByteArray())
  ```

- **Two transactions, not one.** A file operation and your SQL run on two
  connections, so they cannot commit together. Create the file first, then
  the row that refers to it: if the process stops in between, a file without
  a row is left, which a clean-up at start can find; the reverse cannot
  happen. For rows that belong to a new version, `VersionOptions.transaction`
  runs your statements in the version's own transaction, with bytes or a
  stream, for `write` and for the first version of `createFile`, so both
  commit or neither does:

  ```kotlin
  val version = c.write(file, input, VersionOptions(mediaType = "application/pdf") { tx ->
      tx.execute("INSERT INTO x_acme_scans VALUES (?, ?)", tx.version, "jane")
  })
  ```

  `WriteTx.version` is the new version's ID and `WriteTx.file` its file
  (the new one for `createFile`); the callback returns nothing, so a value
  leaves it through the closure.

  `WriteTx.execute` runs one statement, on the same line in all seven
  libraries. It may read any ordinary table of `main` except `cache_search`
  and its shadow tables `cache_search_…`, and write only `x_…` tables and
  `cache_…` tables other than those (`sqlite_sequence` only as SQLite's own
  count of an `AUTOINCREMENT` key). It must not read a view or anything of
  `temp`, use a virtual table at all (your own FTS5 table, a pragma table
  function such as `pragma_table_info`, `cache_search`), a recursive common
  table expression (with or without the keyword `RECURSIVE`), a `PRAGMA`,
  `ATTACH` or `DETACH`, `EXPLAIN`, `VACUUM`, a change of the schema, or a
  transaction or savepoint statement. It must be exactly one statement: text
  with a NUL character, text that starts with an empty statement (`;INSERT
  …`), and anything after the statement's `;` but comments, spaces, tabs,
  line feeds, form feeds and carriage returns (also a second `;`) are
  refused before any of it is compiled. Parameters are positional (`?`,
  `?NNN`): a named one (`:a`, `@a`, `$a`, `#a`, also Tcl's `$a(x)` and
  `$a::b`) is refused, since JDBC would bind it by its position. The values
  given must be as many as the statement takes, each of a type it binds.
  Anything else fails with `InvalidArgumentException` before
  it runs. The search index is off
  limits because writes on the library's own connection do not change
  `PRAGMA data_version`, so its refresh would trust an index it did not
  write. sqlite-jdbc offers no authorizer, so the statement is checked
  before it runs: its first word (`SELECT`, `INSERT`, `REPLACE`, `UPDATE`,
  `DELETE`, `WITH` or `VALUES`; a `PRAGMA` would act while it is prepared),
  then its program as `EXPLAIN` lists it, with the subprograms of triggers
  and foreign key actions: the tables it opens, by their root pages, and its
  opcodes. A view leaves no trace there, so a name of a view in the
  statement, or in a trigger it runs, is refused (also as a column or alias);
  a string literal with a view's name counts only where SQLite would take it
  as a table's name (`FROM 'trash'`). A callback must not call the container
  (`InvalidArgumentException`).

  A statement that does not compile (a syntax error, a missing table) is
  refused like one the guard refuses. A statement of the callback that
  fails, refused or failed in SQLite (a broken constraint, `RAISE(ABORT)` in
  a trigger, a full disk), fails the whole write, also if the callback catches
  the exception or carries on. `execute` throws the error as usual
  (`InvalidArgumentException` for a refusal, `DatabaseException` for
  SQLite's error), so the callback can stop early; every later call of the
  `WriteTx` (`execute`, `setKeepCopies`) is refused without running; and
  when the callback returns or throws, the write rolls back and fails with
  the error of the first statement that failed. Nothing of the write is
  kept: no version, no new file, none of the callback's rows. SQLite
  undoes only the failed statement, so a callback that carried on would
  otherwise commit the version with part of its rows. A call of the
  container from the callback fails the write in the same way. Write a
  statement whose failure you expect so that it does not fail: `INSERT …
  ON CONFLICT DO NOTHING`, `CREATE TABLE IF NOT EXISTS` on your own
  connection. `setKeepCopies` follows the same rule: any error it throws,
  a failed check (`NOT_FOUND`, `NOT_A_FILE`, a negative count) included,
  fails the whole write with the first error.

  Opcode names, flag bits and the shape of a recursive query in `EXPLAIN`
  are SQLite internals that a release may change, and an app may pin
  another sqlite-jdbc than the 3.50.3.0 this library is tested with. So on
  its first statement in the process the guard checks itself: it
  classifies a fixed set of probe statements on a private database in
  memory, at least one for each rule it reads from a program and for the
  cases it lets through (a recursive query with and without `RECURSIVE`,
  each use of a virtual table, the search index, a view, `temp`, a
  trigger's own write of `sqlite_sequence`, a write of a core table,
  foreign key actions; reads and writes of `x_…` tables, an `AUTOINCREMENT`
  key, a plain `WITH`, window functions). If it classifies every probe as
  expected, it trusts what it reads from this SQLite, whatever its version.
  If not, every `execute` fails with `InvalidArgumentException` naming the
  probe it misread, and the write changes nothing. The probes are
  `GUARD_PROBES` in `WriteTx.kt`; `WriteGuardTest` runs them, and also
  turns each one's expectation around to see the self-test fail.
- **One writer at a time.** Reads on both sides run in parallel; a write
  waits for the other side's write, up to the busy timeout. A streamed write
  stores its content in one transaction at the end, and your writes wait for
  it.
- **Journal mode.** The library uses SQLite's rollback journal, where a
  commit and readers block each other briefly. Under parallel load, open your
  connection in WAL mode: `c.openAppConnection(wal = true)`. It switches and opens
  the WAL at once; a connection that only runs `PRAGMA journal_mode = WAL`
  holds no lock until its first read, and a container closing before that
  switches the file back. WAL mode is stored in the
  file; `close` switches it back to `DELETE` (rule R6) when no other
  connection has the file open any more, so close your connections first.
  For a backup of an open file, `VACUUM INTO` a new file and check its
  journal mode, as `amqhora backup` does.
- **Your tables** follow rule R12: named `x_<vendor>_<name>`, no triggers or
  views, foreign keys to core tables on their primary key with `ON DELETE
  CASCADE`. The next open refuses other names, triggers and views. Only
  `c.maintenance.check()` reports a table missing from the register and a
  foreign key that breaks the rule (one to columns that are not unique makes
  every delete fail), so run it in a test after your migrations. Leave
  `auto_vacuum` alone (R5).

The rules in full: [SPECIFICATION.md, "Writing app tables through your own
connection"](../../SPECIFICATION.md#56-extensions).

## Platform notes

- **SQLite** comes from `org.xerial:sqlite-jdbc` through plain JDBC, with the
  native SQLite it bundles. The API exposes no JDBC types.
- **No `SQLITE_DBCONFIG_DEFENSIVE`.** sqlite-jdbc cannot set it: its native
  library exports no `sqlite3_*` function. Connections set the
  `sqlite3_limit()` values of rule R10 and what SQLite recommends for
  untrusted files instead: `trusted_schema = OFF`, `cell_size_check = ON`,
  `mmap_size = 0` and `quick_check` first
  ([SPECIFICATION.md, R10](../../SPECIFICATION.md#54-untrusted-files)).
- **Cryptography.** Bouncy Castle (`bcprov-jdk18on`) provides Argon2id,
  Ed25519 signing, ChaCha20-Poly1305, HMAC and HKDF. HChaCha20 (for
  XChaCha20-Poly1305) and libsodium's strict Ed25519 verification are written
  by hand, the latter on Bouncy Castle's field arithmetic; the vectors in
  `conformance/crypto.json` check both.
- **ZIP** files are read and written by hand, with `java.util.zip.Inflater`
  and `Deflater` for the data.
- **File times.** Folder exports set times through `java.nio`, which keeps
  them exactly only from 1677 to 2262, and before 1970 in whole seconds.
  Other times become the nearest one it can set.

## Tests

```sh
make kotlin-test    # from the repository root
make kotlin-lint    # ktlint and apiCheck; ./gradlew ktlintFormat in this folder fixes formatting
```

`ConformanceTest` runs every case in
[`../../conformance/`](../../conformance/README.md), merges included, but
those of `open.json` (damaged and foreign files), which
`ConformanceOpenTest` runs; `CryptoTest` checks `conformance/crypto.json`.
`JavaCallerTest` (in `src/test/java`) uses the library as Java code does.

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
