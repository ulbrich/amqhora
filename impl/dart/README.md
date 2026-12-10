# amqhora (Dart)

The Dart implementation of [Amqhora](../../README.md), an open file format that
stores a tree of versioned files in a single SQLite database.

> Early development: every slice of the format is implemented and passes the
> conformance tests.

```dart
import 'dart:convert';

import 'package:amqhora/amqhora.dart';

void main() {
  final container = createContainer('notes.amqhora');
  try {
    final docs = container.createFolder('Docs');           // under the root
    final readme = container.createFile('readme.md', parent: docs);
    container.softDelete(docs);                             // to the trash
    container.restore(docs);                                // and back
    print(container.pathOf(readme));                        // Docs/readme.md

    final v1 = container.write(readme, utf8.encode('# Notes'),
        mediaType: 'text/markdown', comment: 'First draft');
    container.write(readme, utf8.encode('# Notes\n'), mediaType: 'text/markdown');
    container.setHead(readme, to: v1);                      // the next write branches
    print(utf8.decode(container.read(readme)!));            // # Notes
    print(container.versions(readme).map((v) => v.label));  // (1, 2)
    // a file with version "1" in one transaction: no empty file if the write fails
    container.createFileWithContent('todo.txt', utf8.encode('milk'), parent: docs, mediaType: 'text/plain');
  } on AmqhoraException catch (e) {
    print(e.code.value);                                    // e.g. NAME_TAKEN
  } finally {
    container.close();
  }
}
```

- For mobile, desktop and the command line; the web is not supported.
  `createContainer` and `openContainer` work on files by path,
  `AmqhoraContainer.create` and `.open` on any database of `package:sqlite3`.
- Signatures and field encryption use libsodium through `dart:ffi`
  (`Sodium`), loaded the first time they are needed: install it with the
  system's package manager (`brew install libsodium`, `apt install
  libsodium23`) or bundle it with the app and load it with `Sodium.open`.
- SHA-256 and HMAC-SHA-256 (content hashes, sealed hashes, HKDF) come from
  the system's library with the CPU's SHA instructions where there is one:
  CommonCrypto on macOS and iOS, OpenSSL's `libcrypto.so.3` or `.so.1.1` on
  Linux and Android. Otherwise they come from libsodium when it can be
  loaded, and else from `package:crypto`, so plain content needs no native
  library besides SQLite. The choice is made once, on first use.
- Each container keeps its prepared statements (one per SQL text) until
  `close`; call `close` also when the container does not own the database.
- Failed operations change nothing. A broken rule of the format throws
  `AmqhoraException`; its `AmqhoraErrorCode` has a `value` such as
  `NAME_TAKEN` that is the same in every implementation. Errors of SQLite
  itself (a busy or full database) pass through as `SqliteException`.
- Signatures (README 2.10): Ed25519 with `signVersion` and `signContainer`;
  CMS with an external `CmsSigner` (a smart card, an HSM, a signing service)
  or the in-memory `CmsKeySigner` (ECDSA P-256 or P-384, RSA-PSS) through
  `signVersionCms` and `signContainerCms`, optionally with a timestamper
  (`CmsSignOptions.timestamp`, CAdES-T). `verify` checks a signature;
  `verifyWith` also checks a CMS signature's certification path against the
  caller's trust anchors and time (`AmqhoraVerifyOptions`) and returns the
  signer, the path, the signing time, the timestamp and the TSA's path.
  Signing checks in a read transaction, signs outside any transaction and
  checks again in the write transaction. DER and certificates are read by a
  strict parser ported from the Go implementation, so both accept exactly
  the same signatures; `pointycastle` does the ECDSA arithmetic.
- Compressed content, which this version cannot read yet, gives
  `UNSUPPORTED_VERSION`.
- Opening checks untrusted files: the schema must match the canonical one
  (unknown triggers and views are refused, extension tables are fine), and
  `PRAGMA quick_check` must pass (`NOT_A_CONTAINER`, `CORRUPT`).
- An operation that would change nothing (renaming to the same name, say)
  succeeds and changes nothing: no timestamp, no change count.
- Content is stored once per SHA-256 and split into chunks of `chunkSize`
  bytes (default 4 MiB, at most 64 MiB), fixed when the container is created.
- `container.info` is a typed `ContainerInfo` (container ID, creation time,
  creator, document type, chunk size). Apps keep their own metadata as text with
  `setProperty`, `property`, `properties` and `removeProperty`.
- Timestamps are UTC `DateTime` values; IDs are `NodeId` (UUIDv7).
- The API is synchronous, like `package:sqlite3`. Call it from a worker
  isolate if a long operation would block the UI. CMS signing is the
  exception: it returns a `Future`, since a signer or a timestamp authority
  may take seconds, and holds no lock of the file while it waits.
- `Clock` and `IdSource` are replaceable, which the conformance tests use.
- `package:sqlite3` bundles a current SQLite, so the minimum version the format
  needs is always met.

## Tests

```sh
make dart-test    # from the repository root
```

`test/conformance_test.dart` runs every case in `../../conformance/`.
## Example app

[`example/`](example/README.md) is **Amqhora Browser**, a Flutter app (state
with Riverpod) that opens a container, from a bundled example, a file or a
URL, and shows its folder tree, the version tree of every file, previews and
metadata. `example/bin/amqhora_cli.dart` shows the API on the command line.

License: MIT or Apache-2.0, at your option.
