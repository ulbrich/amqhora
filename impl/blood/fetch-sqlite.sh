#!/bin/sh
# Fetches the SQLite amalgamation that package.blood compiles into vendor/sqlite: SQLite 3.54.1, the same
# version as Rust's rusqlite bundles, from sqlite.org, checked against fixed SHA-256 hashes. Does nothing when
# vendor/sqlite already holds those files.
set -eu
cd "$(dirname "$0")"
url=https://sqlite.org/2026/sqlite-amalgamation-3540100.zip
zip_sha=0a9c8e34352dad46006aa82836d5383bff9dc6bc9ce5a60553c05aa30e6ad1f9
c_sha=0c657666d819f261cc4007526ad57e1669de9949df7a8ea847aa284a2bf0ee52
h_sha=d6c84557261893439b341d2e6c35187ae3ea24fbfd843ad94616f72d89242b8c

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

if [ -f vendor/sqlite/sqlite3.c ] && [ -f vendor/sqlite/sqlite3.h ] &&
  [ "$(sha vendor/sqlite/sqlite3.c)" = $c_sha ] && [ "$(sha vendor/sqlite/sqlite3.h)" = $h_sha ]; then
  exit 0
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "fetching $url" >&2
curl -fsSL -o "$tmp/sqlite.zip" "$url"
[ "$(sha "$tmp/sqlite.zip")" = $zip_sha ] || { echo "the SQLite download has the wrong SHA-256" >&2; exit 1; }
unzip -q -o "$tmp/sqlite.zip" -d "$tmp"
mkdir -p vendor/sqlite
cp "$tmp/sqlite-amalgamation-3540100/sqlite3.c" "$tmp/sqlite-amalgamation-3540100/sqlite3.h" vendor/sqlite/
[ "$(sha vendor/sqlite/sqlite3.c)" = $c_sha ] && [ "$(sha vendor/sqlite/sqlite3.h)" = $h_sha ] ||
  { echo "the unpacked SQLite files have the wrong SHA-256" >&2; exit 1; }
