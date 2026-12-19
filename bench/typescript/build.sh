#!/bin/sh
# Prepares the TypeScript benchmark program (protocol: ../README.md): Node runs bench.ts and the library's sources in
# ../../impl/typescript/src as they are, with their types stripped, so there is nothing to compile. out/bench is a
# wrapper that runs it with the Node it was prepared with; the library needs Node 26 or later.
set -eu
cd "$(dirname "$0")"
command -v node >/dev/null 2>&1 || { echo "node is missing" >&2; exit 3; }
major=$(node -p 'process.versions.node.split(".")[0]')
[ "$major" -ge 26 ] || { echo "node $major is too old: the library needs 26 or later" >&2; exit 3; }
node=$(command -v node)
here=$(pwd)
rm -rf out
mkdir -p out
cat > out/bench <<SH
#!/bin/sh
# The TypeScript benchmark program, prepared by ../build.sh.
exec '$node' --disable-warning=ExperimentalWarning '$here/bench.ts' "\$@"
SH
chmod +x out/bench
echo "Node.js $(node --version)" > out/version.txt
