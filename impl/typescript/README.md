# amqhora (TypeScript)

The TypeScript implementation of [Amqhora](../../README.md): one SQLite
database that holds a tree of folders and versioned files. The format is
defined in [SPECIFICATION.md](../../SPECIFICATION.md).

## Install

The package is not on npm. Build it, then install it from its folder:

```sh
cd path/to/amqhora/impl/typescript && npm ci && npm run build
cd your-app && npm install path/to/amqhora/impl/typescript
```

Node.js 26 or later. SQLite is Node's own `node:sqlite`, and the
cryptography is `node:crypto` (XChaCha20-Poly1305, Argon2id, HKDF, HMAC,
Ed25519), so the package has no runtime dependency and no native add-on.
The API is synchronous, as `node:sqlite` is: every call runs to its end
before it returns, a change in one write transaction. Deriving a key from a
password (Argon2id) and signing run outside any lock of the file, with the
checks repeated in the transaction that stores the result.

## Quick start

```ts
import { AmqhoraError, Container, Id } from "amqhora";

const c = Container.create("notes.amqhora"); // Container.open for an existing file; memory as the path for one in memory
try {
  const docs = c.createFolder(Id.root, "Docs");
  const readme = c.createFile(docs, "readme.md", {
    content: new TextEncoder().encode("# Notes"), // the first version, "1"
    mediaType: "text/markdown",
    comment: "First draft",
    author: "Jane Doe",
  });
  const v1 = c.node(readme).head!;

  c.setKeepCopies(readme, null); // a new file keeps 3 previous versions per branch; null keeps all
  c.write(readme, new TextEncoder().encode("# Notes\n\nMilk.")); // "2", text/markdown like "1"
  c.setHead(readme, v1); // back to "1"
  c.write(readme, new TextEncoder().encode("# Ideas")); // a branch: "1.1.1"
  for (const v of c.versions(readme)) console.log(v.label, v.comment); // oldest first

  c.trash.delete(docs); // to the trash, with everything in it
  c.trash.restore(docs);

  c.nodeProperties.set(readme, "purpose", "Shopping notes.");
  for (const h of c.search.query("shopping", 10)) console.log(h.path, h.snippet);

  try {
    c.createFolder(Id.root, "Docs");
  } catch (e) {
    if (e instanceof AmqhoraError && e.code === "NAME_TAKEN") {
      /* the same code in every language */
    }
  }
} finally {
  c.close();
}
```

