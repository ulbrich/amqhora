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
- Argon2id runs inside the write transaction of `add_password` and `rekey`
  (both implementations); derive the key before taking the write lock.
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

## Opening untrusted files

`open` checks the schema against the canonical DDL (unknown triggers and views
are refused) and runs `PRAGMA quick_check`. Still missing from rule R10
(README section 5): `SQLITE_DBCONFIG_DEFENSIVE` and `sqlite3_limit()` values. Neither
`package:sqlite3` nor `database/sql` with modernc exposes them directly; both
need a look at the lower-level APIs.
