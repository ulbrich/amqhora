# TODO

Work that is agreed but not done yet. Slices and open format decisions are in
the README (sections 7 and 8.6).

## Other

- Proofs still missing (see `spec/README.md`): version strings (valid, at
  most 255 bytes, descending from the parent's), unique blob hashes, a
  signature's payload, a version sealed exactly when its blob is.
- CMS long-term validation (README 2.10, 📐): archive timestamps (CAdES-LT,
  -LTA), with certificates and revocation data stored, so that a signature
  stays valid after its TSA's certificate expires. Today the TSA's path is
  validated at the caller's time.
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
  check first and then rename, as before.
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
