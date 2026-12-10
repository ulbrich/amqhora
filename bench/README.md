# Benchmark

The same workloads on every implementation of Amqhora, timed the same way. One
small program per language runs one workload and prints the result as JSON;
`run.sh` builds the programs, runs them and writes the report.

## Run it

```sh
make bench-build    # build the programs only
make bench          # build, run every workload 5 times, write results.md and results.json
```

`bench/run.sh` takes workload names to run only those, e.g.
`bench/run.sh large merge`. It reads these variables:

| Variable | Default | Meaning |
|---|---|---|
| `BENCH_SCALE` | `1` | Factor for every count and size, e.g. `0.05` for a quick check |
| `BENCH_RUNS` | `5` | Runs per workload and language |
| `BENCH_LANGS` | `dart go rust kotlin` | Languages; one without a program is skipped |
| `BENCH_DIR` | a new temporary folder | Where the containers of each run go |
| `BENCH_OUT` | `bench/` | Where `results.md` and `results.json` go |
| `BENCH_KEEP` | `0` | `1` keeps the containers and dumps afterwards |
| `BENCH_WARM` | `5` | Repetitions in one JVM for the column *Kotlin warm*; `0` leaves it out |

The full run needs about 1 GB of free disk space and Python 3. Run it on a
quiet machine: other jobs distort the times.

## How it measures

- Every run is a new process in a new, empty folder. The languages take turns
  run by run, so a slow phase of the machine hits all of them.
- Only the operation is timed, never the setup: building the container,
  generating the content, dumps and checksums are outside.
- The report gives the median and the fastest of the runs (wall time), the
  throughput of workload 4, and the size of the files a workload leaves.
- The programs are built for speed: Rust with `--release`, Go with `go
  build`, Dart ahead of time with `dart build cli` (`dart compile exe` does not
  support the build hooks of `package:sqlite3`), Kotlin with Gradle's
  `installDist` for the JVM.
- Kotlin runs on a JVM, which compiles hot code while it runs. The column
  *Kotlin* is a new JVM per run, like the other languages: it includes the
  warm-up. The column *Kotlin warm* runs the workload 5 times in one JVM, each
  time in a new folder with new sources, and reports the last repetition: the
  figure of a long-running process. Its results are checked like any other
  language's.
- The JVM gets fixed flags (`kotlin/out/bench`): `-Xms2g -Xmx2g
  -XX:+AlwaysPreTouch` (a fixed heap, touched before the run, so that neither
  growing the heap nor first page faults land in a timed phase), the G1
  collector as by default. JVM start-up is never timed: timing starts in the
  program, like in the others.
- Containers live on disk, with each library's defaults: every operation is
  its own transaction, synced to disk.

## Every language does the same

- **Time:** a fixed clock at 1,700,000,000,000 ms (merge: +1 s for copy A,
  +2 s for copy B).
- **IDs:** 8 bytes of a stream number, then 8 bytes of a counter from 1, both
  big-endian. Each container has its own stream, so the two copies of
  workload 10 never draw the same ID.
- **Random bytes and content:** SplitMix64 from the seed `0x416d71686f7261`.
  Content `(tag, i, size)` is the stream from `seed ^ tag << 48 ^ i`,
  little-endian; random bytes for keys, salts and nonces come from one stream
  per container.
- **Names:** `folder-000`, `file-0000.bin`; media type
  `application/octet-stream`.
- **Result check:** each program reports what it read (a SHA-256 of the
  content, counts, verify results, conflicts), and on the first run the
  canonical dump of every container the workload ends with. `run.sh` compares
  both across languages and runs and stops at the first difference.

## Workloads

Counts are at scale 1; at other scales every count and size is multiplied and
rounded.

| # | Name | Timed | Setup, not timed |
|---|---|---|---|
| 1 | `tree` | 100 folders in the root, 99 empty files in each: 10,000 nodes | |
| 2 | `small-writes` | 1,000 writes of 4 KiB, one per file | 1,000 empty files in the root |
| 3 | `history` | 500 writes of 16 KiB to one file with `keep_copies` 10, so every write from the 12th prunes | The file |
| 4 | `large` | Write 256 MiB through the streaming writer (pieces of 64 KiB), then read it through the streaming reader | A 1 MiB block, written 256 times |
| 5 | `reads` | Read 1,000 files of 4 KiB, three times | Workload 2's container |
| 6a | `encryption` | 1,000 times: create a file with a sealed name, write 4 KiB sealed; then read the 1,000 back | A raw 32-byte key (`add_key`), no Argon2id |
| 6b | `unlock` | One `unlock` with a password at the default Argon2id cost (64 MiB, 3 passes) | The password, then close and open |
| 7 | `seal` | `seal` the root | 1,000 plain files of 4 KiB, a raw key |
| 8 | `signatures` | Sign 1,000 versions with Ed25519, then verify the 1,000 signatures | 1,000 files of 4 KiB |
| 9 | `exchange` | Export to ZIP, import it into a new container; the same for an SQLite Archive and a folder | 1,000 files of 4 KiB in 10 folders |
| 10 | `merge` | Merge copy A with copy B | 2,000 files of 4 KiB in 20 folders, copied twice; A writes a new version of files 0–499 and renames 1,000–1,099, B writes 500–999 and renames 1,100–1,199 |
| 11 | `open` | Open and close 20 times (checks R8–R10, `quick_check`) | 10,000 nodes as in workload 1, the first 1,000 files with one version of 4 KiB |
| 12 | `check` | `check` with content | Workload 2's container |

