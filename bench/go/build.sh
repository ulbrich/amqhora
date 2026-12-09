#!/bin/sh
# Builds the Go benchmark program into out/bench (protocol: ../README.md).
set -eu
cd "$(dirname "$0")"
command -v go >/dev/null 2>&1 || { echo "go is missing" >&2; exit 3; }
mkdir -p out
go build -o out/bench .
go version > out/version.txt
