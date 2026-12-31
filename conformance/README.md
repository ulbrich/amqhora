# Amqhora conformance tests

Generated from the Lean specification by `make conformance`. Do not edit these
files; change the specification instead. `make check` fails if they are out of
date. License: CC0 1.0, except 12 cases of `ed25519_verify` in `crypto.json`
(their `source` starts with "Taming the many EdDSAs"), which come from
[ed25519-speccheck](https://github.com/novifinancial/ed25519-speccheck) under
Apache-2.0.

Every implementation runs all cases and must produce exactly the expected
results. `make conformance` prints the cases, steps and error codes of each
file; SPECIFICATION 8.6 lists the counts.

| File | Slice |
|---|---|
| `tree.json` | The folder tree and app properties |
| `content.json` | Content and versions (with tree operations in between) |
| `history.json` | The trash of versions, pruning, emptying the trash, unused content (with content and tree operations in between) |
| `previews.json` | Previews (with tree operations in between) |
| `signatures.json` | Signing and verifying (with content and tree operations in between) |
| `encryption.json` | Field encryption: keys, sealed names, content and previews, sealing what is stored, a new data key (with content, tree, preview and signature operations in between) |
| `copy.json` | Copies of files and folders (with content, tree and version operations in between) |
| `metadata.json` | Node properties, the register of extension tables and full-text search (with content and tree operations in between) |
| `values.json` | Sealed values in extension tables, and a new data key for them (with content, tree, key and signature operations in between) |
| `exchange.json` | Import of ZIP files and SQLite Archives, export to ZIP, SQLite Archive and a folder (below) |
| `open.json` | Opening damaged and foreign files: rules R8–R10 and R12 (below) |
| `merge.json` | Merging copies of a container, up to three, in both directions (below) |
| `write_guard.json` | The statements a write's callback may run and those it may not (below) |
| `crypto.json` | Test vectors of the cryptography (below) |

All files but `open.json`, `merge.json`, `write_guard.json` and `crypto.json` have the same format.

## Runners

Each library runs every file with its own runner, as part of its tests:

| Library | Runner | Run with |
|---|---|---|
| Dart | `impl/dart/test/conformance_test.dart`, `conformance_open_test.dart`, `write_guard_conformance_test.dart` | `make dart-test` |
| Go | `impl/go/conformance_test.go`, `conformance_exchange_test.go`, `conformance_open_test.go`, `write_guard_test.go` | `make go-test` |
| Rust | `impl/rust/tests/conformance.rs`, `tests/conformance/open.rs` | `make rust-test` |
| Kotlin | `impl/kotlin/src/test/kotlin/org/amqhora/ConformanceTest.kt`, `ConformanceOpenTest.kt`, `WriteGuardConformanceTest.kt` (`crypto.json`: `CryptoTest.kt`) | `make kotlin-test` |
| Elixir | `impl/elixir/test/support/conformance.ex`, run by `test/conformance_test.exs`; `test/write_guard_conformance_test.exs` | `make elixir-test` |
| TypeScript | `impl/typescript/test/harness.ts` and `merge-runner.ts`, run by `test/conformance/*.test.ts` | `make typescript-test` |
| Blood | `impl/blood/src/harness.blood`, `open_harness.blood`, `merge_harness.blood`, `write_guard_harness.blood`, run by `conformance_tests.blood` (`crypto.json`: `crypto_tests.blood`) | `make blood-test` |

`make conformance-cross` runs them all again and compares the bytes they
store ([Raw dump](#raw-dump)). When a runner disagrees with a file, the
runner's library is wrong, or the model is, never the file: change the
model and regenerate.

## Format

```json
{
  "format": "amqhora-conformance/1",
  "slice": "tree",
  "license": "CC0-1.0",
  "generated_by": "spec/Vectors.lean, Lean 4.36.0",
  "cases": [
    {
      "name": "create folders and files",
      "created_at": 1700000000000,
      "chunk_size": 4194304,
      "steps": [
        { "op": "create_folder", "id": "…01", "parent": "…00", "name": "Docs",
          "now": 1700000001000, "expect": "ok" }
      ],
      "final": { "nodes": [ … ], "versions": [ … ], "blobs": [ … ], "tombstones": [ … ], "properties": [ … ] },
      "reads": [
        { "read": "children", "id": "…00", "expect": "ok", "ids": [ "…01" ] }
      ]
    }
  ]
}
```

To run a case:

1. Create an empty container with `meta.chunk_size = chunk_size`. Its clock
   returns `created_at`; its container ID must be
   `ffffffff-ffff-ffff-ffff-ffffffffffff`, which container signatures cover.
2. For each step, set the clock to `now` (if present) and run `op`. For
   `create_folder` and `create_file`, the next ID the container generates must
   be `id`; for `write` and `revert`, it must be `new_version_id`; for
   `create_file_with_content`, `id`, then `new_version_id`; for
   `sign_version` and `sign_container`, `new_signature_id`; for `add_password`
   and `add_key`, `id`; for `rekey`, `id`, and the random source returns
   `data_key`, then `key_id`; for `copy`, the IDs of `new_ids` in order and,
   when they run out, the root's ID (which is taken). If an `add_password` or
   `add_key` step has `data_key` and `key_id`, the container's random source
   must return those bytes first (the data key, then its `key_id`). All other
   random bytes (salts, nonces) come from the step's deterministic stream
   ([Random bytes](#random-bytes)); they never show in the dump, but in the
   raw dump. Passwords cost 8 KiB and 1 pass of Argon2id in the tests.
   Each library takes the clock, the ID and random sources, the Argon2id
   cost and the dump from its testing entry point, not from its ordinary
   options: Rust `amqhora::testing` (the `testing` feature), Go
   `amqhoratest`, Dart `package:amqhora/testing.dart`, Kotlin
   `org.amqhora.testing`, Elixir `Amqhora.Testing`, TypeScript
   `amqhora/testing`; Blood, whose packages cannot hide a module, sets
   the fields of `Sources` and calls `Container.dump`.
3. Compare the result with `expect`: `"ok"`, or the error code
   (`NOT_FOUND`, `ID_TAKEN`, `HARD_DELETED`, `INVALID_NAME`, `NOT_A_FOLDER`,
   `IS_ROOT`, `NAME_TAKEN`, `CYCLE`, `IN_TRASH`, `NOT_IN_TRASH`,
   `NOT_DELETABLE`, `NOT_A_FILE`, `NESTED_TOO_DEEP`, `INVALID_PROPERTY`,
   `NOT_WRITABLE`, `INVALID_MEDIA_TYPE`, `INVALID_TEXT`, `VERSION_TOO_LONG`,
   `IS_HEAD`, `INVALID_PREVIEW`, `NOT_ENCRYPTED`, `LOCKED`, `WRONG_KEY`,
   `LAST_KEY`, `INVALID_KEY`, `SIGNED`, `UNSUPPORTED_VERSION`, `INVALID_TABLE`,
   `INVALID_QUERY`; `CORRUPT` only in `open.json` and `values.json`), `INVALID_RANGE`
   (below), or in `exchange.json` one of three names of its own (below). A
   failed step must not change anything, and neither does a step that
   succeeds without anything to change (renaming to the same name, for
   example): no timestamp and no `change_count` moves.
4. After the last step, compare the canonical dump with `final`, and read every
   version's content back: its SHA-256 must be the version's `blob` (for a
   sealed version, its HMAC with the content key, which reading checks; while
   the container is locked, sealed versions are skipped).
5. Run every read of `reads` on the final state, in order
   ([Reads](#reads)).

| Operation | Fields |
|---|---|
| `create_folder`, `create_file` | `id`, `parent`, `name`, `now`; `sealed: true` for a sealed name |
| `rename` | `id`, `name`, `now` |
| `move` | `id`, `parent`, `now` |
| `move_as` | `id`, `parent` (the target folder), `name` (the new name), `now` |
| `soft_delete` | `id`, `now` |
| `restore` | `id`, `name` (new name or `null`), `now` |
| `purge` | `id` |
| `set_deletable`, `set_writable` | `id`, `value` (`true` or `false`), `now` |
| `write` | `id` (the file), `new_version_id`, `content`, `media_type`, `comment`, `created_by` (both may be `null`), `sealing` (`like_current`, `sealed` or `plain`: how the new version is sealed, SPECIFICATION 2.11), `now`; with `pieces` (a list of texts whose concatenation is `content`), write through the streaming write, one piece per read of its source, if it fits (such steps always succeed) |
| `read_range` | `id` (the file), `version_id` (`null` for the current version), `start`, `end` (`null` for the end of the content); read through the streaming read. A successful step also has `bytes` (hex), what the read must give |
| `create_file_with_content` | `id`, `parent`, `name` as for `create_file`, then `new_version_id`, `content`, `media_type`, `comment`, `created_by` as for `write`, and `now`; `sealed_name: true` for a sealed name, `sealing` as for `write`; with `pieces` (a list of texts whose concatenation is `content`), create through the streamed creation, one piece per read of its source, if it fits. Unlike `write`'s, such a step may fail: it fails as `create_file_with_content` does, and leaves no file |
| `set_head` | `id` (the file), `version_id`, `now` |
| `revert` | `id` (the file), `version_id` (the one to copy), `new_version_id`, `comment`, `created_by`, `sealing` as for `write`, `now` |
| `set_property` | `key`, `value` (text); no `now`: app properties carry no timestamps |
| `remove_property` | `key`; removing a key that is not set succeeds and changes nothing |
| `soft_delete_version` | `id` (the file), `version_id`, `now` |
| `restore_version` | `id` (the file), `version_id`; no `now`: only `deleted_at` changes, back to `null` |
| `set_keep_copies` | `id` (the file), `value` (a number, or `null` to keep every version), `now` |
| `empty_trash`, `gc_blobs` | no fields |
| `set_preview` | `id` (the node; the root for the container preview), `image` (hex), `max_px`, `now` |
| `use_as_container_preview` | `id`, `now` |
| `remove_previews` | `id` |
| `sign_version` | `id` (the file), `version_id`, `new_signature_id`, `private_key` and `public_key` (Ed25519, hex), `signer` (text or `null`), `now` |
| `sign_container` | `new_signature_id`, `private_key`, `public_key`, `signer`, `now` |
| `verify` | `id` (the signature); a successful step also has `result`: `valid`, `changed` or `invalid` |
| `add_password` | `id`, `password` (text), `label` (text or `null`), `now`, and `data_key` and `key_id` (hex) if the container has no key yet |
| `add_key` | as `add_password`, with `raw_key` (hex) instead of `password` |
| `unlock` | `password` or `raw_key` |
| `lock` | no fields |
| `remove_key` | `id` |
| `copy` | `id` (the node), `parent` (the folder to copy into), `name` (text, or `null` for the node's own name), `new_ids`, `now` |
| `seal` | `id` (the node to seal with everything below it) |
| `rekey` | `id` (the new wrapping), `password` or `raw_key`, `label`, `data_key` and `key_id` (hex), `now` |
| `set_node_property` | `id` (the node), `key`, `value` (text); no `now`: setting a property changes no node row |
| `remove_node_property` | `id`, `key`; removing a key that is not set succeeds and changes nothing |
| `register_extension` | `name`, `purpose`, `owner` (text or `null`; `""` is no owner), `now` (the entry's `changed_at`) |
| `remove_extension` | `name`; never fails |
| `search` | `query`, `limit`; a successful step also has `hits`, the set of hits sorted by `id`: `id` (the node), `version_id` (its current version or `null`), `path` (as the view `live_nodes` gives it). Compare the set: sort the hits by `id`; their order (rank) and snippets are SQLite's and not compared. The model never expects more hits than `limit` |
| `sql` | `sql`, a statement that another program runs on the container between two operations of the library; in `signatures.json` and `encryption.json` it stores a signature of the reserved scheme `cms` (SPECIFICATION 2.10), whose `verify` gives `UNSUPPORTED_VERSION`; in `metadata.json` it damages or replaces the search index `cache_search` (SPECIFICATION 2.14), and the next `search` must rebuild it; in `values.json` it creates the tables of the sealed values, several statements in one `sql` |
| `seal_value` | `table`, `column`, `row` (the primary key, in its order: a list of `{"integer": "<decimal>"}`, `{"text": "…"}` and `{"blob": "<hex>"}`), `plain` (text; the bytes are its UTF-8 encoding) and `sql`. If sealing succeeds, run `sql` on a connection of its own to the container's file, with the sealed value as its only parameter: it stores the value |
| `open_value` | `table`, `column`, `row` as for `seal_value`, and `sql`, a query on a connection of its own whose only value is the one to open; a successful step also has `plain`. The query may read another place than the one named, and the value then does not open (`CORRUPT`) |

`content` is text; the bytes are its UTF-8 encoding.

A `read_range` step can expect `INVALID_RANGE`, which is not a code of SPECIFICATION
3.2: the libraries report a range outside the content with their
invalid-argument error (Go a plain error, not an `*Error`; Rust
`Error::InvalidArgument`; Kotlin `InvalidArgumentException`; Dart a
`RangeError`; Elixir an `ArgumentError`; TypeScript an
`InvalidArgumentError`; Blood an `Error` of kind `.InvalidArgument`). `start` and `end` may be negative; Rust's `u64` cannot hold
that, so its runner passes `u64::MAX` instead, which lies past the end of any
content.

IDs are 32 lowercase hex digits (a UUID without dashes). Times are Unix
milliseconds.

### Reads

The cases of the nine slices of operation sequences (`tree.json` to
`values.json`) end with `reads`: reading calls on the final state and what
they return, computed by the model's `spec/Amqhora/Reads.lean`. A read
changes nothing. Each has `read`, its arguments and `expect`, which is
`"ok"` or an error code; with `"ok"` it also has its result, under the key
the table names.

| `read` | Arguments | Result | The library's call |
|---|---|---|---|
| `children` | `id` | `ids`: the children outside the trash, by name in byte order, then by ID | `children` |
| `is_in_trash` | `id` | `value`: `true` or `false` | `is_in_trash` (`trash.contains` in most libraries) |
| `path_of` | `id` | `path`: the names from the root, joined by `/`; empty for the root | `path_of` |
| `node_at` | `path` | `id` | `node_at` |
| `versions` | `id` | `ids`: oldest first, those in the trash included | `versions` |
| `get_preview` | `id`, `min_px` | `max_px` of the preview shown at that size, or `null` without previews | `get_preview` |
| `signatures` | none | `ids`: every signature, by `created_at`, then ID | `list_signatures` |
| `open_value` | `table`, `column`, `row`, `sql`, as for the step | `plain` | `open_value` |

The reads cover every node of the final state, every ID that was purged
(`NOT_FOUND`), the path of every node outside the trash, a path with empty
parts, a name no node has, every sealed value in an extension table, and for
previews the sizes 1, each preview's
`max_px` and one more than the largest.

### Canonical dump

```json
{
  "nodes": [
    { "id": "…", "parent": "…" | null, "type": "root" | "folder" | "file",
      "name": "…" | null, "name_sealed": false, "name_mac": "<hex>" | null, "head": "…" | null, "is_writable": true, "is_deletable": true,
      "keep_copies": 3 | null, "change_count": 0,
      "created_at": 0, "updated_at": 0, "changed_at": 0, "deleted_at": 0 | null }
  ],
  "versions": [
    { "id": "…", "node": "…", "parent": "…" | null, "version": "2.1.1",
      "blob": "<sha-256 hex>", "media_type": "text/plain", "comment": "…" | null,
      "created_by": "…" | null, "created_at": 0, "deleted_at": 0 | null, "sealed": false }
  ],
  "blobs": [ { "hash": "<sha-256 hex>", "size": 10, "chunks": [4, 4, 2], "sealed": false } ],
  "tombstones": [ { "id": "…", "kind": "node" | "version", "node": "…" | null, "version": "…" | null } ],
  "properties": [ { "key": "…", "value": "…" } ],
  "previews": [ { "node": "…", "max_px": 64, "media_type": "image/png", "hash": "<sha-256 hex>" | null,
                  "size": 120, "created_at": 0, "sealed": false } ],
  "signatures": [ { "id": "…", "scope": "version" | "container", "version": "…" | null,
                    "scheme": "ed25519", "signer": "…" | null, "public_key": "<hex>" | null,
                    "payload": "<the signed JSON>", "created_at": 0 } ],
  "node_properties": [ { "node": "…", "key": "…", "value": "…" } ],
  "extension_tables": [ { "name": "x_…", "purpose": "…", "owner": "…" | null, "changed_at": 0 } ],
  "keys": [ { "id": "…", "key_id": "…", "kdf": "argon2id" | "raw", "label": "…" | null, "created_at": 0 } ],
  "unlocked": false
}
```

Nodes, versions and tombstones are sorted by ID (byte order, which equals the
order of the hex strings), blobs by hash, properties by key (byte order of
the UTF-8 encoding, SQLite's `BINARY` collation), previews by node and
`max_px`, node properties by node and key, the register by name, signatures
and keys by ID. A preview's `hash` and `size` are the SHA-256 and
length of its image. The dump leaves out the signature bytes: Ed25519 is
deterministic, but the runners check them by verifying every Ed25519
signature at the end of a case instead, which must not give `invalid`.
Signatures of scheme `cms` have `public_key` `null`. `chunks` lists the sizes of the
blob's chunks in order. A version's tombstone names its file (`node`) and its
version string; a node's has `null` for both.

Sealed values appear in plain form while the container is unlocked; while it
is locked, a sealed name, comment or author is `null`, and so is a sealed
preview's `hash`. A preview's `size` is always the length of the plain image.
A sealed blob's `hash` (and the `blob` of its versions) is HMAC-SHA-256 with
the content key, `name_mac` HMAC-SHA-256 of the plain name with the name MAC
key. `unlocked` says whether the connection holds the data key.

### Random bytes

Which random bytes an operation draws, and in which order, is part of the
format's contract (SPECIFICATION I3): the same random source gives the same stored
bytes in every implementation. Each draw takes the next bytes of the source:
a data key 32, a `key_id` 16, a salt 16, a nonce 24 (one per sealed value,
SPECIFICATION 2.11). Only successful operations are covered: a failing operation
may have drawn bytes before it failed. Nothing else draws: unlocking,
signing (Ed25519 is deterministic), exports and clean copies, and every
operation on plain values.

| Operation | Draws, in this order |
|---|---|
| `add_password`, `add_key` | The first wrapping only: the data key, then its `key_id`. A password: the salt. The nonce of `wrapped_key` |
| `rekey` | The data key, its `key_id`; a password: the salt; the nonce of `wrapped_key`. Then, sealed again: the names of `nodes` by ID; `comment`, then `created_by`, of `versions` by ID (only those sealed); the chunks of the sealed blobs by their stored hash, each by `seq` (none if the new hash is the old one); `previews` by node ID and `max_px`; the values in extension tables by table name, column (in the table's order) and key (its columns in the key's order, compared as `BINARY`) |
| `seal_value` | The nonce |
| `seal` | Of the node and everything below it, trash included: `comment`, then `created_by`, of the plain versions by ID (only those that are not null); the plain names by node ID (never the root's); the chunks of the plain blobs of those versions by their plain hash, each by `seq` (none if the sealed blob exists already); the plain previews by node ID and `max_px` |
| `write`, sealed | The chunks by `seq` (none if the sealed blob exists already); `comment`; `created_by` (each only if not empty); then the file's plain previews by `max_px` |
| `revert` to a sealed copy | As `write`, sealed: the chunks by `seq` only if the old version is plain (none if the sealed blob exists already); `comment`; `created_by` (each only if not empty); then the file's plain previews by `max_px` |
| `create_file_with_content` | The name if `sealed_name`; then, if `sealing` is `sealed`, as `write`, sealed: the chunks by `seq` (none if the sealed blob exists already), `comment`, `created_by` (each only if not empty). A new file has no previews |
| `create_folder`, `create_file` with `sealed: true`; `rename` and `move_as` of a sealed name to another name (a `move_as` that keeps the name keeps its stored name and draws nothing); `restore` of a sealed name with a new name (also the same one) | The name |
| `set_preview` of a file with a sealed version | The image (none if the same preview is stored already) |
| `use_as_container_preview` | The node's sealed previews by `max_px` |
| `copy` | Node by node, the node before what is inside it, children by ID: the sealed name, then the sealed previews by `max_px` |
| `merge` | The names written anew (a row that changed and was or becomes sealed) by node ID, then the previews sealed anew (plain in the stored row, sealed in the result) by node ID and `max_px` |
| `import` with sealing (SPECIFICATION 2.13) | Entry by entry, in the order of the archive: the name of each folder it creates, from the top, if `sealed`; the file's name if it makes the file and `sealed`; then, if the version is sealed, as `write`, sealed: its chunks by `seq` (none if the sealed blob exists already), `comment`, `created_by` (each only if not empty), the file's plain previews by `max_px` |

"By ID" and "by hash" mean byte order, as in the dump. A test sets the
deterministic stream of step *n* (counted from 1; 0 before the first step)
after the bytes it queues: SHA-256 of *n* and a block counter, both 8 bytes
big-endian, for the blocks 0, 1, 2, …, one after the other. The stream starts
anew at every step, so bytes a failing step drew do not shift later ones.

### Raw dump

The Lean model has neither XChaCha20 nor Argon2id, so the files cannot give
the expected salts, nonces and ciphertexts. Instead, `make
conformance-cross` runs every implementation's runner with the environment
variable `AMQHORA_RAW_DUMP_DIR` set and compares what they write byte by
byte; no implementation is the reference. For case *i* (from 1) of
`tree.json`, `content.json`, `history.json`, `previews.json`,
`signatures.json`, `encryption.json`, `copy.json`, `exchange.json`,
`metadata.json` and `values.json`, a runner writes `<slice>-<i, three digits>.txt` to that
directory after the last step, the container closed. For case *i* of
`merge.json` it writes the copy merged into, after the merges of step 5:
`merge-<i, three digits>-a.txt` for A, `merge-<i, three digits>-b.txt` for
B. `open.json` has no raw dump: opening and the steps of `after` draw
nothing, so its stored bytes are those of the steps of the other files and
of the damage. Each file holds the case's name and a line break, then for
each table (`sqlite_schema` of type `table`, names not starting with
`sqlite_` or `cache_`, by name: derived tables hold SQLite's own bytes) its
name and a line break, then for each row a space, the columns in schema
order (`pragma_table_info`, by `cid`), each as SQLite's `quote()` gives it,
separated by commas, and a line break. Rows are sorted by those quoted values,
column by column. The row `created_by` of `meta` is left out: it names the
library that wrote the file.

## `exchange.json`

The cases have the format above, generated by `spec/ExchangeVectors.lean`.
Besides operations of the other files, their steps import and export
(SPECIFICATION 2.13). Each case has a `kind`: `zip`, `sqlar` or `folder` (an
import) or `export`.

| Operation | Fields |
|---|---|
| `import` | `format` (`zip`, `sqlar` or `folder`), `archive`, `into` (the target folder), `new_ids`, `now`; the import's options, each only where it differs from the default: `sealed: true` (seal names and content), `update_existing: true` (a file entry whose name a file holds updates that file), `sealing` (`sealed` or `plain`, as for `write`; absent: `like_current`), `comment` and `created_by` (text for every version the import writes; absent: none), `media_type` (what the app's media-type callback returns for every file; absent: no callback). A successful step also has `files`, the number of files `import` returns, created and updated |
| `export` | `format`, `from` (the folder to export); a successful step also has `files` and `entries` |
| `sql` | `sql`, a statement that another program runs on the container's file between two operations of the library |

An `import` step's `archive` is the ZIP file as hex; for an SQLite Archive, a
list of SQL statements that make it in a new, empty database file (the
`CREATE TABLE` of `sqlar` or something else, then an `INSERT` per row); for a
folder, the list of what it holds, each a folder (`{"path": "a/b", "folder":
true}`), a file (`{"path": "a/b.txt", "content": "text"}`) or a symbolic
link (`{"path": "l", "link": "b.txt"}`), each folder before what is inside
it, which the runner makes in that order in a new folder; or `null` for the
file or folder the last `export` step of the case wrote. The runner writes it
to a file and imports it with the step's options: without `media_type`
with the default media type, `application/octet-stream`; sealed only with
`sealed: true` or `sealing`.

A case with an `sql` step keeps its container in a file (a runner may also
run the statement on the container's own connection). Here the cases use it for
a crafted file: one statement makes every blob claim 0xFFFFFFFF bytes or
more, which a ZIP file cannot hold, and a later one sets the true sizes
again. The container's ID source gives the IDs
of `new_ids` in order (folders, then each file and its version, entry by
entry; a file entry that updates a file takes one ID, for its version, and
none before its name is looked up) and, when they run out, the root's ID,
as for `copy`; an import may leave some unused.

An `export` step writes to a new path. Its `entries` list what the archive
holds, in order: for ZIP the records of the central directory, for an SQLite
Archive the rows by name; `null` for a folder. A runner compares every field
whose expected value is not `null`:

| Field | ZIP | SQLite Archive |
|---|---|---|
| `name` | The name in the directory, with `/` at the end of a folder | `name` |
| `folder` | Whether the name ends with `/` | Whether `mode & 0xF000` is `0x4000` |
| `size` | The uncompressed size | `sz` (`null` for a folder) |
| `crc32` | The CRC-32 | |
| `dos_date`, `dos_time` | The MS-DOS date and time | |
| `unix_time` | The time of the extended timestamp field 0x5455 | |
| `mtime` | | `mtime` |

A file's time is that of its current version; a file without content and a
folder have their node's `updated_at` (SPECIFICATION 2.13).

A name in a ZIP file that is not plain ASCII must have the UTF-8 flag. After a
failed export, nothing may exist at its path.

Three codes in `expect` are not error codes of SPECIFICATION 3.2 but names
for three of its errors without a code, which the libraries report with
errors of their own: `DAMAGED_ARCHIVE`, a
damaged or unsupported archive (Go `ErrDamagedArchive`, Rust
`Error::DamagedArchive`, Kotlin `DamagedArchiveException`, Dart
`FormatException`, Elixir `Amqhora.DamagedArchiveError`, TypeScript
`DamagedArchiveError`, Blood the kind `.DamagedArchive`); `UNPORTABLE_NAME`, a name a folder export refuses (Go
`ErrUnportableName`, Rust `Error::UnportableName`, Kotlin
`UnportableNameException`, Dart a `FileSystemException`, Elixir
`Amqhora.UnportableNameError`, TypeScript `UnportableNameError`, Blood
`.UnportableName`); and
`TOO_LARGE_FOR_ZIP`, an export a ZIP file without ZIP64 cannot hold (Go
`ErrTooLargeForZIP`, Rust `Error::TooLargeForZip`, Kotlin
`TooLargeForZipException`, Dart a `FileSystemException`, Elixir
`Amqhora.TooLargeForZipError`, TypeScript `TooLargeForZipError`, Blood
`.TooLargeForZip`).

## `open.json`

Opening a file that another program damaged or wrote (SPECIFICATION 5, rules
R8–R10 and R12). Unlike every other file, the expected outcomes here do not
come from the model, which has no bytes, schema or `meta`: they are written by
hand from SPECIFICATION.md's rules in `spec/OpenVectors.lean`, like the
archives of `exchange.json`. The model gives only the results of the steps
around them and the final dump.

```json
{ "name": "nodes_parent missing", "rule": "R9", "created_at": 1700000000000, "chunk_size": 4194304,
  "setup": [ { "op": "create_folder", … , "expect": "ok" } ],
  "damage": [ { "sql": "DROP INDEX nodes_parent" } ],
  "expect": "ok",
  "check": ["missing_index"], "after": [ … ], "final": { … } }
```

To run a case:

1. Create a container in a new file, with the clock, ID source and random
   source of the other files (above), and run the steps of `setup` as there,
   numbered from 1. All of them succeed. Close the container.
2. Do what `damage` lists, in order. Each item has one key:
   - `sql`: an SQL statement. All `sql` items of a case run in order on one
     plain SQLite connection to the file, opened before the first and closed
     after the last, so that a `PRAGMA` holds for the statements after it.
     Open it with the driver's defaults and set nothing on it: no
     `foreign_keys`, no `SQLITE_DBCONFIG_DEFENSIVE` (it would refuse `PRAGMA
     writable_schema = ON`), not the library's own connection. The statements
     set what they need (`PRAGMA writable_schema = ON`, `PRAGMA
     ignore_check_constraints = ON`, `PRAGMA application_id = …`); none may
     fail.
   - `file`: hex; the file's whole content becomes these bytes (none for an
     empty file).
   - `truncate`: a number; the file is cut to that many bytes.

   `sql` items always come before the others.
3. Open the file with the library, with the same clock, ID and random sources
   and Argon2id cost as in step 1, and compare with `expect`: `"ok"` or one of
   `NOT_A_CONTAINER`, `UNSUPPORTED_VERSION`, `CORRUPT`. A case that does not
   open ends here; it has no `check`, `after` or `final`.
4. Run `check` with content (Go `Maintenance().Check(ctx, true)`; Rust,
   Kotlin and Dart with `CheckOptions` or the argument `content` set to
   true; Elixir `Maintenance.check(c, content: true)`, TypeScript
   `maintenance.check({ content: true })`, Blood `c.check(true)`), take the kind of
   each problem it reports, sort them by their bytes, and compare the list
   with `check` (empty for a healthy file). The details are not compared.
5. Run the steps of `after` on the opened container as in the other files,
   numbered on from the last step of `setup` (the random stream of step
   *n*), each with its `expect`; a failed one must change nothing. A
   container opened anew is locked.
6. Compare the canonical dump with `final`, as in the other files. Damage of
   an `ok` case never changes what the dump shows, except text that is not
   UTF-8 in a node property (key or value) or in the register of extension
   tables, which the dump shows with U+FFFD. A case has `dump` instead of
   `final` when the damage is text that is not UTF-8 where the dump reads it
   strictly (a node's name, a version, a container property, a password's
   label, a signer, a tombstone; SPECIFICATION R10): the dump must then fail
   with that code (`CORRUPT`). Such a case has no steps in `after`.

`rule` names the rule of SPECIFICATION 5 a case is about (`R8`, `R9`, `R10`
or `R12`), for people. Some cases damage the same thing twice to pin the order
of `open`'s checks (SPECIFICATION 5, the flowchart): `application_id`, then
`user_version`, the schema, `PRAGMA quick_check`, `meta`, and last
`min_reader_version`. Damaged `kdf_params` do not stop `open`: `unlock` with a
password reports them (`CORRUPT`, SPECIFICATION 2.11), which `after` steps
check. A damaged virtual table (an app's FTS5 table `x_…`, or `cache_search`)
is not an error either: `open` checks such files table by table, skipping
virtual tables (R10), and search rebuilds its index.

## `write_guard.json`

The statements of a write's callback (SPECIFICATION 5.6, "Rows that belong
to a new version"), which every library holds to the same line. Like
`open.json`, its expectations come from the rules, not from the model, which
has no SQL: they are written by hand in `spec/WriteGuardVectors.lean`.

```json
{ "format": "amqhora-conformance/1", "slice": "write_guard",
  "setup": [ "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)", … ],
  "cases": [ { "name": "an insert with a value", "sql": "INSERT INTO x_t(v) VALUES (?)",
               "values": ["p"], "expect": "ok" }, … ],
  "final": [ { "sql": "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)", "value": "…" }, … ] }
```

To run the file:

1. Create a container in a new file. Open the app's connection
   (`open_app_connection`) and run each statement of `setup` there: the
   app's tables, an FTS5 table, two views, and tables with triggers that
   write or read what a callback may or may not.
2. Create the file `a` in the root, let it keep every version
   (`set_keep_copies` with none), and run a search, so that `cache_search`
   exists.
3. For each case in order, write a version of `a` with a callback that runs
   `sql` with `values`, all text, in order, and fails with its error.
   - `"ok"`: the write succeeds.
   - `"INVALID_ARGUMENT"`: the write fails with the language's
     invalid-argument error and the container's dump is unchanged. Run it a
     second time with a callback that ignores the statement's error: the
     write still fails the same way and changes nothing.
4. Run each query of `final` on the app's connection: its first column, as
   text, is `value`. These show what the statements that ran wrote, and
   that no refused one wrote anything, including through a trigger.

## `merge.json`

SPECIFICATION 6 defines merging. A merge case has no `steps` and no
`final`; instead:

1. Create container A as above and run the steps of `base`.
2. Make copy B: a copy of A's file, opened anew, so locked (`VACUUM INTO`
   will do). With `"other_container": true`, B is instead a new container
   whose ID is `ffffffff-ffff-ffff-ffff-fffffffffffe`. If a step of
   `between` names copy `c`, make copy C the same way as B.
3. Run the steps of `between`, if there are any, in order. Each has `copy`
   (`"a"`, `"b"` or `"c"`) and is either a step as above, run on that copy,
   or a merge: `{"op": "merge", "copy": "a", "from": "c", "expect": "ok",
   "conflicts": […], "merged": {…}}` merges copy `from` into copy `copy` and
   is checked like the merge of step 5.
4. Run the steps of `a` on A and those of `b` on B, as above.
5. Merge B into A and compare with `expect`: `"ok"`, or `OTHER_CONTAINER`,
   `LOCKED` or `WRONG_KEY`. If it is `"ok"`, A's dump must be `merged` and
   the conflicts, in order, `conflicts` (each `kind`, one of the kinds of
   SPECIFICATION 6, and `id`); merging B into A again, or merging a copy of
   A into A, must change nothing and report no conflict. Otherwise A must not have changed. B never
   changes.
6. Do it all again the other way: merge A into B; B's dump must be `merged`
   and the conflicts `conflicts_b`. The merged copy is the same either way;
   the report is not, as it holds only what the merge changed in the copy
   merged into.

The steps of a case, merges included, are numbered from 1 in the order they
run: `base`, `between`, `a`, `b`, then the merge of step 5, the same in
both directions. Before each step the random source of the copy it runs on
starts the deterministic stream of that number ("Random bytes", above); a
copy starts with the stream of step 0. The merges that must change nothing
draw on without a new stream.

## `crypto.json`

Test vectors for the cryptography the format uses; every implementation checks
them with the libraries it uses. The file's `format` is `amqhora-crypto/1`,
and it has no `cases`: each key below holds a list of vectors (`amqhora`
one object).

| Key | What |
|---|---|
| `ed25519` | RFC 8032, section 7.1: private key, public key, message, signature |
| `ed25519_verify` | Verification edge cases: `source`, `case` (what it tests), `public_key`, `message`, `signature`, and `valid`, whether the signature is valid under the rule of SPECIFICATION 2.10 |
| `hmac_sha256` | RFC 4231, test cases 1 and 2 |
| `hkdf_sha256` | RFC 5869, test case 1 (with salt; Amqhora's own derivation has none) |
| `xchacha20poly1305` | draft-irtf-cfrg-xchacha-03, A.3.1: key, nonce, associated data, plaintext, ciphertext with tag |
| `argon2id` | Password, salt, memory, passes, output (one lane, 32 bytes) |
| `amqhora` | A data key and its `key_id`, the derived keys, a name MAC and a content MAC, a sealed name with its nonce and associated data, and a password-wrapped data key |

The Argon2id outputs and the `amqhora` section were computed with Go's
`golang.org/x/crypto` and confirmed with libsodium in the Dart tests.

`ed25519_verify` holds 27 cases. Only 4 are valid. A verifier must give
exactly the expected boolean for each; it is the result of libsodium's
`crypto_sign_verify_detached` (checked with libsodium 1.0.18).

| Cases | Source | What they test |
|---|---|---|
| 12 | "Taming the many EdDSAs" (Chalkias, Garillot, Nikolaenko, 2020), cases 0 to 11 of `cases.json` in github.com/novifinancial/ed25519-speccheck | Public key A and commitment R of small or mixed order, S ≥ L, non-canonical encodings of A and R. Only case 3 is valid |
| 13 | Built for Amqhora with curve25519-dalek | A plain valid signature; S + L; S with its top bits set; A or R the neutral element, also as y = p + 1 and with the sign bit set; A of order 8 or 4 where the equation still holds; A of mixed order where k is or is not a multiple of 8 (only the first is valid); A not on the curve |
| 2 | RFC 8032, 7.1 | Test 1 (valid) and test 2 with one bit of the message changed |

The cases where "the equation holds" are the ones a lax verifier accepts:
they separate the strict rule from cofactored verification and from
verifiers that skip the small-order checks.
