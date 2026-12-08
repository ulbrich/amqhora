# TODO

Work that is agreed but not done yet. Slices and open format decisions are in
the README (sections 6, 7 and 8.6).

## Streaming content

- Dart: `Stream<List<int>> openRead(file, {version})` and
  `Future<VersionId> write(file, Stream<List<int>> content, {mediaType, …})`,
  like `File.openRead` in `dart:io`. Async: one chunk is read or written
  between awaits, so the UI never blocks for long. This also settles the
  sync-or-async question for content.
- Go: `OpenReader(ctx, file) (io.ReadCloser, error)` and
  `WriteFrom(ctx, file, r io.Reader, mediaType, …) (ID, error)`, one
  transaction per write.
- Both: hash while streaming (SHA-256 over the whole content), store chunk by
  chunk, keep at most one chunk in memory. Reading part of a file
  (`offset`, `length`) falls out of the chunk table.
- Conformance: content larger than several chunks, read back in parts.

## Other

- Atomic "create a file with content" in one call and one transaction
  (today: `createFile`, then `write`).
- Version strings must never be reused once versions can be deleted
  (trash and pruning slice): remember used strings, e.g. in the tombstone.
- Blob garbage collection (`gc_blobs`): content of purged files stays until
  then.
- Proofs still missing: single root, valid parents, no cycles, unique and
  valid names, version invariants (see `spec/README.md`).
- Merging (README 6.2) must respect the depth limit: concurrent moves can each be
  valid and together nest a subtree deeper than 255 levels. Decide the fix
  (like a cycle: the node moved later goes to the root).
- Run the Go tests with the race detector (`CGO_ENABLED=1 go test -race`).

## Opening untrusted files

`open` checks the schema against the canonical DDL (unknown triggers and views
are refused) and runs `PRAGMA quick_check`. Still missing from rule R10
(README section 5): `SQLITE_DBCONFIG_DEFENSIVE` and `sqlite3_limit()` values. Neither
`package:sqlite3` nor `database/sql` with modernc exposes them directly; both
need a look at the lower-level APIs.
