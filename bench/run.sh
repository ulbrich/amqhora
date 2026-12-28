#!/usr/bin/env bash
# Runs the Amqhora benchmark on every implementation; see README.md.
#
#   bench/run.sh [--build-only] [workload ...]
#
# Environment:
#   BENCH_SCALE  scale factor of the workloads' sizes (default 1)
#   BENCH_RUNS   runs per workload and language (default 5)
#   BENCH_LANGS  languages (default "dart go rust kotlin elixir typescript blood"; missing ones are skipped)
#   BENCH_DIR    folder for the containers of each run (default: a new temporary folder)
#   BENCH_OUT    folder for results.md and results.json (default: this folder)
#   BENCH_KEEP   1: keep the containers and dumps afterwards
#   BENCH_WARM   repetitions in one process of the warmed-up Kotlin figure (default 5; 0 or 1: none)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
all_workloads="tree small-writes history large reads encryption unlock seal signatures exchange merge open check"
scale=${BENCH_SCALE:-1}
runs=${BENCH_RUNS:-5}
out=${BENCH_OUT:-$here}

build_only=0
workloads=()
for arg in "$@"; do
  case $arg in
    --build-only) build_only=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)
      case " $all_workloads " in
        *" $arg "*) workloads+=("$arg") ;;
        *) echo "unknown workload '$arg'; known: $all_workloads" >&2; exit 2 ;;
      esac ;;
  esac
done
[ ${#workloads[@]} -gt 0 ] || read -r -a workloads <<< "$all_workloads"

# Build every language; exit code 3 of a build script means "not available".
langs=()
for lang in ${BENCH_LANGS:-dart go rust kotlin elixir typescript blood}; do
  script="$here/$lang/build.sh"
  if [ ! -x "$script" ]; then
    echo "== $lang: no $script, skipped" >&2
    continue
  fi
  echo "== building $lang" >&2
  set +e
  "$script"
  status=$?
  set -e
  case $status in
    0) langs+=("$lang") ;;
    3) echo "== $lang: not available, skipped" >&2 ;;
    *) echo "== $lang: build failed ($status)" >&2; exit 1 ;;
  esac
done
[ ${#langs[@]} -gt 0 ] || { echo "no language to run" >&2; exit 1; }
# Kotlin also runs as "kotlin-warm": the workload repeated in one JVM, the last repetition reported.
warm=${BENCH_WARM:-5}
case " ${langs[*]} " in
  # one repetition warms nothing up, and is the plain kotlin figure
  *" kotlin "*) [ "$warm" -gt 1 ] && langs+=("kotlin-warm") ;;
esac
[ $build_only = 1 ] && exit 0

if [ -n "${BENCH_DIR:-}" ]; then
  mkdir -p "$BENCH_DIR"
  work=$(mktemp -d "$BENCH_DIR/amqhora-bench.XXXXXX")
else
  work=$(mktemp -d "${TMPDIR:-/tmp}/amqhora-bench.XXXXXX")
fi
[ "${BENCH_KEEP:-0}" = 1 ] || trap 'rm -rf "$work"' EXIT
raw="$work/raw.jsonl"
: > "$raw"
echo "== scale $scale, $runs runs, languages: ${langs[*]}; containers in $work" >&2

for w in "${workloads[@]}"; do
  for ((run = 1; run <= runs; run++)); do
    # the languages take turns, so that a slow phase of the machine hits all of them
    for lang in "${langs[@]}"; do
      dir="$work/$w-$lang-$run"
      mkdir -p "$dir"
      # the first run also writes the dumps that are compared across languages
      if [ $run = 1 ]; then
        dump="$work/$w-$lang.dump.json"
        set -- -scale "$scale" -dump "$dump" "$w" "$dir"
      else
        dump=
        set -- -scale "$scale" "$w" "$dir"
      fi
      if [ "$lang" = kotlin-warm ]; then
        set -- -repeat "$warm" "$@"
        program="$here/kotlin/out/bench"
      else
        program="$here/$lang/out/bench"
      fi
      if ! "$program" "$@" > "$work/out.json"; then
        echo "== $lang $w run $run failed" >&2
        exit 1
      fi
      python3 "$here/report.py" record "$raw" "$lang" "$w" "$run" "$work/out.json" ${dump:+"$dump"}
      rm -rf "$dir"
    done
    if [ $run = 1 ] && ! python3 "$here/report.py" verify "$raw" "$w"; then
      echo "== $w: the languages disagree; dumps kept in $work" >&2
      trap - EXIT
      exit 1
    fi
    printf '.' >&2
  done
  python3 "$here/report.py" verify "$raw" "$w" || { trap - EXIT; echo "== dumps kept in $work" >&2; exit 1; }
  echo " $w" >&2
done

mkdir -p "$out"
python3 "$here/report.py" write "$raw" "$out"
echo "== wrote $out/results.md and $out/results.json" >&2
