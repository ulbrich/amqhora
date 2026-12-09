#!/bin/sh
# Builds the Dart benchmark program ahead of time into out/bench (protocol:
# ../README.md). 'dart build cli' rather than 'dart compile exe': package
# sqlite3 has build hooks, which 'dart compile' does not support. The bundle
# holds the executable and the SQLite library it loads.
set -eu
cd "$(dirname "$0")"
command -v dart >/dev/null 2>&1 || { echo "dart is missing" >&2; exit 3; }
dart pub get >/dev/null
dart build cli --output out --verbosity warning
cat > out/bench <<'SH'
#!/bin/sh
exec "$(dirname "$0")/bundle/bin/bench" "$@"
SH
chmod +x out/bench
dart --version 2>&1 | head -1 > out/version.txt
