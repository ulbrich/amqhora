# TODO

Work that is agreed but not done yet. Slices and open format decisions are in
the README (sections 7 and 8.6).

## Other

- Atomic "create a file with content" in one call and one transaction
  (today: `createFile`, then `write`).
- Proofs still missing: single root, valid parents, no cycles, unique and
  valid names, version invariants (see `spec/README.md`).
- CMS signatures (README 2.10): `verify` returns `UNSUPPORTED_VERSION` for
  them today.
- Lean: prove that `seal` and `rekey` keep each version's plain content
  (`VersionsKept` compares the description only).
- Streaming reads and writes are unit-tested only; the conformance runners
  read content back through them but no generated case reads a byte range.
- Merge tests: no generated case merges copies that were merged before, so
  some tie-breaks (`deleted_at` and later in the node order, version strings
  that differ between copies, chained head fallbacks) are never reached. Add
  cases with three copies and merges in between.
- The merge tree fix (step 4) is still quadratic in every implementation on
  one crafted shape: a 10,000-deep chain changed later the deeper it goes,
  plus 5,000 leaves with smaller IDs under its lowest nodes (about 1.7 s in
  Go, 1.1 s in Dart). The walk is in memory, so the index `nodes_parent` does
  not help; a path-maximum index would fix it.
- Argon2id runs inside the write transaction of `add_password` and `rekey`
  (Dart and Go); derive the key before taking the write lock.
- SQLite Archive import reads each entry's data whole: modernc exposes no
  incremental BLOB API (Dart's `package:sqlite3` does; Go needs a look).
- Dart `seal` checks a blob once per version that uses it, not once per
  blob; `children()` encodes names to UTF-8 in every sort comparison.
- Merging again reports `branch` for every file whose other head is still a
  tip, although nothing changes. Decide whether a repeated merge should
  report only what it changed.
- `TestWaitsForAnotherWriter` (Go) failed once with `SQLITE_BUSY` under heavy
  load and passed 60 runs since; watch it.
- Run the Go tests with the race detector (`CGO_ENABLED=1 go test -race`).
- Dart: `ZLibDecoder` does not report a deflate stream that ends early or has
  data after its end, so the Dart reader only refuses a deflated entry of
  fewer than 2 bytes; the CRC-32 and size checks catch the rest of what
  matters, but such an archive is damaged by README 2.13. Use a raw inflater
  that reports the end of the stream.
- Exchange (export, import, ZIP and SQLite Archive details) is outside the
  Lean model and the conformance tests; the three implementations agree by
  unit tests and by comparing their outputs by hand. Generate archive cases
  (damaged ZIP files, sqlar edge cases) into `conformance/`.
- Folder export (every implementation) checks that the target does not
  exist, then renames the finished folder onto it: an empty directory created
  in between is replaced. `renameat2` with `RENAME_NOREPLACE` (Linux; macOS
  has `renamex_np` with `RENAME_EXCL`) would close the gap.
- Folder import (every implementation) opens each file by the path it
  listed: a symbolic link swapped in after the listing is followed. Open with
  `O_NOFOLLOW` (and check that the opened file is the one listed).
- `next_label` (every implementation) loads every version tombstone of the
  file on each write, so writes to a file slow down as its tombstones
  accumulate. Look up only the strings that can collide.
- ZIP export (every implementation) holds a file's whole content and its
  deflated copy in memory at once; stream both.

## Opening untrusted files

`open` checks the schema against the canonical DDL (unknown triggers and views
are refused) and runs `PRAGMA quick_check`. The Rust crate also applies
`SQLITE_DBCONFIG_DEFENSIVE` and `sqlite3_limit()` values (rule R10, README
section 5). **Dart and Go still lack both.** Neither `package:sqlite3` nor
`database/sql` with modernc exposes them directly; both need a look at the
lower-level APIs (the Rust crate's values in `impl/rust/src/container.rs`
are the model).
The Kotlin library sets the `sqlite3_limit()` values but **lacks
`SQLITE_DBCONFIG_DEFENSIVE`**: sqlite-jdbc has no way to set it.
