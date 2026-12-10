# TODO

Work that is agreed but not done yet. Slices and open format decisions are in
the README (sections 7 and 8.6).

## Other

- Proofs still missing (see `spec/README.md`): version parents of the same
  file, version strings (unique per file, valid, descending from the
  parent's), blobs and chunks, media types, comments and authors, flags,
  depth, previews, signatures, encryption.
- CMS certificate parsing follows Go's `crypto/x509` rule by rule (the
  Dart, Rust and Kotlin ports copy it), so what counts as a valid
  certificate depends on Go's version and GODEBUG defaults (negative
  serials, URL parsing, ML-DSA keys). Write the accepted X.509 profile into
  README 2.10 so that it no longer depends on one toolchain. Until then,
  URI SANs, mailbox name constraints and P-224/P-521 point checks are only
  approximated outside Go; none affects keys in the CMS profile.
- Kotlin wraps an `IOException` from a CMS signer or timestamper in a
  `StorageException`, as everywhere in that library; the other languages
  pass the signer's error through unchanged.
- CMS long-term validation (README 2.10, 📐): archive timestamps (CAdES-LT,
  -LTA), with certificates and revocation data stored, so that a signature
  stays valid after its TSA's certificate expires. Today the TSA's path is
  validated at the caller's time.
- Streaming reads and writes are unit-tested only; the conformance runners
  read content back through them but no generated case reads a byte range.
- SQLite Archive import reads each entry's data whole: modernc exposes no
  incremental BLOB API (Dart's `package:sqlite3` does; Go needs a look).
- Dart `seal` checks a blob once per version that uses it, not once per
  blob; `children()` encodes names to UTF-8 in every sort comparison.
- Dart hashes with CommonCrypto on macOS and iOS and with `libcrypto` 1.1
  where 3.x is missing; neither path has run yet (the tests ran on Linux with
  OpenSSL 3), so run `test/internals_test.dart` on a Mac and on a system with
  OpenSSL 1.1. Windows still hashes with libsodium; `BCryptHash` would use
  the SHA instructions there.
- Dart inflates with the system's zlib through FFI, which reports a deflate
  stream that ends early or has data after its end. Without a system zlib
  (Windows by default) it falls back to `ZLibDecoder`, which reports neither.
  A reader stopped partway leaks about 70 KiB of zlib state.
- Exchange: `conformance/exchange.json` does not cover sealed import and
  export, folder import other than of an export, or the too-large-for-ZIP
  error; these are unit-tested. README 2.13 does not say what time a folder,
  or a file without content, gets on export; the cases do not compare it.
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
