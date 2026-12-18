#!/bin/sh
# Guards against a silent format break. Opening a file compares its schema
# with the canonical one (rule R9), comments and white space aside, so any
# other change to schema/amqhora-1.sql makes every older file unreadable
# (NOT_A_CONTAINER). Such a change needs a new format version.
#
# schema/format.lock records the format version and the SHA-256 of the
# normalised schema: `--` comments dropped, every run of white space turned
# into one space, leading and trailing space dropped (as normalize_sql in
# impl/rust/src/schema.rs does).
#
#   scripts/schema-lock.sh          record the current version and hash
#   scripts/schema-lock.sh --check  fail if the schema changed but the version did not
set -eu
cd "$(dirname "$0")/.."
schema=schema/amqhora-1.sql
lock=schema/format.lock

# The normalised schema, as bytes. LC_ALL=C: awk and tr work on bytes, as the
# libraries compare bytes.
normalised() {
  LC_ALL=C awk '{ sub(/--.*/, ""); printf "%s\n", $0 }' "$schema" |
    LC_ALL=C tr ' \t\n\f\r' '     ' |
    LC_ALL=C sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//' | LC_ALL=C tr -d '\n'
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 | cut -d' ' -f1
  fi
}

# The format version each library writes into meta.format_version and
# meta.min_reader_version. All four must agree.
version_of() { # file sed-expression
  v=$(sed -n "$2" "$1")
  [ -n "$v" ] || { echo "schema-lock: no format version found in $1" >&2; exit 1; }
  printf '%s\n' "$v"
}
dart=$(version_of impl/dart/lib/src/container.dart "s/^const formatVersion = '\([^']*\)';.*/\1/p")
go=$(version_of impl/go/container.go 's/^const FormatVersion = "\([^"]*\)".*/\1/p')
rust=$(version_of impl/rust/src/container.rs 's/^pub const FORMAT_VERSION: &str = "\([^"]*\)";.*/\1/p')
kotlin=$(version_of impl/kotlin/src/main/kotlin/org/amqhora/Amqhora.kt 's/^public const val FORMAT_VERSION: String = "\([^"]*\)".*/\1/p')
if [ "$dart" != "$go" ] || [ "$go" != "$rust" ] || [ "$rust" != "$kotlin" ]; then
  echo "schema-lock: the libraries disagree on the format version:" >&2
  echo "  Dart $dart, Go $go, Rust $rust, Kotlin $kotlin" >&2
  exit 1
fi
version=$go

# The unnormalised hash would also change on comment and white-space edits.
hash=$(normalised | sha256)

field() { [ -f "$lock" ] && sed -n "s/^$1 //p" "$lock" || true; }
locked_version=$(field format_version)
locked_hash=$(field schema_sha256)

how_to_bump="If the change is meant, it breaks every existing file: bump the format version
(meta.format_version and meta.min_reader_version, which the libraries set from
one constant) in all four libraries:
  impl/dart/lib/src/container.dart         formatVersion
  impl/go/container.go                     FormatVersion
  impl/rust/src/container.rs               FORMAT_VERSION
  impl/kotlin/src/main/kotlin/org/amqhora/Amqhora.kt  FORMAT_VERSION
and the examples in SPECIFICATION.md (2, meta), then run 'make schema-lock'.
Consider PRAGMA user_version as well. If the change is not meant, undo it."

write_lock() {
  {
    echo "# The format version and the SHA-256 of the normalised schema/amqhora-1.sql"
    echo "# (comments dropped, white space collapsed). Written by 'make schema-lock',"
    echo "# checked by 'make schema-check': a schema change that is more than comments"
    echo "# and white space needs a new format version (rule R9)."
    echo "format_version $version"
    echo "schema_sha256 $hash"
  } > "$lock"
  echo "recorded format_version $version, schema_sha256 $hash in $lock"
}

if [ "${1:-}" = "--check" ]; then
  if [ -z "$locked_hash" ] || [ -z "$locked_version" ]; then
    echo "$lock is missing or incomplete (run 'make schema-lock')" >&2
    exit 1
  fi
  [ "$hash" = "$locked_hash" ] && [ "$version" = "$locked_version" ] && exit 0
  if [ "$hash" != "$locked_hash" ] && [ "$version" = "$locked_version" ]; then
    echo "$schema changed beyond comments and white space, but the format version" >&2
    echo "is still $version (recorded in $lock)." >&2
    echo "$how_to_bump" >&2
    exit 1
  fi
  echo "$lock is out of date: it records format_version $locked_version, the libraries" >&2
  echo "say $version (run 'make schema-lock')" >&2
  exit 1
fi

if [ -n "$locked_hash" ] && [ "$hash" != "$locked_hash" ] && [ "$version" = "$locked_version" ]; then
  echo "schema-lock: $schema changed beyond comments and white space, but the format" >&2
  echo "version is still $version. Refusing to record the new hash." >&2
  echo "$how_to_bump" >&2
  exit 1
fi
write_lock
