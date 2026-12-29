# Load test

Compares `amqhorad` with the servers an app would otherwise run next to each
other: sqld (the libSQL server behind Turso) for SQL over Hrana, and MinIO
for S3. One generator speaks the same protocol to both sides. The question
it answers: does one container file serve an app's documents and its
database as well as two specialised servers do?

```sh
cd amqhorad/bench                         # from the repository root, not the top-level bench/
./run.sh all > results/DATE.jsonl         # or sql, s3, mixed; SECS=10 per case
./run.sh fair > results/DATE-fair.jsonl
./run.sh native > results/DATE-native.jsonl   # amqhorad on the host, on its disk
```

The script builds amqhorad and the generator first. On a host other than
Linux it also builds both for Linux in a Rust container, into
`target/linux/`, since the servers run in containers (`native` needs no
such build); the first build takes a few minutes.

Run it on a machine that stays awake and on mains power: a laptop that
sleeps with its lid closed runs a few seconds at a time, and its numbers
mean nothing.

It needs Docker. Every server runs in a container with 4 CPUs and 4 GB,
behind the same port forwarding; the generator runs on the host. Each case
runs 10 s (`SECS`; mixed: 5 s, `MIXED_SECS`); a PUT case stops early after
1.5 GB, because amqhorad keeps every version and the disk is finite. Every
run starts by timing one disk sync, in a container (`native`: on the host),
because that bounds how fast a commit can be.

The images are `SQLD_IMAGE` (default
`ghcr.io/tursodatabase/libsql-server:latest`), `MINIO_IMAGE`
(`cgr.dev/chainguard/minio:latest`) and `BASE_IMAGE`, which runs amqhorad
(`debian:trixie-slim`). The defaults follow the latest releases, so pin
them to compare with the versions of an earlier run.

| Benchmark | SQL client |
|---|---|
| `all` (`sql`, `s3`, `mixed`) | A new Hrana stream for every request, as HTTP clients send single statements |
| `fair` | One stream per worker, kept open: spares sqld the cost of a new connection per request |
| `native` | amqhorad alone, on the host, with the SQL client of `fair` and the S3 cases of `all`. In Docker a sync reaches only the VM's cache; on the host amqhorad syncs as in production (on macOS a full sync, `full_sync` in `[containers]`) |

## Read the numbers with care

The results below come from a build without items 7 to 9 of "Why the
server works this way" (the ETag in the version's transaction, group
commit, downloads without copies); numbers for the current build are 📐 (a
run on a real disk with `native` included). They come from a Linux VM
(arm64, 14 cores) on 13 December 2026, with sqld 0.24.33 and MinIO
RELEASE.2026-12-10. Two conditions favour
amqhorad, so quote ratios, not absolute rates, until a run on a real disk
exists:

- **Syncs are almost free here.** One `fdatasync` took 31.5 µs on average
  (the virtual disk has a cache). amqhorad commits with SQLite's default
  `synchronous = FULL`, one sync per commit, so its write rates here would
  not hold on a real disk: at 0.5–5 ms per sync, expect roughly 200–2,000
  commits per second without group commit. sqld runs with `NORMAL` and
  would lose less.
- **The first benchmark makes sqld pay for a stream per request** (about
  2.4 ms of CPU each). With streams kept open (`fair`), sqld reaches about
  10,000 selects per second from 16 clients on, not 2,400. Its writes stay
  at about 450 per second from 16 clients on with either client: they wait
  on locks.

