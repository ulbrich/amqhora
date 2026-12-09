#!/bin/sh
# Builds the Rust benchmark program with --release into out/bench (protocol: ../README.md).
set -eu
cd "$(dirname "$0")"
command -v cargo >/dev/null 2>&1 || { echo "cargo is missing" >&2; exit 3; }
cargo build --release --quiet
mkdir -p out
cp target/release/bench out/bench
rustc --version > out/version.txt
