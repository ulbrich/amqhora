#!/bin/sh
# Runs the conformance tests of every implementation with
# AMQHORA_RAW_DUMP_DIR set and compares their canonical raw dumps byte by
# byte: every row of every table after each case of tree, content, history,
# previews, signatures, encryption, copy, exchange, metadata and values, and of
# the copy merged into after each case of merge, in both directions; salts,
# nonces, ciphertexts and wrapped keys included (conformance/README.md, "Raw
# dump"). open is left out: opening and its later steps draw nothing.
#
# The Lean model has no XChaCha20 or Argon2id, so it cannot give the expected
# bytes; and no implementation is the reference. All seven must agree.
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Dart"
(cd impl/dart && AMQHORA_RAW_DUMP_DIR="$tmp/dart" dart test test/conformance_test.dart --reporter=failures-only)
echo "Go"
(cd impl/go && AMQHORA_RAW_DUMP_DIR="$tmp/go" go test -count=1 -run '^TestConformance' .)
echo "Rust"
(cd impl/rust && AMQHORA_RAW_DUMP_DIR="$tmp/rust" cargo test --quiet --test conformance)
echo "Kotlin"
(cd impl/kotlin && AMQHORA_RAW_DUMP_DIR="$tmp/kotlin" ./gradlew --no-daemon --quiet test --rerun \
  --tests 'org.amqhora.ConformanceTest')
echo "TypeScript"
(cd impl/typescript && AMQHORA_RAW_DUMP_DIR="$tmp/typescript" npm test --silent)
echo "Elixir"
(cd impl/elixir && AMQHORA_RAW_DUMP_DIR="$tmp/elixir" mix test test/conformance_test.exs)
echo "Blood"
(cd impl/blood && AMQHORA_RAW_DUMP_DIR="$tmp/blood" "${BLOOD:-blood}" test -k conformance)

count=$(ls "$tmp/go" 2>/dev/null | wc -l | tr -d ' ')
[ "$count" -gt 0 ] || { echo "no raw dumps were written"; exit 1; }
status=0
for lang in dart rust kotlin typescript elixir blood; do
  if ! diff -r "$tmp/go" "$tmp/$lang" > "$tmp/$lang.diff"; then
    echo "the raw dumps of go and $lang differ:"
    head -40 "$tmp/$lang.diff"
    status=1
  fi
done
[ "$status" -eq 0 ] && echo "$count raw dumps are the same in Dart, Go, Rust, Kotlin, TypeScript, Elixir and Blood"
cd "$root"
exit "$status"
