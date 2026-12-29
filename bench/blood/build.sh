#!/bin/sh
# Builds the Blood benchmark program with --release into out/bench (protocol: ../README.md). Its source is in
# ../../impl/blood/bench, a member of the library's Blood workspace, which a path dependency must be. Needs the Blood
# toolchain (`blood`, from https://blood-lang.org/install.sh) and Clang 16 or later, which Blood compiles through;
# BLOOD_CC names another Clang.
set -eu
cd "$(dirname "$0")"
PATH="$PATH:$HOME/.blood/bin"
command -v blood >/dev/null 2>&1 || { echo "blood is missing" >&2; exit 3; }
cc="${BLOOD_CC:-clang}"
major=$("$cc" --version 2>/dev/null | sed -n 's/.*clang version \([0-9][0-9]*\).*/\1/p' | head -1)
[ "${major:-0}" -ge 16 ] || { echo "Clang 16 or later is missing ($cc); BLOOD_CC names another" >&2; exit 3; }
if [ ! -d ../../impl/blood/vendor/sqlite ]; then
  for tool in curl unzip; do command -v $tool >/dev/null 2>&1 || { echo "$tool is missing, needed to fetch SQLite" >&2; exit 3; }; done
fi
../../impl/blood/fetch-sqlite.sh
mkdir -p out
out="$(pwd)/out"
(cd ../../impl/blood/bench && blood build bench.main --release -o "$out/bench")
echo "Blood $(blood --version 2>&1 | head -1)" > out/version.txt
