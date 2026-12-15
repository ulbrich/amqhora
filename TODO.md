# TODO

Work that is agreed but not done yet. Slices and open format decisions are in
SPECIFICATION.md (sections 7 and 8.6).

## Command line

The first set (`init`, `info`, `ls`, `tree`, `stat`, `cat`, `cp` with
`host:` addressing, `mv`, `mkdir`, `rmdir`, `rm`, `sign`, `verify`, and for
field encryption `keys`, `rekey`, `seal`, `--seal` and the unlock options,
and for maintenance `check`, `repair`, `compact`, `clean-copy` and `backup`)
is in `cli/`. The next sets,
each with `--json`, tests that run the binary, and a row in `cli/README.md`:

- **History:** `log` (versions of a file as a tree), `show` (one version),
  `diff` (two versions of a text file), `revert`, `checkout` (set the head).
- **Trash:** list, `restore` (also under a new name), `purge`, `empty`; the
  same for single versions.
- **Metadata:** `prop` (node and container properties), `describe` (title,
  purpose and description of a node), `tables` (the register of extension
  tables).
- **Search:** `search` over names, properties and text content.
- **Exchange:** `export`, `import` (folders, ZIP, SQLite Archives), `merge`.
- **`mcp`:** a Model Context Protocol server over stdio on the same commands.
- **Other location prefixes**, e.g. ssh to other machines
  (`server:PATH`); the syntax `^[A-Za-z][A-Za-z0-9+.-]*:` is reserved for
  them. With them, `mv` between locations.

## Server (amqhorad)

S3 (buckets, objects, listings, ranges, conditions, copies, multipart,
versioning, presigned URLs, DeleteObjects), WebDAV with locks, SQL over
Hrana with a guard, accounts with rights per bucket, and encrypted buckets
are in `amqhorad/`. Next:

- **Sealed spool files:** multipart parts and WebDAV uploads wait in
  `<data>/.amqhorad/` in plain text until they are complete, also for an
  encrypted bucket.
- **Paging** of ListObjectVersions and ListMultipartUploads (all in one
  page today), and a delimiter for ListObjectVersions.
- **S3 user metadata** (`x-amz-meta-*`) and other headers (`Content-Disposition`,
  `Cache-Control`) per version, in the server's own table.
- **A MOVE or COPY onto an existing file as a new version of it**, instead
  of moving the old file to the trash (`dav-server` deletes the destination
  first).
- **Locks that survive a restart** and that S3 writes respect.
- **TLS**, or a documented setup behind a reverse proxy.
- **Hrana over WebSocket**, `describe` and cursors; some libSQL clients
  prefer WebSocket when the URL starts with `libsql://`.
- **Speed** (`amqhorad/bench/README.md`, "What is left"): one queue that
  S3 writes share with SQL; group commit for SQL in explicit transactions.

## Search index

- A file can hold a `cache_search` that SQLite cannot drop (an unknown
  module, or a damaged `_config` shadow table). Search then fails every time.
  Decide what search does then (for example `CORRUPT` with a hint to run
  `repair`, which removes it by writing `sqlite_schema` directly) and add a
  test in all four implementations.

## Other

- **Rust-only API:** `ContentReader::next_chunk` and `take_check`,
  `write_from_with` and `create_file_from_with` (app rows in the version's
  transaction), `OpenOptions::full_sync`, and group commit of writes at the
  same time are in the Rust library only. Decide which the other three
  get; group commit and `full_sync` matter wherever several threads write
  or a power failure must not lose a commit on macOS.
- **Statements recompiled on every call in Go and Kotlin:** SQLite
  recompiles cached statements for every new value bound once they were
  recompiled for any reason, under its global memory mutex, so reads get
  slower with more connections. Rust and Dart turn on
  `SQLITE_DBCONFIG_ENABLE_QPSG` (reads 1.5–39× in the Rust library);
  modernc and sqlite-jdbc offer no call for it.
- **R6 on close switches back a fresh WAL switch:** a container that
  closes after another connection put the file in WAL mode, but before
  that connection used it, switches the file back to DELETE; the open
  connections then work with the rollback journal.
- Proofs still missing (see `spec/README.md`): version strings (valid, at
  most 255 bytes, descending from the parent's), unique blob hashes, a
  signature's payload, a version sealed exactly when its blob is.
- Dart hashes with CommonCrypto on macOS and iOS and with `libcrypto` 1.1
  where 3.x is missing; neither path has run yet (the tests ran on Linux with
  OpenSSL 3), so run `test/internals_test.dart` on a Mac and on a system with
  OpenSSL 1.1. On Windows it hashes with CNG (`BCryptCreateHash` in
  bcrypt.dll), which is untested: run the same test on Windows.
- Folder export renames the finished folder without replacing anything
  (`renameat2` with `RENAME_NOREPLACE` on Linux, `renamex_np` with
  `RENAME_EXCL` on macOS) in Dart, Go and Rust. Kotlin has no such call
  without native code (JDK 21's `Files.move` runs `lstat`, then plain
  `rename`, on Linux and macOS): it claims the target with an empty folder,
  checks its file key again and renames over it, so someone who deletes the
  claim and makes a new empty folder between that check and the rename still
  has theirs replaced. Closing it needs `renameat2` through FFM (Java 22+,
  `--enable-native-access`) or JNI. Other platforms
  check first and then rename.
- Folder import opens each listed file without following a link and checks
  that it is the file listed (device and inode). Dart, Go and Rust open
  every folder on the way with `openat` and check it on Linux and macOS, and
  only the last part elsewhere.
  Kotlin reads the file key from the path just after opening, so a swap and
  swap back in that instant is not caught: JDK 21 has no public `fstat` of
  an open file, nor its descriptor number for `/proc/self/fd/N` or
  `/dev/fd/N` (`SecureDirectoryStream` stats only the folder itself).

## Opening untrusted files

`open` checks the schema against the canonical DDL (unknown triggers and views
are refused) and runs `PRAGMA quick_check`. Rust and Go also apply
`SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()` values (rule R10, README
section 5). Two gaps remain:

- **Dart** sets `SQLITE_DBCONFIG_DEFENSIVE`, but the limits only with a
  SQLite library that exports `sqlite3_limit`. The library package:sqlite3
  downloads by default does not; the system's does
  (`hooks: user_defines: sqlite3: source: system`).
- **Kotlin lacks `SQLITE_DBCONFIG_DEFENSIVE`.** sqlite-jdbc (up to 3.55.0.0)
  has no call for it and no authorizer, and its native library exports only
  JNI entry points on every platform it ships for, so FFM cannot reach it
  either. It sets what SQLite recommends for untrusted files instead
  (`trusted_schema` off, `cell_size_check` on, `mmap_size` 0, `quick_check`).
  DEFENSIVE only disables statements that this library never runs and that
  neither callers nor the file can run on its connection (see `openSqlite`
  in `Open.kt`), so nothing it protects against is open today; it would be a
  second line of defence against a bug of the library. That needs our own
  JNI library or another SQLite binding.
