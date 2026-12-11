# amqhora (Kotlin)

The Kotlin implementation of [Amqhora](../../README.md): one SQLite database
that holds a tree of folders and versioned files. The format is defined in
[SPECIFICATION.md](../../SPECIFICATION.md). It is a library for the JVM: it
builds with JDK 21 and runs on Java 17 or later, so Android can use it too.

## Install

The library is not published. Its coordinates are
`io.github.ulbrich:amqhora`. Build it with `./gradlew build` in this folder,
or use it from another Gradle build as an included build:

```kotlin
// settings.gradle.kts
includeBuild("path/to/amqhora/impl/kotlin")

// build.gradle.kts
dependencies { implementation("io.github.ulbrich:amqhora") }
```

The version is set once, in `build.gradle.kts`; the build generates
`PACKAGE_VERSION` from it.

## Quick start

```kotlin
import io.github.ulbrich.amqhora.*
import java.nio.file.Path

Container.create(Path.of("notes.amqhora")).use { c -> // Container.open for an existing file
    val docs = c.createFolder(Id.ROOT, "Docs")
    val readme = c.createFile(docs, "readme.md")

    c.setKeepCopies(readme, null) // keep every version; the default keeps only the newest per branch
    val v1 = c.write(readme, "# Notes".toByteArray(), "text/markdown", VersionOptions(comment = "First draft"))
    c.write(readme, "# Notes\n\nMilk.".toByteArray(), "text/markdown")
    val content = c.read(readme) // null while a file has no content
    c.setHead(readme, v1) // back to "1"
    c.write(readme, "# Ideas".toByteArray(), "text/markdown") // a branch: "1.1.1"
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

`createFileWithContent` creates a file with its first version in one
transaction, so a failed write leaves no empty file behind;
`createFileFrom` does the same with content streamed from an `InputStream`, as
`writeFrom` writes it.

## API groups

The tree and the content are methods of `Container`: `createFolder`,
`createFile`, `createFileWithContent`, `createFileFrom`, `rename`, `move`
(with a `name`, a move under a new name in one transaction), `copy`, `root`,
`node`, `role` (the app's role of a node, if any), `children`, `allChildren`, `nodeAt`, `pathOf`, `setWritable`,
`setDeletable`, `write`, `writeFrom`, `read`, `readVersion`, `openReader`
(with `ReadOptions`), `version`, `versions`, `setHead`, `revert`,
`setKeepCopies`, `export`, `import`, `merge` and `info`. The rest is grouped:

| Group | Methods |
|---|---|
| `trash` | `delete`, `restore`, `purge`, `empty`, `contains`, `deleteVersion`, `restoreVersion` |
| `properties` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `nodeProperties` | `get`, `all`, `set`, `remove`: metadata per node; keys `PROPERTY_TITLE`, `PROPERTY_PURPOSE`, … |
| `previews` | `set`, `get`, `all`, `remove`, `setContainer`, `container`, `useAsContainer` |
| `encryption` | `addPassword`, `addKey`, `unlock`, `unlockWithKey`, `lock`, `isUnlocked`, `keys`, `removeKey`, `seal`, `rekeyWithPassword`, `rekeyWithKey` |
| `signatures` | `signVersion`, `signContainer` (any `Ed25519Signer`, such as `SigningKey`), `verify`, `all`, `ofVersion` |
| `extensions` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search` | `query`, `refresh`, `drop` |
| `maintenance` | `check`, `repair`, `compact`, `cleanCopy`, `collectGarbage`, `dump` |

Options are data classes with defaults, passed as the last argument:
`createFile(parent, name)` uses the defaults, `createFile(parent, name,
NodeOptions(sealedName = true))` does not. `CreateOptions(open = …)` takes the
`OpenOptions` (clock, ID source, random source, Argon2id cost) of a new
container. `Container.createInMemory` makes a container in memory.

## Errors

- A broken rule of the format is a `FormatException`; its `code` (such as
  `"NAME_TAKEN"`) is the same in every implementation.
- Other failures are other subclasses of `AmqhoraException`: SQLite
  (`DatabaseException`), the file system (`StorageException`), a wrong
  argument (`InvalidArgumentException`), a damaged archive on import
  (`DamagedArchiveException`), and a few more for exchange and streaming.
- A failed operation changes nothing. An operation that would change nothing
  succeeds without a new timestamp or change count.
- Files are untrusted: damage is `CORRUPT`, never an unchecked exception, and
  no walk over a tree, a version chain or an archive path recurses per level.

## Concurrency

- The API is synchronous and blocking. A `Container` is `Closeable` and can be
  shared between threads; its operations run one at a time on one SQLite
  connection.
- The clock, the ID and random sources and `Ed25519Signer.sign` are called
  while the container's lock is held: they must not call that container.
- A signer runs outside any transaction of the file, so other connections can
  work meanwhile; the checks of signing run before and again after it. An
  exception of the signer is passed on unchanged.

## Platform notes

- **SQLite** comes from `org.xerial:sqlite-jdbc` through plain JDBC, with the
  native SQLite it bundles. The API exposes no JDBC types.
- **No `SQLITE_DBCONFIG_DEFENSIVE`.** sqlite-jdbc cannot set it: its native
  library exports no `sqlite3_*` function. Connections set the
  `sqlite3_limit()` values of rule R10 and what SQLite recommends for
  untrusted files instead: `trusted_schema = OFF`, `cell_size_check = ON`,
  `mmap_size = 0` and `quick_check` first
  ([SPECIFICATION.md, R10](../../SPECIFICATION.md#untrusted-files)).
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
make kotlin-lint    # ktlint; ./gradlew ktlintFormat in this folder fixes formatting
```

`ConformanceTest` runs every case in
[`../../conformance/`](../../conformance/README.md), merges included;
`CryptoTest` checks `conformance/crypto.json`.

Licence: MIT or Apache-2.0, at your option.
