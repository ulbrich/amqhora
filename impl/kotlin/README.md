# amqhora (Kotlin)

The Kotlin implementation of [Amqhora](../../README.md), an open file format that
stores a tree of versioned files in a single SQLite database. It is a library for
the JVM: it builds with JDK 21 and runs on Java 17 or later, so Android can use it
too.

```kotlin
import io.github.ulbrich.amqhora.*
import java.nio.file.Path

Container.create(Path.of("notes.amqhora")).use { c -> // Container.open for an existing file
    val docs = c.createFolder(Id.ROOT, "Docs")
    val readme = c.createFile(docs, "readme.md")
    c.softDelete(docs) // to the trash
    c.restore(docs)    // and back; restore(docs, "New name") takes a new name
    check(c.pathOf(readme) == "Docs/readme.md")

    val v1 = c.write(readme, "# Notes".toByteArray(), "text/markdown",
        VersionOptions(comment = "First draft", author = "Jane Doe"))
    val v2 = c.write(readme, "# Notes\n".toByteArray(), "text/markdown")
    c.setHead(readme, v1)          // back to "1"; the next write branches: "1.1.1"
    c.revert(readme, v2)           // or copy v2 as a new version on top
    val content = c.read(readme)   // null while a file has no content
    val versions = c.versions(readme) // oldest first; label is "1", "2", "1.1.1", …
    // a file with version "1" in one transaction: no empty file if the write fails
    val todo = c.createFileWithContent(docs, "todo.txt", "milk".toByteArray(), "text/plain")
    val children = c.children(Id.ROOT)

    try {
        c.createFolder(Id.ROOT, "Docs")
    } catch (e: FormatException) {
        check(e.hasCode(Code.NAME_TAKEN)) // e.code is "NAME_TAKEN" in every language
    }
}
```

- Failed operations change nothing. A broken rule of the format is a
  `FormatException`; its `code` (such as `"NAME_TAKEN"`) is the same in every
  implementation. Other failures are other subclasses of `AmqhoraException`:
  SQLite (`DatabaseException`), the file system (`StorageException`), a wrong
  argument (`InvalidArgumentException`), a damaged archive on import
  (`DamagedArchiveException`), and a few more for exchange and streaming.
- An operation that would change nothing (renaming to the same name, say)
  succeeds and changes nothing: no timestamp, no change count.
- The API is synchronous and blocking. A `Container` is `Closeable` and can be
  shared between threads; its operations run one at a time on one SQLite
  connection.
- Options are data classes with defaults, passed as the last argument:
  `createFile(parent, name)` uses the defaults, `createFile(parent, name,
  NodeOptions(sealedName = true))` does not. `CreateOptions(open = …)` takes the
  `OpenOptions` (clock, ID source, random source, Argon2id cost) of a new
  container.
- The clock, the ID and random sources, `Ed25519Signer.sign`, `CmsSigner` and
  `CmsTimestamper` are called while the container's lock is held: they must not
  call that container. Signers and timestampers run outside any transaction of
  the file, so other connections can work meanwhile; the checks of signing run
  before and again after them (README 2.10).
- Signatures: `signVersion` and `signContainer` with Ed25519;
  `signVersionCms(file, version, cms, signer, CmsSignOptions(signingTime,
  timestamper, tsaAnchors, time))` and `signContainerCms` with CMS, where `cms`
  is an external `CmsSigner` (`certificates()`, `algorithm()`,
  `signCms(signedAttributes)`) or a `KeyCmsSigner(privateKey, chain)`.
  `verifyWith(id, VerifyOptions(anchors, time))` returns a `Verification`:
  `status`, `signer`, `chain`, `signingTime`, `timestamp`, `tsaChain`,
  `validatedAt`; `verify(id)` its status. Certificates are
  `java.security.cert.X509Certificate`; times Unix milliseconds.
- `OpenOptions.clock`, `idSource` and `random` replace the clock and the sources
  of IDs and random bytes, which the conformance tests use. New IDs are UUIDv7.
- Content is stored once per SHA-256 and split into chunks of
  `CreateOptions.chunkSize` bytes (default 4 MiB, at most 64 MiB), fixed when the
  container is created. `openReader` and `writeFrom` stream it chunk by chunk.
- Files are untrusted: damage is `CORRUPT`, never an unchecked exception, and no
  walk over a tree, a version chain or an archive path recurses per level.
- `Container.createInMemory` makes a container in memory.

## Dependencies

- `org.xerial:sqlite-jdbc` through plain JDBC. It bundles a native SQLite, so
  the minimum version the format needs is always met. sqlite-jdbc cannot set
  `SQLITE_DBCONFIG_DEFENSIVE`, so connections run without it (README rule R10;
  see `TODO.md`); the length limits and `trusted_schema = OFF` are set.
- `org.bouncycastle:bcprov-jdk18on` for Argon2id, Ed25519 signing,
  ChaCha20-Poly1305, HMAC and HKDF. HChaCha20 (for XChaCha20-Poly1305) and the
  strict Ed25519 verification rule of libsodium are written by hand, the latter
  on Bouncy Castle's field arithmetic (`X25519Field`); the vectors in
  `conformance/crypto.json` check both.
- CMS signatures (README 2.10) use no further library. The DER reader ports
  Go's `cryptobyte` rule for rule, and certificates are parsed as Go's
  `crypto/x509.ParseCertificate` parses them, so that exactly the same
  SignedData structures and certificates decode; path building and its rules
  are the README's. ECDSA verification uses Bouncy Castle's `ECDSASigner`, RSA
  (PKCS #1 v1.5 and PSS) is checked by hand as Go's `crypto/rsa` checks it, and
  `KeyCmsSigner` signs with the JDK's `Signature`.
- ZIP files are read and written by hand, with `java.util.zip.Inflater` and
  `Deflater` for the data.

The library is not published yet. The coordinates are
`io.github.ulbrich:amqhora`; build it with `./gradlew build` in this folder.
The version is set once, in `build.gradle.kts`; the build generates
`PACKAGE_VERSION` from it. sqlite-jdbc is an implementation dependency: the API
does not expose JDBC types.

Folder exports set file times through `java.nio`, which passes them on exactly
only from 1677 to 2262, and before 1970 in whole seconds only. Other times
become the nearest one it can set.

## Tests

```sh
make kotlin-test    # from the repository root; make kotlin-lint for ktlint
```

`ConformanceTest` runs every case in `../../conformance/`, merges included;
`CryptoTest` checks `conformance/crypto.json`. `CmsTest` uses the test PKI of
`../../spec/fixtures/cms`. Format the code with
`./gradlew ktlintFormat`.

License: MIT or Apache-2.0, at your option.
