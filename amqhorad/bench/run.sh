#!/usr/bin/env bash
# Load test: amqhorad against sqld (the Turso/libSQL server) for SQL over
# Hrana, and against MinIO for S3. Every server runs in Docker with the same
# limits; the generator runs on the host. Prints one JSON line per case.
#
#   amqhorad/bench/run.sh [sql|s3|mixed|all] > results.jsonl   # first benchmark
#   amqhorad/bench/run.sh fair > results-fair.jsonl            # second benchmark
#
# The first benchmark opens a new Hrana stream for every SQL request, the way
# HTTP clients send single statements. The second keeps one stream per worker
# open, which spares sqld the cost of a new connection per request. Both
# start with the time of one disk sync in a container, which bounds how fast
# a commit can be: results from disks with very different sync times don't
# compare.
#
# Needs Docker, a release build of amqhorad (cargo build --release in
# amqhorad/) and of the generator (cargo build --release in amqhorad/bench/).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
server=$here/../target/release/amqhorad
gen=$here/target/release/amqhorad-bench
secs=${SECS:-10}
limits=(--cpus 4 --memory 4g)
key=bench
secret=benchsecret
what=${1:-all}

SQLD_IMAGE=${SQLD_IMAGE:-ghcr.io/tursodatabase/libsql-server:latest}
MINIO_IMAGE=${MINIO_IMAGE:-cgr.dev/chainguard/minio:latest}
BASE_IMAGE=${BASE_IMAGE:-debian:trixie-slim}

# -v: each start begins with empty volumes
stop() { docker rm -fv bench-sqld bench-minio bench-amqhorad >/dev/null 2>&1 || true; }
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

start_amqhorad() { # extra flags
  stop
  docker run -d --name bench-amqhorad "${limits[@]}" -p 127.0.0.1:19000:9000 \
    -v "$server":/usr/local/bin/amqhorad:ro "$BASE_IMAGE" \
    amqhorad --data /data --listen 0.0.0.0:9000 --access-key $key --secret-key $secret --sql "$@" >/dev/null
  wait_for http://127.0.0.1:19000/sql/box/v2
  # the SQL tables live in the bucket's container
  "$gen" s3 --endpoint http://127.0.0.1:19000 --key $key --secret $secret --bucket box --mode setup --size 1 >/dev/null
}

sql_cases() { # label url [token]; CLIENT=--reuse for one stream per worker
  local label=$1 url=$2 token=() client=()
  [ $# -gt 2 ] && token=(--token "$3")
  [ -n "${CLIENT:-}" ] && client=("$CLIENT")
  "$gen" sql --url "$url" "${token[@]}" --mode setup >/dev/null
  for mode in insert select txn; do
    for conc in 1 16 64; do
      "$gen" sql --url "$url" "${token[@]}" "${client[@]}" --mode $mode --conc $conc --secs "$secs" --label "$label"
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

# one disk sync, on the same storage the servers' /data uses
docker run --rm "${limits[@]}" -v "$gen":/usr/local/bin/gen:ro "$BASE_IMAGE" gen fsync --dir /tmp --label docker

if [[ $what == sql || $what == all ]]; then
  start_sqld
  sql_cases sqld http://127.0.0.1:18080
  start_amqhorad
  sql_cases amqhorad-wal http://127.0.0.1:19000/sql/box $secret
  start_amqhorad --no-wal
  sql_cases amqhorad-delete http://127.0.0.1:19000/sql/box $secret
fi

if [[ $what == fair ]]; then
  export CLIENT=--reuse
  start_sqld
  sql_cases sqld http://127.0.0.1:18080
  start_amqhorad
  sql_cases amqhorad-wal http://127.0.0.1:19000/sql/box $secret
  start_amqhorad --no-wal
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
    for flags in "" --no-wal; do
      label=amqhorad-wal
      [ -n "$flags" ] && label=amqhorad-delete
      start_amqhorad $flags
      "$gen" sql --url http://127.0.0.1:19000/sql/box --token $secret --mode setup >/dev/null
      "$gen" mixed --url http://127.0.0.1:19000/sql/box --token $secret --endpoint http://127.0.0.1:19000 \
        --key $key --secret $secret --bucket box --conc $conc --secs "$msecs" --label $label
    done
  done
fi
