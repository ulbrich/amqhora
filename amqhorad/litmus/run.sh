#!/bin/sh
# Runs the WebDAV test suite litmus against amqhorad and writes the result
# to results.txt next to this script; see "WebDAV conformance" in
# amqhorad/README.md.
#
#   amqhorad/litmus/run.sh
#
# Environment:
#   LITMUS       the litmus program (default: litmus on PATH)
#   LITMUS_OUT   where to write the result (default: results.txt here)
#
# The server runs on a free port of 127.0.0.1 with a new temporary data
# folder and one account; litmus tests the bucket "litmus" under /dav/.
# litmus's own trace goes to amqhorad/target/litmus/debug.log (with
# CARGO_TARGET_DIR set, to litmus/debug.log in that folder).
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
litmus=${LITMUS:-litmus}
out=${LITMUS_OUT:-$here/results.txt}

if ! command -v "$litmus" >/dev/null 2>&1; then
  cat >&2 <<EOF
litmus not found (set LITMUS to its path, or put it on PATH). To install it:
  Debian, Ubuntu:  apt install litmus   (stable releases ship an older litmus than results.txt)
  From source:     https://notroj.github.io/litmus/ (the tarball bundles neon; needs expat or libxml2)
                   ./configure --with-included-neon --without-ssl && make && make install
Homebrew has no formula for it.
EOF
  exit 3
fi
command -v curl >/dev/null 2>&1 || { echo "curl not found; it creates the bucket" >&2; exit 3; }

(cd "$root" && cargo build --locked --quiet)
target=${CARGO_TARGET_DIR:-$root/target}
server=$target/debug/amqhorad

tmp=$(mktemp -d "${TMPDIR:-/tmp}/amqhorad-litmus.XXXXXX")
pid=
cleanup() {
  if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

user=litmus
secret=litmus-secret
AMQHORAD_ACCESS_KEY=$user AMQHORAD_SECRET_KEY=$secret \
  "$server" --data "$tmp/data" --listen 127.0.0.1:0 >"$tmp/server.log" 2>&1 &
pid=$!

# Wait for "amqhorad listening on http://ADDRESS", at most 30 s.
address=
i=0
while [ $i -lt 300 ]; do
  address=$(sed -n 's|^amqhorad listening on http://||p' "$tmp/server.log")
  [ -n "$address" ] && break
  kill -0 "$pid" 2>/dev/null || { cat "$tmp/server.log" >&2; echo "amqhorad stopped before it listened" >&2; exit 1; }
  sleep 0.1
  i=$((i + 1))
done
[ -n "$address" ] || { cat "$tmp/server.log" >&2; echo "amqhorad did not listen within 30 s" >&2; exit 1; }

status=$(curl -s -o /dev/null -w '%{http_code}' -u "$user:$secret" -X MKCOL "http://$address/dav/litmus")
[ "$status" = 201 ] || { echo "MKCOL of the bucket answered $status, not 201" >&2; exit 1; }

version=$("$litmus" --version 2>/dev/null | head -n 1) || version=
[ -n "$version" ] || version="litmus (version unknown)"

# -k: run every group even when one fails; -n: no colours. litmus exits 1
# when a test fails, which is expected (see the README); the result file
# records which.
rc=0
(cd "$tmp" && "$litmus" -k -n "http://$address/dav/litmus/" "$user" "$secret") >"$tmp/raw.txt" 2>&1 || rc=$?

mkdir -p "$target/litmus"
cp "$tmp/debug.log" "$target/litmus/debug.log" 2>/dev/null || :

# litmus redraws each line with carriage returns; keep what is left on screen,
# and replace the address, which changes with every run.
{
  echo "# $version against amqhorad's WebDAV (/dav/BUCKET/); written by make amqhorad-litmus"
  awk '{ n = split($0, part, "\r"); line = ""
         for (j = n; j >= 1; j--) if (part[j] != "") { line = part[j]; break }
         print line }' "$tmp/raw.txt" |
    sed -e "s|$address|ADDRESS|g" -e 's/[[:space:]]*$//'
} >"$tmp/results.txt"

if [ $rc -ne 0 ] && ! grep -q '^<- summary' "$tmp/results.txt"; then
  cat "$tmp/raw.txt" >&2
  echo "litmus failed to run (exit $rc)" >&2
  exit 1
fi

if [ -f "$out" ] && cmp -s "$tmp/results.txt" "$out"; then
  changed="unchanged"
else
  changed="changed"
fi
cp "$tmp/results.txt" "$out"
grep '^<- summary' "$out"
echo "Wrote $out ($changed)."
