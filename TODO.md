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
- SQLite Archive import reads each entry's data whole: modernc exposes no
  incremental BLOB API (Dart's `package:sqlite3` does; Go needs a look).
- Dart `seal` checks a blob once per version that uses it, not once per
  blob; `children()` encodes names to UTF-8 in every sort comparison.
- Merging again reports `branch` for every file whose other head is still a
  tip, although nothing changes. Decide whether a repeated merge should
  report only what it changed.
- Dart inflates with the system's zlib through FFI, which reports a deflate
  stream that ends early or has data after its end. Without a system zlib
  (Windows by default) it falls back to `ZLibDecoder`, which reports neither.
  A reader stopped partway leaks about 70 KiB of zlib state.
- Exchange (export, import, ZIP and SQLite Archive details) is outside the
  Lean model and the conformance tests; the three implementations agree by
  unit tests and by comparing their outputs by hand. Generate archive cases
  (damaged ZIP files, sqlar edge cases) into `conformance/`.
- Folder export renames the finished folder without replacing anything
  (`renameat2` with `RENAME_NOREPLACE` on Linux, `renamex_np` with
  `RENAME_EXCL` on macOS) in Dart, Go and Rust. Kotlin has no such call
  without native code: it claims the target with an empty folder and renames
  over that, so someone who deletes the claim and makes a new empty folder in
  the instant before the rename still has theirs replaced. Other platforms
  check first and then rename, as before.
- Folder import opens each listed file without following a link and checks
  that it is the file listed (device and inode). Go checks only the last part
  of the path: a folder higher up swapped for a link is still followed.
  Kotlin reads the file key from the path just after opening, so a swap and
  swap back in that instant is not caught.
- The random draws of `rekey` outside the data key and key ID (salt,
  wrapping nonce, then the nonces of sealing again) are in the same order in
  every implementation, but `conformance/README.md` fixes only the first two.
  Decide whether to fix the whole order, so that the same random source gives
  byte-identical files in every language.

## Opening untrusted files

`open` checks the schema against the canonical DDL (unknown triggers and views
are refused) and runs `PRAGMA quick_check`. Rust and Go also apply
`SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()` values (rule R10, README
section 5). Two gaps remain:

- **Dart** sets `SQLITE_DBCONFIG_DEFENSIVE`, but the limits only with a
  SQLite library that exports `sqlite3_limit`. The library package:sqlite3
  downloads by default does not; the system's does
  (`hooks: user_defines: sqlite3: source: system`).
- **Kotlin lacks `SQLITE_DBCONFIG_DEFENSIVE`.** sqlite-jdbc (up to 3.55) has
  no call for it, and its native library exports only JNI entry points.
  Closing the gap needs our own JNI library or another SQLite binding.
