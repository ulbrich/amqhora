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
    final readme = c.createFile('readme.md', parent: docs);

    c.setKeepCopies(readme, copies: null); // keep every version; the default keeps only the newest per branch
    final v1 = c.write(readme, utf8.encode('# Notes'), mediaType: 'text/markdown', comment: 'First draft');
    c.write(readme, utf8.encode('# Notes\n\nMilk.'), mediaType: 'text/markdown');
    print(utf8.decode(c.read(readme)!)); // null while a file has no content
    c.setHead(readme, to: v1); // back to "1"
    c.write(readme, utf8.encode('# Ideas'), mediaType: 'text/markdown'); // a branch: "1.1.1"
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

`createFileWithContent` creates a file with its first version in one
transaction, so a failed write leaves no empty file behind;
`createFileFrom` does the same with content from a `Stream<List<int>>`, as
`writeStream` writes it.

## API groups

The tree and the content are methods of `AmqhoraContainer`: `createFolder`,
`createFile`, `createFileWithContent`, `createFileFrom`, `rename`, `move`
(with `newName:`, a move under a new name in one transaction), `copy`, `node`,
`role` (the app's role of a node, if any), `root`, `children`, `nodeAt`, `pathOf`, `setWritable`, `setDeletable`,
`write`, `writeStream`, `read`, `openRead` (a byte range as a `Stream`),
`version`, `versions`, `setHead`, `revert`, `setKeepCopies`, `exportTo`,
`importFrom`, `merge` and `info`. The rest is grouped:

| Group | Methods |
|---|---|
| `trash` | `delete`, `restore`, `purge`, `empty`, `contains`, `deleteVersion`, `restoreVersion` |
| `properties` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `nodeProperties` | `get`, `all`, `set`, `remove`: metadata per node; keys `propertyTitle`, `propertyPurpose`, … |
| `previews` | `set`, `get`, `all`, `remove`, `setContainer`, `container`, `useAsContainer` |
| `encryption` | `addPassword`, `addKey`, `unlock`, `unlockWithKey`, `lock`, `keys`, `removeKey`, `seal`, `rekeyWithPassword`, `rekeyWithKey` |
| `signatures` | `signVersion`, `signContainer` (with an `AmqhoraSigningKey`), `verify`, `all`, `ofVersion` |
| `extensions` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search` | `query`, `refresh`, `drop` |
| `maintenance` | `check`, `repair`, `compact`, `cleanCopy`, `collectGarbage`, `dump` |

`createContainer` and `openContainer` work on files by path;
`AmqhoraContainer.create` and `.open` take any database of `package:sqlite3`,
for example one in memory. Both take a `Clock`, an `IdSource` and a
`RandomSource`, which the conformance tests replace. IDs are `NodeId` and
`VersionId` (UUIDv7); times are UTC.

## Errors

- A broken rule of the format throws `AmqhoraException`. Its
  `AmqhoraErrorCode` has a `value` such as `NAME_TAKEN`, the same in every
  implementation.
- Errors of SQLite itself (a busy or full database) pass through as
  `SqliteException`, file system errors as `FileSystemException`.
- A failed operation changes nothing. An operation that would change nothing
  succeeds without a new timestamp or change count.

## Concurrency

- The API is synchronous, like `package:sqlite3`. Call it from a worker
  isolate if a long operation would block the UI.
- A container belongs to one isolate. Each keeps its prepared statements
  until `close`; call `close` also when the container does not own the
  database.
- Signing checks in a read transaction, signs outside any transaction and
  checks again in the write transaction, so a slow key holds no lock of the
  file.

## Platform notes

- **libsodium** provides Ed25519, XChaCha20-Poly1305 and Argon2id through
  `dart:ffi`, loaded the first time they are needed. Install it with the
  system's package manager (`brew install libsodium`, `apt install
  libsodium23`) or bundle it with the app and load it with `Sodium.open`.
- **Hashing** uses the system's library where there is one (CommonCrypto on
  macOS and iOS, OpenSSL's `libcrypto` on Linux and Android), else libsodium,
  else `package:crypto`. The choice is made once, on first use.
- **SQLite limits.** Opening applies `SQLITE_DBCONFIG_DEFENSIVE` always, and
  the `sqlite3_limit()` values of rule R10 only with a SQLite library that
  exports `sqlite3_limit`. The one `package:sqlite3` downloads by default does
  not; the system's does. To use it, add to the app's `pubspec.yaml`:

  ```yaml
  hooks:
    user_defines:
      sqlite3:
        source: system
  ```

## Tests

```sh
make dart-test       # from the repository root
make dart-analyze    # dart format and dart analyze --fatal-infos
```

`test/conformance_test.dart` runs every case in
[`../../conformance/`](../../conformance/README.md).

## Example app

[`example/`](example/README.md) is **Amqhora Browser**, a Flutter app (state
with Riverpod) that opens a container from a bundled example, a file or a
URL, and shows its folder tree, the version tree of every file, previews and
metadata. `example/bin/amqhora_cli.dart` shows the API on the command line.

Licence: MIT or Apache-2.0, at your option.