`results/` holds the raw lines: `2026-12-13-tuned.jsonl` is the run in the
tables below; `2026-12-13.jsonl` is the same run without the settings in
"Why the server works this way", where the "without" figures there come
from; `2026-12-13-fair.jsonl` holds the sync time and sqld's half of the
second benchmark (📐 amqhorad's half).

Each cell: operations per second · p50 · p99, in milliseconds.

## SQL: amqhorad against sqld

`insert`: one row per request. `select`: one row by primary key. `txn`:
`BEGIN`, 10 inserts, `COMMIT` in one batch. 10,000 rows of about 100 bytes.
amqhorad in WAL mode, its default.

| Case | Clients | sqld | sqld, `fair` | amqhorad |
|---|---|---|---|---|
| insert | 1 | 1,673 · 0.58 · 0.87 | 2,689 · 0.35 · 0.65 | 5,303 · 0.18 · 0.30 |
| insert | 16 | 453 · 34.4 · 69.5 | 445 · 35.4 · 66.2 | 11,098 · 1.39 · 4.95 |
| insert | 64 | 466 · 135 · 270 | 441 · 144 · 286 | 11,055 · 5.65 · 22.6 |
| select | 1 | 2,847 · 0.35 · 0.50 | 4,695 · 0.21 · 0.33 | 6,745 · 0.14 · 0.24 |
| select | 16 | 2,414 · 4.07 · 50.8 | 9,833 · 1.55 · 5.82 | 36,056 · 0.42 · 1.03 |
| select | 64 | 1,650 · 21.6 · 91.2 | 10,190 · 6.08 · 11.5 | 68,268 · 0.78 · 2.49 |
| txn | 1 | 1,348 · 0.69 · 1.13 | 1,800 · 0.51 · 0.97 | 3,680 · 0.26 · 0.43 |
| txn | 16 | 455 · 34.8 · 61.9 | 458 · 34.1 · 69.8 | 8,128 · 1.89 · 5.40 |
| txn | 64 | 465 · 134 · 278 | – | 8,016 · 7.68 · 23.7 |

Against sqld with streams kept open, amqhorad reads 1.4 times as fast with
one client and 3.7–6.7 times with 16 and 64. Its writes look 2–25 times
faster, but most of that gap is the cheap sync above and sqld's lock waits.
Without WAL (`wal = false` in `[containers]`, [no-wal.toml](no-wal.toml)),
amqhorad's writes reach 2,100–2,800 per second, with a p99 of at most
35 ms.

## S3: amqhorad against MinIO

PUTs write to a few keys per client (a new version each time in amqhorad);
GETs read 100 objects (16 of 32 MiB); LIST lists 100 keys.

| Case | Size | Clients | MinIO | amqhorad | amqhorad ÷ MinIO |
|---|---|---|---|---|---|
| PUT | 4 KiB | 1 | 1,186 · 0.79 · 1.36 | 1,540 · 0.60 · 1.22 | 130 % |
| PUT | 4 KiB | 16 | 3,798 · 4.01 · 9.27 | 2,036 · 7.28 · 18.9 | 54 % |
| GET | 4 KiB | 1 | 4,235 · 0.23 · 0.35 | 3,882 · 0.26 · 0.32 | 92 % |
| GET | 4 KiB | 16 | 25,386 · 0.58 · 1.35 | 21,716 · 0.70 · 1.41 | 86 % |
| PUT | 1 MiB | 1 | 239 · 4.05 · 8.50 | 308 · 3.18 · 5.30 | 129 % |
| PUT | 1 MiB | 16 | 1,045 · 14.4 · 34.5 | 1,007 · 14.7 · 36.0 | 96 % |
| GET | 1 MiB | 1 | 1,537 · 0.62 · 1.36 | 1,039 · 0.94 · 1.23 | 68 % |
| GET | 1 MiB | 16 | 6,368 · 2.09 · 11.4 | 3,607 · 2.44 · 48.8 | 57 % |
| PUT | 32 MiB | 1 | 11.3 · 86.9 · 107 | 10.6 · 93.7 · 105 | 94 % |
| PUT | 32 MiB | 16 | 34.5 · 412 · 646 | 33.4 · 452 · 612 | 97 % |
| GET | 32 MiB | 1 | 73.8 · 13.5 · 18.6 | 43.6 · 22.6 · 28.6 | 59 % |
| GET | 32 MiB | 16 | 309 · 48.6 · 114 | 121 · 127 · 224 | 39 % |
| LIST | | 1 | 863 · 1.13 · 1.79 | 1,231 · 0.80 · 1.17 | 143 % |
| LIST | | 16 | 1,974 · 6.02 · 30.8 | 1,408 · 10.2 · 25.4 | 71 % |

Uploads of every size run at MinIO's rate or close to it, and small reads
and listings close to it too. The gap is **downloads of 1 MiB and more**. The
build measured copied the content twice on its way from SQLite to the HTTP
body; the current one sends the chunks as they come (item 9 of "Why the
server works this way"), and how much of the gap remains is 📐 until the
next run.

## Mixed: SQL inserts during 1 MiB uploads

sqld and MinIO as two servers, against amqhorad with both on one file.

| Clients each | | sqld + MinIO | amqhorad | amqhorad, `wal = false` |
|---|---|---|---|---|
| 1 | SQL insert | 1,392 · 0.64 · 1.45 | 4,009 · 0.19 · 1.10 | 1,574 · 0.52 · 2.13 |
| 1 | S3 PUT | 212 · 4.59 · 7.59 | 240 · 4.08 · 6.19 | 127 · 5.41 · 35.9 |
| 4 | SQL insert | 506 · 7.34 · 19.5 | 7,389 · 0.42 · 2.05 | 2,442 · 1.51 · 5.34 |
| 4 | S3 PUT | 714 · 4.99 · 16.9 | 344 · 9.14 · 36.7 | 21 · 146 · 630 |

On one file, SQL keeps its speed. One client's uploads are as fast as
MinIO's next to sqld; with 4 clients each, uploads reach half of MinIO's rate, because a
file has one writer and SQL takes most turns. Without WAL, uploads starve,
which is why WAL is the default.

## Why the server works this way

Each setting below answers a bottleneck the load test showed, found with
the server outside Docker, the library under a small test program, CPU per
process, the threads' wait channels, a sampling profile (`pprof`) and
counted `fsync` calls.

1. **The query planner stability guarantee** (`SQLITE_DBCONFIG_ENABLE_QPSG`)
   on every connection of the Rust and Dart libraries and of amqhorad.
   Without it, once SQLite recompiled a cached statement for any reason, it
   compiled it again for every new value bound, and compiling allocates
   under SQLite's global memory mutex: 96 % of a read's time went to
   `sqlite3Reprepare`, and more connections made reads slower. Measured on
   the Rust library:

   | Operation | Without | With QPSG |
   |---|---|---|
   | Open a reader, 1 thread | 32,000/s | 59,600/s |
   | Open a reader, 16 containers on one file | 11,700/s | 453,400/s |
   | Read 4 KiB, 1 thread | 23,600/s | 36,100/s |
   | Read 4 KiB, 16 containers on one file | 11,400/s | 270,800/s |

   The Go and Kotlin drivers offer no call for it (TODO.md).
2. **Read connections per bucket** (`readers` in `[containers]`, default
   4). A container has one connection behind one lock. With only that, every S3 and WebDAV
   read of a bucket waited for it, and the server used 2.3 of 14 cores, its
   threads waiting on locks, not on the disk.
3. **`TCP_NODELAY`.** Without it, a GET of 4 KiB outside Docker took 44 ms:
   headers and body left as two small packets, and Nagle's algorithm waited
   for the client's delayed ACK (23 GETs per second instead of about
   4,000).
4. **Short waits for locks.** SQLite's own busy handler sleeps 1 to 100 ms
   at a time, so writes on separate connections waited milliseconds for
   locks held for microseconds, and PUTs per second fell as clients were
   added. The Rust library and amqhorad poll in steps of 20 µs to 1 ms.
5. **A queue for SQL writes per bucket.** Short steps alone let 64 polling
   writers take CPU from the one writing (4,600 inserts per second instead
   of 8,500). A connection about to write or begin a transaction, holding no
   lock, waits its turn in a queue; a transaction left open across
   pipelines needs no turn, so the two never wait for each other. The queue
   raises writes with many clients by 16–52 % and cuts their p99 to between
   a fifth and a tenth; p50 rises, since every writer waits its turn.
6. **WAL by default** (`wal = false` in `[containers]` to turn it off): see
   the mixed table. The server closes the library's connection last, so that the file goes back
   to `DELETE` when it stops, as R6 requires of a file at rest.
7. **The ETag in the version's transaction** (the `transaction` option of a streamed `write`): one
   commit per PUT, and no version without its ETag.
8. **Group commit.** Writes at the same time share a transaction, each in a
   savepoint of its own, so a failed write leaves the others; queued SQL
   writes in autocommit share one as well. With a full sync of 4 ms, PUTs
   of 4 KiB from 16 clients rose from 94 to about 1,600 per second, and
   SQL inserts from 242 to about 1,700 (natively on an M4 Pro).
9. **Downloads without copies.** Chunks go to the HTTP body as they come
   from SQLite, and the hash check runs beside the sending on its own
   thread for content over 256 KiB; the last byte waits for it, so damaged
   content never arrives whole. A GET of 32 MiB from one client went from
   26 to 16.5 ms natively, and over WebDAV (16 KiB reads before) from 1,355
   to 30 ms.

## What is left

| Change | Where | Expected effect |
|---|---|---|
| Staging without a temporary table for small content | library | a streamed `write` about 2× |
| A queue that S3 writes share with SQL | amqhorad, library | fairer split of the one writer in mixed loads |
| A run of the current build, `native` included, on a machine that stays awake | bench | tables for the current build, and rates on a real disk |
