# TODO

Work that is agreed but not done yet. Slices and open format decisions are in
SPECIFICATION.md (sections 7 and 8.6).

## Command line

The first set (`init`, `info`, `ls`, `tree`, `stat`, `cat`, `cp` with
`host:` addressing, `mv`, `mkdir`, `rmdir`, `rm`, `sign`, `verify`, and for
field encryption `keys`, `rekey`, `seal`, `--seal` and the unlock options,
for history `log`, `show`, `diff`, `revert` and `checkout`, `trash` with
`restore`, `purge` and `empty`, for metadata `prop`, `describe` and
`tables`, `search`, for exchange `export`, `import` and `merge`, for
maintenance `check`, `repair`, `compact`, `clean-copy` and `backup`, and
`mcp` for LLM agents), with `host:` and `ssh:` locations and `mv` between
them and the container, is in `cli/`.

## Server (amqhorad)

S3 (buckets, objects, listings, ranges, conditions, copies, multipart,
versioning, presigned URLs, DeleteObjects), WebDAV with locks, SQL over
Hrana with a guard, accounts with rights per bucket, and encrypted buckets
are in `amqhorad/`. Next:

- **Speed** (`amqhorad/bench/README.md`, "What is left"): one queue that
  S3 writes share with SQL. SQL writers hand their turn on to each other
  in the bucket's queue, while the library's group commit of S3 writes
  meets them only in SQLite's busy handler, so with 4 clients each uploads
  reach half of MinIO's rate. The likely shape: an option of the library
  that it calls when its group transaction begins (`BEGIN IMMEDIATE`) and
  after it commits, which amqhorad points at the queue. It is new library
  API, so all seven libraries; decide after a run of the mixed load on a
  machine that stays awake shows the split.
- **Cursors that read slowly:** SQL has limits (`amqhorad/README.md`,
  "Limits"), but a cursor whose client fetches at least every 30 s keeps
  its blocking thread and one of the bucket's SQL tasks without end; read
  cursors have no total lifetime. A cursor that reads one batch per fetch
  would end that, but rusqlite's rows borrow the statement and the
  connection, so it needs another design. Also run `make bench` again: the
  8 SQL tasks per bucket may cap group commit.
- **`locks.json`** (decide): shared locks are unlimited, and every LOCK
  rewrites and fsyncs the whole file while holding a mutex in async code.
  Suggested: at most 16 shared locks per path, 1,000 per account, 10,000 in
  all (507 beyond); a snapshot under the mutex, written by one task outside
  it, so that many LOCKs share one fsync; temporary file, rename, fsync of
  the folder.

## Sealed values in extension tables

- Decide whether the transaction callback of a write needs `seal_value`, too
  (SPECIFICATION 2.11): it must not call the container, so its rows can't be
  sealed safely there.

## Search index

- A file can hold a `cache_search` that SQLite cannot drop (an unknown
  module, or a damaged `_config` shadow table). Search then fails every time.
  Decide what search does then (for example `CORRUPT` with a hint to run
  `repair`, which removes it by writing `sqlite_schema` directly) and add a
  test in all seven implementations.

## Blood (experimental)

- Its tests have run on Linux only, and CI's macOS runs are off (see
  "Other"), so a Mac build is untested until someone runs `make check` on
  a Mac. Drop "experimental" once Blood leaves pre-alpha.
- Hide the internals: Blood's package visibility cannot keep a function
  public to the conformance runner but not to apps, so `Container.begin`,
  `apply_write`, `Db` and the like are public.
- Merge is about 1.3 times slower than Rust's: computing the result and
  loading both copies cost more than in Rust, the SQL does not. The other
  workloads are on par or faster.

## Other

- **macOS in CI:** the macOS runs of `.github/workflows/check.yml` are off,
  because they failed for lack of runner capacity. Add `macos-latest` to
  the matrix again once GitHub's macOS runners are reliable; until then,
  run `make check` on a Mac before a release.
- **Statements recompiled on every call in Go and Kotlin:** SQLite
  recompiles cached statements for every new value bound once they were
  recompiled for any reason, under its global memory mutex, so reads get
  slower with more connections. Rust and Dart turn on
  `SQLITE_DBCONFIG_ENABLE_QPSG` (reads 1.5–39× in the Rust library);
  modernc and sqlite-jdbc offer no call for it.
- **Proofs that rest on hashes** (`spec/README.md`): unique blob hashes, a
  signature's payload after `rekey`, and a version sealed exactly when its
  blob is are checked after every generated step, not proven. Each holds
  only while content hashes and keyed MACs do not collide, which no proof
  can show of SHA-256 itself: a function from unbounded input to 32 bytes
  is never injective, so assuming it would prove anything. A proof needs a
  narrower assumption, that the values one run hashes do not collide,
  carried through `Reachable`.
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
are refused) and runs `PRAGMA quick_check`. Rust, Go, TypeScript and Elixir
also apply `SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()` values (rule
R10, README section 5). Two gaps remain, and one workaround:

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
- **Elixir sets them through a C extension of its own**
  (`impl/elixir/c_src/amqhora_sqlite.c`; why: `impl/elixir/README.md`, "Why
  this library has C code"), because exqlite has no call for
  `sqlite3_db_config` or `sqlite3_limit`. Propose both to exqlite; once a
  release has them, the extension goes. Before the first release on Hex,
  ship the extension and the Argon2id NIF as precompiled binaries
  (`cc_precompiler`, as exqlite does), so users need no C compiler.
