#!/bin/sh
# make coverage: runs the tests of each part with coverage and prints one
# table: each part's lines covered (statements for Go), then every source file
# below COVERAGE_MIN percent, worst first. Raw reports go to coverage/.
#
#   COVERAGE_MIN=90       the threshold for the list of files
#   COVERAGE_STRICT=1     fail when a file is below COVERAGE_MIN
#   COVERAGE_PARTS="..."  the parts to measure, from: go rust cli media-types amqhorad dart kotlin typescript elixir
#
# Each part counts only its own source files: cli's report leaves out
# impl/rust and media-types/, which it builds as path dependencies.
# A part whose tests fail is still summarised, from the tests that ran, and
# the other parts still run. Exit status: 1 if a part's tests or tools fail,
# or with COVERAGE_STRICT=1 if a file is below COVERAGE_MIN; otherwise 0.

set -u
cd "$(dirname "$0")/.."
root=$(pwd)
out=$root/coverage
min=${COVERAGE_MIN:-90}
parts=${COVERAGE_PARTS:-go rust cli media-types amqhorad dart kotlin typescript elixir}
mkdir -p "$out"

failed=""
reports=""

# llvm_cov checks for cargo-llvm-cov and LLVM's tools, which the Rust parts need
llvm_cov() {
  if ! cargo llvm-cov --version >/dev/null 2>&1; then
    echo "cargo-llvm-cov is missing. Install it with"
    echo "  cargo install cargo-llvm-cov --locked"
    echo "  rustup component add llvm-tools-preview"
    echo "(or run 'make setup')"
    return 1
  fi
  if command -v rustup >/dev/null 2>&1 && ! rustup component list --installed 2>/dev/null | grep -q '^llvm-tools'; then
    echo "LLVM's tools are missing. Install them with"
    echo "  rustup component add llvm-tools-preview"
    return 1
  fi
}

# rust NAME DIR: a crate's tests through cargo-llvm-cov, as LCOV. When a test
# fails, the report still covers the tests that ran.
rust() {
  llvm_cov || return 1
  (cd "$2" && cargo llvm-cov --no-fail-fast --lcov --output-path "$out/$1.lcov" ||
    { cargo llvm-cov report --lcov --output-path "$out/$1.lcov"; exit 1; })
}

# measure PART: runs the part's tests and writes its report; fails if a test
# or a tool fails. A report written despite failing tests is still summarised.
measure() {
  case $1 in
    go)
      (cd impl/go && go test -coverpkg=./... -coverprofile="$out/go.out" ./...)
      ;;
    rust)
      rust rust impl/rust
      ;;
    cli)
      rust cli cli
      ;;
    media-types)
      # builds into cli/target, as make cli-test does
      (export CARGO_TARGET_DIR="$root/cli/target" && rust media-types media-types)
      ;;
    amqhorad)
      rust amqhorad amqhorad
      ;;
    dart)
      rm -rf "$out/dart"
      (cd impl/dart &&
        dart test --reporter=failures-only --coverage="$out/dart"; tests=$?
        dart run coverage:format_coverage --lcov --in="$out/dart" --out="$out/dart.lcov" \
          --report-on=lib --package=. && exit $tests)
      ;;
    kotlin)
      # the report runs on its own, so that it is written when a test fails
      (cd impl/kotlin &&
        ./gradlew --no-daemon test; tests=$?
        ./gradlew --no-daemon jacocoTestReport -x test &&
          cp build/reports/jacoco/test/jacocoTestReport.xml "$out/kotlin.xml" && exit $tests)
      ;;
    typescript)
      # Node's own coverage (V8 blocks), which counts every line of a source
      # file, blank and comment lines too; its paths are relative to the package
      (cd impl/typescript &&
        node --test --experimental-test-coverage --test-coverage-include='src/**' \
          --test-reporter=dot --test-reporter-destination=stdout \
          --test-reporter=lcov --test-reporter-destination="$out/typescript.node.lcov" 'test/**/*.test.ts'; tests=$?
        sed "s|^SF:\([^/]\)|SF:$root/impl/typescript/\1|" "$out/typescript.node.lcov" >"$out/typescript.lcov" &&
          rm -f "$out/typescript.node.lcov" && exit $tests)
      ;;
    elixir)
      # Mix's cover; test/support/cover_lcov.ex also writes LCOV, with the
      # tests that ran when one fails
      (cd impl/elixir && mix deps.get >/dev/null && AMQHORA_LCOV="$out/elixir.lcov" mix test --cover)
      ;;
    *)
      echo "unknown part '$1' (from: go rust cli media-types amqhorad dart kotlin typescript elixir)"
      return 1
      ;;
  esac
}

# report PART: the summariser's argument for the part's report
report() {
  case $1 in
    go) echo "go:go:coverage/go.out:impl/go" ;;
    rust) echo "rust:lcov:coverage/rust.lcov:impl/rust/src" ;;
    cli) echo "cli:lcov:coverage/cli.lcov:cli/src" ;;
    media-types) echo "media-types:lcov:coverage/media-types.lcov:media-types/src" ;;
    amqhorad) echo "amqhorad:lcov:coverage/amqhorad.lcov:amqhorad/src" ;;
    dart) echo "dart:lcov:coverage/dart.lcov:impl/dart/lib" ;;
    kotlin) echo "kotlin:jacoco:coverage/kotlin.xml:impl/kotlin/src/main/kotlin" ;;
    typescript) echo "typescript:lcov:coverage/typescript.lcov:impl/typescript/src" ;;
    elixir) echo "elixir:lcov:coverage/elixir.lcov:impl/elixir/lib" ;;
  esac
}

for part in $parts; do
  echo "== coverage: $part"
  rm -f "$out/$part.out" "$out/$part.lcov" "$out/$part.xml"
  measure "$part" || failed="$failed $part"
  r=$(report "$part")
  file=${r#*:*:}
  [ -n "$r" ] && [ -f "$root/${file%%:*}" ] && reports="$reports $r"
done

status=0
if [ -n "$reports" ]; then
  strict=""
  [ "${COVERAGE_STRICT:-}" = 1 ] && strict=-strict
  # shellcheck disable=SC2086 # the reports are words
  (cd scripts/coverage-summary && go run . -repo "$root" -min "$min" -failed "$failed" $strict $reports) || status=1
fi
if [ -n "$failed" ]; then
  echo
  echo "failed:$failed (their tests or tools failed; see above)"
  status=1
fi
exit $status