Content is a `Uint8Array` in memory or any `Iterable<Uint8Array>` (a
generator, an array of pieces), read piece by piece and staged so that it
never has to fit in memory. `createFile` with `content` makes the file and
its first version in one transaction; without it, the file has no content
yet. Without `mediaType`, a version gets the media type of the file's
current one (`application/octet-stream` for the first). The other options of
a version are `comment`, `author`, `sealing` and `transaction` (see "Your own
tables and SQL").

`sealing` chooses whether a new version is sealed: `"likeCurrent"`, the
default, seals it if the file's current version is sealed, so writing over
sealed content needs the key (`LOCKED`) rather than storing it plain; a new
file's first version is plain. `"sealed"` always seals; `"plain"` always
stores plain content, also over sealed content, and is the way to unseal a
file. `revert(file, version, options)` writes an old version again with its
media type (a `mediaType` is an `InvalidArgumentError`); with
`"likeCurrent"` it is sealed if the current or the old version is.

Content from an async source, such as a Node stream, goes through
`writeFrom(file, source, options)` and `createFileFrom(parent, name, source,
options)`, which return promises. The checks run before the first piece is
read and again when the version is made; other calls may run in between.

```ts
import { createReadStream } from "node:fs";
import { Readable } from "node:stream";

await c.writeFrom(readme, createReadStream("notes.md"));
Readable.from(c.openReader(readme)).pipe(process.stdout); // chunk by chunk
```

## API

The tree and the content are methods of `Container`: `createFolder`,
`createFile`, `rename`, `move`, `moveAs`, `copy` (with a third argument, under
a new name), `node`, `role`, `children` (with `{ includeDeleted: true }` also
what is in the trash), `nodeAt`, `pathOf`, `setWritable`, `setDeletable`,
`write`, `read`, `readVersion`, `openReader`, `writeFrom`, `createFileFrom`,
`version`, `versions`, `setHead`, `revert`, `setKeepCopies`, `exportTo`,
`importFrom`, `merge`, `openAppConnection`, `readTransaction` and `close`
(also through `using`). `root`, `info`, `isReadOnly` and `isClosed` are
getters.

`Container.open(path, { readOnly, fullSync })` and `Container.create(path,
{ chunkSize, createdBy, documentType, fullSync })` take the options of the
other libraries. `fullSync` makes every commit reach the disk itself on
macOS and iOS (`PRAGMA fullfsync`), not only the drive's cache; it costs
milliseconds per commit, and other systems ignore it.

`readOnly` opens the file in SQLite's read-only mode with `PRAGMA
query_only` on, as `isReadOnly` tells: every change fails with node:sqlite's
error (`attempt to write a readonly database`) before its own checks, also
`maintenance.compact` and `search.drop`. `search.query` works, with its
index in a temporary database of its own instead of the file's
`cache_search`, closed with the container. The file is never written, not
even its journal mode on close (rule R6). Its app connections are read-only too, and `openAppConnection({
wal: true })` is an `InvalidArgumentError`. SQLite does not check CHECK
constraints on a read-only connection, so such an open lets a row that breaks
one through (rule R10); every read checks the values it takes from a row
against the schema's constraints instead, and one outside them is `CORRUPT`,
also in a merge from that copy.

`readTransaction(body)` runs several reads in one read transaction, so that
they see one state of the container; a write inside it is refused.

`openReader(file, { version, start, end })` gives a `ContentReader` that
reads one chunk per read transaction: iterate it once, or call `nextChunk()`
(`null` at the end) or `readAll()`. A whole read checks the content's hash
at the end (`CORRUPT`); `takeCheck()` hands that check to the caller as a
`ContentCheck` (`update`, `finish`), for one that hashes elsewhere while it
sends. If the content goes while it is read (sealed, rekeyed, or collected
after a change), the reader fails with a `ContentChangedError`; open a new
one to read what is there now.

The rest is grouped, as in the other libraries:

| Group              | Methods                                                                                                                                                                         |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `c.trash`          | `delete`, `restore` (with a second argument, under a new name), `purge`, `empty`, `contains`, `deleteVersion`, `restoreVersion`                                                 |
| `c.properties`     | `get`, `all`, `set`, `remove`: the app's metadata of the container                                                                                                              |
| `c.nodeProperties` | `get`, `all`, `set`, `remove`: metadata per node; keys `propertyTitle`, `propertyPurpose`, …                                                                                    |
| `c.previews`       | `set`, `get`, `all`, `remove`, `setContainer`, `container`, `useAsContainer`                                                                                                    |
| `c.encryption`     | `addPassword`, `addKey`, `unlock`, `unlockWithKey`, `lock`, `isUnlocked` (a getter), `keys`, `removeKey`, `seal`, `rekeyWithPassword`, `rekeyWithKey`, `sealValue`, `openValue` |
| `c.signatures`     | `signVersion`, `signContainer` (any `Signer`, such as `ed25519Signer(seed)`), `verify`, `all`, `of` (the signatures of a version)                                               |
| `c.extensions`     | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables                                                                                                  |
| `c.search`         | `query`, `refresh`, `drop`: full-text search over names, properties and textual content                                                                                         |
| `c.maintenance`    | `check`, `repair`, `compact`, `cleanCopy`, `collectGarbage`                                                                                                                     |

IDs are `Id` values (UUIDs): `Id.root` is the root folder, `Id.parse` reads
the text form, and `equals` compares two. Times are milliseconds since the
epoch. `changeCount` is a `bigint`; `keepCopies` is `null` for a file that
keeps every version.

`portableName` and `portableNameKey` tell whether a name can be exported to
a folder (the same rule in every library). `isValidName`, `isValidMediaType`
and `isValidExtensionName` tell whether a value meets the format's rules
before a call does, and `previewMediaType` names the media type of a preview
image from its first bytes.

## Off the event loop: AsyncContainer

`Container` is synchronous: a large read, a write, an import or unlocking
with a password (Argon2id) blocks the event loop while it runs. In a server,
`AsyncContainer` runs the container on a worker thread of its own and offers
the same operations as promises:

```ts
import { AsyncContainer, Id } from "amqhora";

const c = await AsyncContainer.open("notes.amqhora");
try {
  const file = await c.createFile(Id.root, "upload.bin", { content: request }); // any async source
  for await (const chunk of c.openRead(file)) response.write(chunk);
  await c.trash.delete(file); // the groups too: c.trash, c.encryption, …
} finally {
  await c.close();
}
```

Calls start in the order they are made, each in its own transaction; a
streamed write gives way while it waits for its source. Errors come back as
the same classes with the same codes. A function in the arguments (a
`Signer`'s `sign`, which may be async; `mediaTypeOf` of an import) runs on
the calling thread while the worker waits for it, and must not call the
container. For what needs the container on its own thread (several reads in
one `readTransaction`, a write's `transaction` callback, `merge`),
`c.run(moduleUrl, exportName, ...args)` imports a module of yours on the
worker and calls the function with the container. `openReader` becomes
`openRead`, an async generator; `root()` is a method there, while `info` and
`isReadOnly` are properties read when the container was opened. `AsyncContainer.spawn(
moduleUrl, exportName, ...args)` lets such a function open the container,
for example with the fixed sources of `amqhora/testing`.
`openAppConnection` opens on the calling thread. The worker keeps the
process alive only while a call runs; close the container when done.

## Errors

A broken rule of the format is an `AmqhoraError` whose `code` is the code
string of SPECIFICATION.md 3.2 (`NAME_TAKEN`, `NOT_FOUND`, …), the same in
every language. A misuse of the API (a value of the wrong type, a call after
`close`, a refused statement in a write's callback) is an
`InvalidArgumentError` or a `ClosedError`. A reader whose content went is
a `ContentChangedError`; a signature whose subject changed while the signer
ran is a `SignedChangedError` (sign again). Exchange has its own:
`DamagedArchiveError`, `UnportableNameError`, `TooLargeForZipError`. An
error of the file system comes through as Node's own (`EEXIST`, `ENOENT`),
and one of SQLite as node:sqlite's (`ERR_SQLITE_ERROR`, with `errcode` and
`errstr`). A failed operation changes nothing. An operation that would change
nothing succeeds without a new timestamp or change count. A damaged value
in the file is `CORRUPT` wherever it is read.

## Exchange

`exportTo(path, format, from)` writes a folder and everything in it that is
not in the trash to a ZIP file (`"zip"`), an SQLite Archive (`"sqlar"`) or a
folder (`"folder"`); `path` must not exist, and nothing is left there when
the export fails. `importFrom(path, format, options)` reads one into a
folder (`into`, the root by default) in one transaction, all of it or
nothing, and returns the number of files it created or updated. A file whose
name an entry takes fails with `NAME_TAKEN`, unless `updateExisting` gives
that file a new version, exactly as `write` would (its checks, its pruning).
`sealed` seals the names of what it makes and all content; without it,
`sealing` chooses for the content alone, as for `write`; `comment` and
`author` go on every version it writes; `mediaTypeOf(path)` gives each
file's media type. `c.maintenance.cleanCopy(path, { history })` writes a
copy to share, with a new container ID: without the trash, container
signatures and derived `cache_…` tables, and (without `history`) without
every version but the current one of each file.

## Merging

`c.merge(other)` merges another copy of the same container (the same
`container_id`) into `c` in one transaction and returns the conflicts it
fixed, each a `Conflict` with a `kind` (`branch`, `renamed`, `cycle`,
`too_deep`, `orphaned`, `renumbered`, `too_long`, `restored`, `unsigned`)
and the `id` it concerns (SPECIFICATION.md, section 6). `other` is only
read.

## Your own tables and SQL

`openAppConnection()` opens a second `node:sqlite` connection on the
container's file for the app's own tables (`x_<vendor>_<name>`, rule R12),
with foreign keys on, `trusted_schema` off and a busy timeout of 5 s;
read-only if the container is; `{ wal: true }` puts the file in WAL mode
until the last connection closes. A file operation and the app's SQL are
two transactions and cannot commit together.

Encryption covers files, not the app's rows. `c.encryption.sealValue` seals
a single value for its place in the app's table, and `openValue` opens it;
the password and the data key stay in the library, and a rekey by any
program that uses an Amqhora library seals the value again. The table is
`STRICT` with a primary key, the column a `BLOB`. Seal and store in one
write transaction, so that no rekey comes between them:

```ts
db.exec("BEGIN IMMEDIATE");
const body = c.encryption.sealValue("x_acme_notes", "body", [id], new TextEncoder().encode("secret"));
db.prepare("INSERT INTO x_acme_notes (id, body) VALUES (?, ?)").run(id, body);
db.exec("COMMIT");
```

Rows that must commit with a new version go through the `transaction`
option of `write` and `createFile`:

```ts
c.write(file, content, {
  transaction: (tx) => {
    tx.execute("INSERT INTO x_acme_log(version, note) VALUES (?, ?)", [tx.version.bytes, "saved"]);
  },
});
```

`tx.execute(sql, values)` runs exactly one statement in the write's
transaction and returns the number of rows it changed. It may read the
ordinary tables of `main` except the search index and write only `x_…` and
`cache_…` tables; no virtual table, recursive query, PRAGMA, ATTACH,
EXPLAIN, VACUUM, schema change or transaction statement; no NUL, no empty
statement first, nothing but white space and comments after the statement;
positional parameters only (`?`, `?NNN`) with exactly as many values, each
`null`, a number, a `bigint`, well-formed text or a `Uint8Array`. Anything
else is an `InvalidArgumentError` before it runs, and so is a statement
that does not compile (a syntax error, a missing table). An error of SQLite (a
broken constraint, `RAISE(ABORT)` in a trigger, a full disk) comes through
as node:sqlite's own error. `tx.setKeepCopies` runs `setKeepCopies` in the
same transaction; any error it throws, a failed check such as `NOT_A_FILE`
included, counts as a failed call too.

The first call of `tx` that fails, refused or failed in SQLite, fails the
whole write, even if the callback catches its error and carries on: every
later call of `tx` is refused without running, and when the callback
returns or throws, the write rolls back and throws the error of that first
call. Nothing of the write is kept: no new version or file, none of the
callback's rows. SQLite undoes only the failed statement, so committing
after it would store the version with only part of its rows. Write a
statement whose failure you expect so that it does not fail: `INSERT … ON
CONFLICT DO NOTHING`, `CREATE TABLE IF NOT EXISTS` on the app's own
connection. The callback must not call its container (an
`InvalidArgumentError`, which fails the write too) or be asynchronous.
Through `AsyncContainer.run` the write's error reaches the calling thread
as the same class, with node:sqlite's `code`, `errcode` and `errstr` for an
error of SQLite. As in SQLite's default build, which the other
libraries use, `"text"` is a string where no column has that name, here and
in `openAppConnection` (node:sqlite turns that off unless asked).

## Tests

```sh
make typescript-test typescript-lint
```

The tests run every case of `conformance/*.json` (`test/harness.ts`, printing
each file's counts) and the unit tests in `test/`; `test/robustness.test.ts`
fails every statement of an operation in turn and checks that nothing
changed. `AMQHORA_RAW_DUMP_DIR` writes each case's
raw dump, which `scripts/conformance-cross.sh` compares with the other
libraries'.
`make coverage` (or `COVERAGE_PARTS=typescript scripts/coverage.sh`)
measures the lines the tests run with Node's own coverage, leaving out
`src/testing.ts`; Node counts every line of a file, blank and comment lines
as covered.

`amqhora/testing` has `createForTesting` and `openForTesting` with a fixed
clock, ID source, random source and Argon2id cost, and `dumpForTesting`,
the canonical dump of the conformance tests.

## Working on this library

This library is one of seven that must behave identically. What an
operation does, which checks it runs and in which order, and which error it
reports are defined by the Lean model in [`../../spec/`](../../spec/README.md)
and fixed by the conformance tests; change the model first, then all seven
libraries ([CLAUDE.md](../../CLAUDE.md), "Changing behaviour: spec first").
Speed, internals and platform details are this library's own.

Code is split by subject, as in the other libraries: `open.ts` and `core.ts`
(open, create, R8–R10), `tree.ts`, `content.ts` and `chains.ts`,
`trash.ts`, `copy.ts`, `encryption.ts` and `crypto.ts`, `signatures.ts`,
`metadata.ts`, `search.ts`, `previews.ts`, `exchange.ts` with `zip.ts` and
`inflate.ts`, `merge.ts`, `maintenance.ts`, `guard.ts` (the write callback), `errors.ts`,
`validation.ts`, `sources.ts`, `dump.ts`, and `async.ts` with `worker.ts`
and `wire.ts` (AsyncContainer). `container.ts` is the public class and its
groups; `db.ts` wraps `node:sqlite`, and `rows.ts` checks each value read
from a row against the schema's constraints. Formatting is Prettier, this
README included; `tsc --noEmit` must be clean (strict, `erasableSyntaxOnly`).
[CLAUDE.md](../../CLAUDE.md), "Where things live", maps each subject to its
file here and in the other six.

Licence: MIT or Apache-2.0, at your option.
