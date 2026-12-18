#!/usr/bin/env bash
# Load test: amqhorad against sqld (the Turso/libSQL server) for SQL over
# Hrana, and against MinIO for S3. Every server runs in Docker with the same
# limits; the generator runs on the host. Prints one JSON line per case.
#
#   amqhorad/bench/run.sh [sql|s3|mixed|all] > results.jsonl   # first benchmark
#   amqhorad/bench/run.sh fair > results-fair.jsonl            # second benchmark
#   amqhorad/bench/run.sh native > results-native.jsonl        # amqhorad on the host
#
# The first benchmark opens a new Hrana stream for every SQL request, the way
# HTTP clients send single statements. The second keeps one stream per worker
# open, which spares sqld the cost of a new connection per request. Both
# start with the time of one disk sync in a container, which bounds how fast
# a commit can be: results from disks with very different sync times don't
# compare.
#
# `native` runs amqhorad on the host instead, on the host's disk, with the
# cases of both benchmarks (SQL with streams kept open). In Docker, a sync
# reaches only the VM's disk cache; on the host, amqhorad syncs as it would
# in production (on macOS a full sync, full_sync in [containers]).
#
# Needs Docker and cargo. It builds amqhorad and the generator (release) for
# the host first; on a host other than Linux also for Linux, in a Rust
# container, into target/linux/, since the containers run them.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
what=${1:-all}
case $what in
  sql | s3 | mixed | all | fair | native) ;;
  *)
    echo "usage: $0 [sql|s3|mixed|all|fair|native]" >&2
    exit 2
    ;;
esac

(cd "$here/.." && cargo build --release --quiet)
(cd "$here" && cargo build --release --quiet)
gen=$here/target/release/amqhorad-bench
native=$here/../target/release/amqhorad
if [[ $(uname -s) == Linux ]]; then
  server=$native
  gen_linux=$gen
elif [[ $what != native ]]; then
  toolchain=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$repo/rust-toolchain.toml")
  for crate in amqhorad amqhorad/bench; do
    docker run --rm -v "$repo":/src -v amqhorad-bench-cargo:/usr/local/cargo/registry \
      -e CARGO_TARGET_DIR=/src/amqhorad/bench/target/linux -e RUSTUP_TOOLCHAIN="$toolchain" -w "/src/$crate" "rust:$toolchain-trixie" \
      cargo build --release --quiet
  done
  server=$here/target/linux/release/amqhorad
  gen_linux=$here/target/linux/release/amqhorad-bench
fi
native_pid=
native_data=
secs=${SECS:-10}
limits=(--cpus 4 --memory 4g)
key=bench
secret=benchsecret
# amqhorad's configuration for the runs without WAL
no_wal=$here/no-wal.toml

SQLD_IMAGE=${SQLD_IMAGE:-ghcr.io/tursodatabase/libsql-server:latest}
MINIO_IMAGE=${MINIO_IMAGE:-cgr.dev/chainguard/minio:latest}
BASE_IMAGE=${BASE_IMAGE:-debian:trixie-slim}

# -v: each start begins with empty volumes
stop() {
  docker rm -fv bench-sqld bench-minio bench-amqhorad >/dev/null 2>&1 || true
  if [ -n "$native_pid" ]; then
    kill "$native_pid" 2>/dev/null || true
    wait "$native_pid" 2>/dev/null || true
    rm -rf "$native_data"
    native_pid=
  fi
}
trap stop EXIT

wait_for() { # url
  for _ in $(seq 100); do
    curl -s -o /dev/null --max-time 1 "$1" && return 0
    sleep 0.2
  done
  echo "server at $1 did not start" >&2
  exit 1
}

start_sqld() {
  stop
  docker run -d --name bench-sqld "${limits[@]}" -p 127.0.0.1:18080:8080 "$SQLD_IMAGE" >/dev/null
  wait_for http://127.0.0.1:18080/health
}

start_minio() {
  stop
  docker run -d --name bench-minio "${limits[@]}" -p 127.0.0.1:19001:9000 \
    -e MINIO_ROOT_USER=$key -e MINIO_ROOT_PASSWORD=$secret "$MINIO_IMAGE" server /data >/dev/null
  wait_for http://127.0.0.1:19001/minio/health/live
}

