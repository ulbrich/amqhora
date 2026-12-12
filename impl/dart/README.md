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
    final readme = c.createFile('readme.md', into: docs);

    c.setKeepCopies(readme, null); // keep every version; the default keeps only the newest per branch
    final v1 = c.write(readme, utf8.encode('# Notes'), mediaType: 'text/markdown', comment: 'First draft');
    c.write(readme, utf8.encode('# Notes\n\nMilk.'), mediaType: 'text/markdown');
    print(utf8.decode(c.read(readme)!)); // null while a file has no content
    c.setHead(readme, v1); // back to "1"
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
`writeStream` writes it; both return the new file's ID.

## API groups

The tree and the content are methods of `AmqhoraContainer`: `createFolder`,
`createFile`, `createFileWithContent`, `createFileFrom`, `rename`, `move`,
`copy`, `node`, `role` (the app's role of a node, if any), `root`,
`children`, `nodeAt`, `pathOf`, `setWritable`, `setDeletable`, `write`,
`writeStream`, `read`, `openRead` (a byte range as a `Stream`), `version`,
`versions`, `setHead`, `revert`, `setKeepCopies`, `merge`,
`readTransaction` (several reads in one transaction) and `info`. The rest
is grouped in view classes, reached through a getter of the container; no
extension needs an import.

The arguments follow one pattern: the node an operation works on comes
first; where a node goes is `into:` (the root if left out, for creating);
a new name is `newName:` (`rename` takes it positionally, as it is its only
argument); a version is positional (`setHead(file, version)`,
`revert(file, version)`, `trash.deleteVersion(file, version)`).


| Group | Methods |
|---|---|
| `trash` | `delete`, `restore`, `purge`, `empty`, `contains`, `deleteVersion`, `restoreVersion` |
| `properties` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `nodeProperties` | `get`, `all`, `set`, `remove`: metadata per node; keys `propertyTitle`, `propertyPurpose`, … |
| `previews` | `set`, `get`, `all`, `remove`, `setContainer`, `container`, `useAsContainer` |
| `encryption` | `addPassword`, `addKey`, `unlock`, `unlockWithKey`, `lock`, `isUnlocked`, `keys`, `removeKey`, `seal`, `rekeyWithPassword`, `rekeyWithKey` |
| `signatures` | `signVersion`, `signContainer` (with an `AmqhoraSigningKey`), `verify`, `all`, `ofVersion` |
| `extensions` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search` | `query`, `refresh`, `drop` |
| `maintenance` | `check`, `repair`, `compact`, `cleanCopy`, `collectGarbage`, `dump` |
| `exchange` | `exportTo`, `importFrom`: folders, ZIP files and SQLite Archives |

`createContainer` and `openContainer` work on files by path;
`AmqhoraContainer.create` and `.open` take any database of `package:sqlite3`,
for example one in memory. Both take a `Clock`, an `IdSource` and a
`RandomSource`, which the conformance tests replace. IDs are `NodeId` and
`VersionId` (UUIDv7); times are UTC.

`openContainer(path, readOnly: true)` opens the file read-only (and sets
`PRAGMA query_only`): every write fails with `SqliteException`, a streamed
write before it reads its stream. `requireLimits: true` makes the open throw
`UnsupportedError` before reading the file when the SQLite library cannot
set the length limits of R10; `info.limitsEnforced` tells whether they are
set.

## Errors

- Every failure the library reports by a class of its own is an
  `AmqhoraFailure`, a sealed class: `on AmqhoraFailure` catches them all,
  and a `switch` over one covers every case.
- A broken rule of the format throws `AmqhoraException`. Its
  `AmqhoraErrorCode` has a `value` such as `NAME_TAKEN`, the same in every
  implementation.
- Errors of SQLite itself (a busy or full database) pass through as
  `SqliteException`, file system errors as `FileSystemException`.
- Failures the format does not cover have classes of their own, named as in
  Kotlin: `ContainerClosedException` for any call after `close`,
  `ContentChangedException` when content goes while `openRead` reads it,
  `ChangedWhileSigningException` when the container changed while a key
  signed (sign again), `DamagedArchiveException` for an archive to import
  that is damaged or not supported, or a file of a folder that changes while
  it is imported, `UnportableNameException` for a folder export with a name
  not every file system holds, and `TooLargeForZipException` for a ZIP
  export that would need ZIP64. Each has a `message`; only
  `AmqhoraException` has a code. A wrong argument the library detects (an
  option or a range out of bounds) is an `ArgumentError` or `RangeError`,
  outside `AmqhoraFailure`: in Dart these are programming errors to fix, not
  failures to catch. Kotlin's `InvalidArgumentException` is the same case.
- A failed operation changes nothing. An operation that would change nothing
  succeeds without a new timestamp or change count.

## Concurrency

- The API is synchronous, like `package:sqlite3`: every call does its file
  I/O, hashing and encryption on the calling isolate.
- `AmqhoraIsolate` runs a container on a long-lived isolate of its own and
  offers the same operations and groups as `Future`s. Use it in an app
  with a UI, where a large read or write, an import or Argon2id would drop
  frames; a command-line tool or server code that may block needs no
  isolate. Open with `AmqhoraIsolate.open`, `.create`, or `.spawn` with a
  function that opens the container on the new isolate (clock, ID and
  random sources are given there). Errors come back as the same
  exceptions, `AmqhoraException` with the same code. Each call is a
  message to the other isolate and back, so batch many small reads into
  one `run((c) => c.readTransaction(() => …))`; the function must be
  sendable (a top-level function, or a closure that captures only data).
  `openRead`, `writeStream` and `createFileFrom` stream one piece at a
  time between the isolates. A `sodium:` given to `open` or `create` also
  hashes on the new isolate.
- Calls start in the order they are made. A synchronous call finishes
  before the next starts; an asynchronous one (`openRead`, `writeStream`,
  `createFileFrom`, an `async` action of `run`) lets later calls run while
  it waits, so await a call before the next where order matters.
- `close` lets the synchronous calls made before it finish; calls still
  running then fail with a `ContainerClosedException`, and their writes
  roll back. Calls after it fail the same way; closing twice, also at once,
  returns the same `Future`.
  If closing the container fails, `close` throws that error once the
  isolate has ended. An action or result that cannot be sent fails its own
  call with an `ArgumentError`, and the container goes on serving.
  `writeStream` or `createFileFrom` that fails before it reads its stream
  (a check failed) listens to the stream and cancels it, so its source is
  told.
- `AmqhoraIsolate.inline` gives the same API on the calling isolate, for
  Flutter widget tests, and closes as `spawn` does. It checks that actions
  and results could be sent to another isolate, so code tested inline also
  works on one; that check copies a result once, except bytes, text,
  numbers and `null`.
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
  not; the system's does. `ContainerInfo.limitsEnforced` is `false` without
  them; open untrusted files with `requireLimits: true` to refuse them then.
  To use the system's library, add to the app's `pubspec.yaml`:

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
[`../../conformance/`](../../conformance/README.md). Tests reach the
library's test hooks through `package:amqhora/src/testing.dart`, which the
public library does not export; `test/merge_reference.dart` holds the
straightforward algorithms that the merge's faster ones are compared with.

## Example app

[`example/`](example/README.md) is **Amqhora Browser**, a Flutter app (state
with Riverpod) that opens a container from a bundled example, a file or a
URL, and shows its folder tree, the version tree of every file, previews and
metadata. It opens every container read-only on an `AmqhoraIsolate`.
`example/bin/amqhora_cli.dart` shows the API on the command line.

Licence: MIT or Apache-2.0, at your option.