## The programs

| Folder | Language |
|---|---|
| `dart/` | Dart, `bin/bench.dart`, depends on `../../impl/dart` |
| `go/` | Go, `main.go`, depends on `../../impl/go` |
| `rust/` | Rust, `src/main.rs`, depends on `../../impl/rust` |
| `kotlin/` | Kotlin, `src/main/kotlin/Bench.kt`, depends on `../../impl/kotlin` (an included Gradle build) |

Each folder has a `build.sh` that builds the program into `out/bench` and
writes the toolchain's version to `out/version.txt`. Exit code 3 means the
language is not available, and `run.sh` skips it. The program is called as

```sh
out/bench [-scale f] [-dump file] <workload> <empty folder>
```

and prints one line of JSON: `lang`, `workload`, `scale`, `phases` (each with
`name`, `seconds`, `ops` and maybe `bytes`), `sizes` (file name to bytes) and
`check` (a list of strings that must be equal in every language). With
`-dump`, it writes an object of container name to dump (as in
`conformance/README.md`) to the file. The Kotlin program also takes `-repeat
n`: the workload runs n times in one process, and the output, with `lang`
`kotlin-warm`, is that of the last time. To add a language, port `go/main.go`
line by line and keep every detail of "Every language does the same".

## Findings

From the run of 9 December 2026 in `results.md` (Linux VM on Apple Silicon,
mains power, nothing else running). A peak is a median more than 3× that of
the fastest language.

**The one peak left: Dart's read of a large file (4.4× Rust).** Dart hashes
with libsodium's SHA-256, which does not use the CPU's SHA instructions: about
450 MiB/s, against 1.8–2 GiB/s in the other languages. It was 8.7× before the
native hash. Faster needs a hash with hardware support through FFI (OpenSSL's
`libcrypto` where it is installed), which would add a native dependency.

**Below 3×, with a known cause:**

| Workload | Language | × fastest | Cause |
|---|---|--:|---|
| 7 seal | Dart, Kotlin | 2.6–2.7× | SHA-256 as above (Dart); JIT warm-up (Kotlin warm: 1.5×) |
| 11 open | Go | 1.8× | `PRAGMA quick_check` in modernc's SQLite (translated C) |
| 6b unlock | Go, Kotlin | 1.6× | Argon2id without SIMD (Go has no arm64 assembly for it; Bouncy Castle is plain Java) |
| 8 verify | Kotlin | 2.1× (warm 1.6×) | Field arithmetic in Java; was 41× with `BigInteger` |

**Growth with size.** `seal`, `merge` and `check` take about twice as long per
doubling of the workload (scale 0.5 → 1 → 2, all four languages): linear. Before
the indexes `nodes_parent` and `nodes_head`, `check` grew 2.5–3.4× and `merge`
2.2–3.2× per doubling, because subtree walks and the foreign key check on
`head_version_id` scanned all of `nodes`.

**What changed since the first run (median, fastest language → slowest):**

| Workload | First run | This run | Change |
|---|---|---|---|
| 8 verify | 47.8 ms → 1.97 s (Kotlin) | 46.2 ms → 97.0 ms | Kotlin: Ed25519 on Bouncy Castle's field arithmetic |
| 4 large read | 132 ms → 1.15 s (Dart) | 128 ms → 563 ms | Dart: native SHA-256 and HMAC |
| 9 import-zip, import-sqlar | 76–82 ms → 264–274 ms (Go) | 70–74 ms → 107–130 ms | Statement caches in Go and Dart |
| 9 import-folder | 75 ms → 493 ms (Dart) | 67 ms → 222 ms | Statement cache in Dart |
| 12 check | 31.5 → 63.8 ms (Go) | 9.9 → 20.3 ms | Index `nodes_parent` |
| 10 merge | 78.9 → 162.3 ms (Kotlin) | 55.5 → 136.7 ms | Index `nodes_head` |

**Spread between runs.** Workloads 1, 2, 6a (write) and 8 (sign) commit one
durable transaction per operation and spend about two thirds of their time
waiting for `fsync`. Their spread (up to 2× between fastest and slowest run)
moves all languages at once: it comes from the host's storage, not from the
libraries. Run the benchmark on mains power: on battery the timings were
visibly distorted.