start_amqhorad() { # [configuration file]
  stop
  local mount=() config=()
  if [ $# -gt 0 ]; then
    mount=(-v "$1":/amqhorad.toml:ro)
    config=(--config /amqhorad.toml)
  fi
  docker run -d --name bench-amqhorad "${limits[@]}" -p 127.0.0.1:19000:9000 \
    -e AMQHORAD_ACCESS_KEY=$key -e AMQHORAD_SECRET_KEY=$secret \
    -v "$server":/usr/local/bin/amqhorad:ro ${mount[@]+"${mount[@]}"} "$BASE_IMAGE" \
    amqhorad --data /data --listen 0.0.0.0:9000 --sql ${config[@]+"${config[@]}"} >/dev/null
  wait_for http://127.0.0.1:19000/sql/box/v2
  # the SQL tables live in the bucket's container
  "$gen" s3 --endpoint http://127.0.0.1:19000 --key $key --secret $secret --bucket box --mode setup --size 1 >/dev/null
}

start_native() { # [configuration file]
  stop
  native_data=$(mktemp -d)
  AMQHORAD_ACCESS_KEY=$key AMQHORAD_SECRET_KEY=$secret \
    "$native" --data "$native_data" --listen 127.0.0.1:19000 --sql ${1:+--config "$1"} >/dev/null 2>&1 &
  native_pid=$!
  wait_for http://127.0.0.1:19000/sql/box/v2
  "$gen" s3 --endpoint http://127.0.0.1:19000 --key $key --secret $secret --bucket box --mode setup --size 1 >/dev/null
}

sql_cases() { # label url [token]; CLIENT=--reuse for one stream per worker
  local label=$1 url=$2 token=() client=()
  [ $# -gt 2 ] && token=(--token "$3")
  [ -n "${CLIENT:-}" ] && client=("$CLIENT")
  "$gen" sql --url "$url" ${token[@]+"${token[@]}"} --mode setup >/dev/null
  for mode in insert select txn; do
    for conc in 1 16 64; do
      "$gen" sql --url "$url" ${token[@]+"${token[@]}"} ${client[@]+"${client[@]}"} --mode $mode --conc $conc --secs "$secs" --label "$label"
    done
  done
}

s3_cases() { # label endpoint start-command...
  local label=$1 ep=$2
  shift 2
  for size in 4096 1048576 33554432; do
    local objects=$((size >= 33554432 ? 16 : 100))
    for mode in put get; do
      for conc in 1 16; do
        # fresh servers for every case, so that the disk does not fill
        "$@"
        "$gen" s3 --endpoint "$ep" --key $key --secret $secret --bucket bench --size $size --objects $objects \
          --mode setup >/dev/null
        "$gen" s3 --endpoint "$ep" --key $key --secret $secret --bucket bench --size $size --objects $objects \
          --mode $mode --conc $conc --secs "$secs" --label "$label"
      done
    done
  done
  "$@"
  "$gen" s3 --endpoint "$ep" --key $key --secret $secret --bucket bench --size 4096 --mode setup >/dev/null
  for conc in 1 16; do
    "$gen" s3 --endpoint "$ep" --key $key --secret $secret --bucket bench --size 4096 --mode list \
      --conc $conc --secs "$secs" --label "$label"
  done
}

if [[ $what == native ]]; then
  # one disk sync on the host's temporary folder, as the generator does it
  # (on macOS a full sync, F_FULLFSYNC)
  sync_dir=$(mktemp -d)
  "$gen" fsync --dir "$sync_dir" --label host
  rm -rf "$sync_dir"
  start_native
  CLIENT=--reuse sql_cases amqhorad-native http://127.0.0.1:19000/sql/box $secret
  s3_cases amqhorad-native http://127.0.0.1:19000 start_native
  exit 0
fi

# one disk sync, on the same storage the servers' /data uses
docker run --rm "${limits[@]}" -v "$gen_linux":/usr/local/bin/gen:ro "$BASE_IMAGE" gen fsync --dir /tmp --label docker

if [[ $what == sql || $what == all ]]; then
  start_sqld
  sql_cases sqld http://127.0.0.1:18080
  start_amqhorad
  sql_cases amqhorad-wal http://127.0.0.1:19000/sql/box $secret
  start_amqhorad "$no_wal"
  sql_cases amqhorad-delete http://127.0.0.1:19000/sql/box $secret
fi

if [[ $what == fair ]]; then
  export CLIENT=--reuse
  start_sqld
  sql_cases sqld http://127.0.0.1:18080
  start_amqhorad
  sql_cases amqhorad-wal http://127.0.0.1:19000/sql/box $secret
  start_amqhorad "$no_wal"
  sql_cases amqhorad-delete http://127.0.0.1:19000/sql/box $secret
  unset CLIENT
fi

if [[ $what == s3 || $what == all ]]; then
  s3_cases minio http://127.0.0.1:19001 start_minio
  s3_cases amqhorad-wal http://127.0.0.1:19000 start_amqhorad
fi

if [[ $what == mixed || $what == all ]]; then
  # SQL inserts during 1 MiB uploads: two servers, against one file. Short,
  # since the uploads run for the whole time.
  msecs=${MIXED_SECS:-5}
  for conc in 1 4; do
    stop
    docker run -d --name bench-sqld "${limits[@]}" -p 127.0.0.1:18080:8080 "$SQLD_IMAGE" >/dev/null
    docker run -d --name bench-minio "${limits[@]}" -p 127.0.0.1:19001:9000 \
      -e MINIO_ROOT_USER=$key -e MINIO_ROOT_PASSWORD=$secret "$MINIO_IMAGE" server /data >/dev/null
    wait_for http://127.0.0.1:18080/health
    wait_for http://127.0.0.1:19001/minio/health/live
    "$gen" s3 --endpoint http://127.0.0.1:19001 --key $key --secret $secret --bucket box --mode setup --size 1 \
      --objects 1 >/dev/null
    "$gen" sql --url http://127.0.0.1:18080 --mode setup >/dev/null
    "$gen" mixed --url http://127.0.0.1:18080 --endpoint http://127.0.0.1:19001 --key $key --secret $secret \
      --bucket box --conc $conc --secs "$msecs" --label sqld+minio
    for config in "" "$no_wal"; do
      label=amqhorad-wal
      [ -n "$config" ] && label=amqhorad-delete
      start_amqhorad ${config:+"$config"}
      "$gen" sql --url http://127.0.0.1:19000/sql/box --token $secret --mode setup >/dev/null
      "$gen" mixed --url http://127.0.0.1:19000/sql/box --token $secret --endpoint http://127.0.0.1:19000 \
        --key $key --secret $secret --bucket box --conc $conc --secs "$msecs" --label $label
    done
  done
fi
