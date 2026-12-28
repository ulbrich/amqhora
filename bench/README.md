# Benchmark

The same workloads on the seven implementations of Amqhora (Dart, Go, Rust,
Kotlin, Elixir, TypeScript and Blood), timed the same way. One small program per
language runs one workload and prints the result as JSON; `run.sh` builds
the programs, runs them and writes the report.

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
| `BENCH_LANGS` | `dart go rust kotlin elixir typescript blood` | Languages; one whose toolchain is missing is skipped |
| `BENCH_DIR` | a new temporary folder | Where the containers of each run go |
| `BENCH_OUT` | `bench/` | Where `results.md` and `results.json` go |
| `BENCH_KEEP` | `0` | `1` keeps the containers and dumps afterwards |
| `BENCH_WARM` | `5` | Repetitions in one JVM for the column *Kotlin warm*; `0` or `1` leaves it out |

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
  `installDist` for the JVM, Elixir with `mix compile` in the `prod`
  environment, Blood with `blood build --release` (`-O3`, through Clang).
  TypeScript needs no build: Node runs the program and the library's sources
  as they are, stripping the types.
- Kotlin runs on a JVM, which compiles hot code while it runs. The column
  *Kotlin* is a new JVM per run, like the other languages: it includes the
  warm-up. The column *Kotlin warm* runs the workload 5 times in one JVM, each
  time in a new folder with new sources, and reports the last repetition: the
  figure of a long-running process. Its results are checked like any other
  language's.
- The JVM is the JDK 21 that Gradle compiles the program with (its
  toolchain), whatever `java` comes first on `PATH`. It gets fixed flags
  (`kotlin/out/bench`): `-Xms2g -Xmx2g
  -XX:+AlwaysPreTouch` (a fixed heap, touched before the run, so that neither
  growing the heap nor first page faults land in a timed phase), the G1
  collector as by default. JVM start-up is never timed: timing starts in the
  program, like in the others.
- Elixir runs on the BEAM, started by `elixir/out/bench` without Mix, with
  the compiled applications on its path (`ERL_LIBS`) and the VM's default
  flags. Every call goes to the container's own process, as in an app.
  TypeScript runs on Node with its default flags and the synchronous API
  (`Container`), as the other programs use theirs. Both are a new process per
  run, like Kotlin's column: BEAM and Node start-up are never timed, the JIT
  warm-up of both is.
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
| `elixir/` | Elixir, `lib/bench.ex`, depends on `../../impl/elixir` (a Mix path dependency) |
| `typescript/` | TypeScript, `bench.ts`, imports `../../impl/typescript/src` |
| `blood/` | Blood, only `build.sh`: the program is `../../impl/blood/bench/src/main.blood`, a member of the library's Blood workspace, because Blood resolves a path dependency only within one workspace |

Each folder has a `build.sh` that builds the program into `out/bench` and
writes the toolchain's version to `out/version.txt`. Exit code 3 means the
language is not available, and `run.sh` skips it: no toolchain, for Elixir
also no C compiler (the library builds a NIF), for TypeScript a Node older
than 26. The Elixir build goes where Mix puts it: `elixir/_build`, or below
`MIX_BUILD_ROOT` if that is set; `out/bench` points at it. The program is
called as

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

From the run of 10 December 2026 in `results.md` (Linux VM on Apple Silicon,
mains power, nothing else running), which had no Elixir and TypeScript
programs yet. A peak is a median more than 3× that of
the fastest language. **There is none.**

**The largest ratios, all below 3×:**

| Workload | Language | × fastest | Cause |
|---|---|--:|---|
| 7 seal | Kotlin, Dart | 2.9×, 2.4× | JIT warm-up (Kotlin warm: 1.7×); Dart's FFI calls per chunk |
| 6a encryption read | Kotlin | 2.6× (warm 2.0×) | XChaCha20-Poly1305 in Java |
| 8 verify | Kotlin | 2.2× (warm 1.7×) | Field arithmetic in Java |
| 11 open | Go | 1.8× | `PRAGMA quick_check` in modernc's SQLite (translated C) |
| 6b unlock | Go, Kotlin | 1.6× | Argon2id without SIMD (no arm64 assembly in Go; Bouncy Castle is plain Java) |

**Trade-offs by design:**

- **ZIP export** reads each file twice, once for its CRC-32 and size and once
  for the data, so that memory stays flat however large a file is.
- **Merge** compares each conflict with the copy merged into, so that the
  report holds only what this merge changed, and builds the depth-first order
  of the tree on every merge.
- **Dart hashing** uses the system's SHA-256 (OpenSSL, or CommonCrypto on
  Apple), which uses the CPU's SHA instructions.

**Growth with size.** `seal`, `merge` and `check` grow linearly with the size
of the workload (scale 0.5 → 1 → 2, all four languages). Repairing the tree
in a merge is O(n log n), also on a crafted shape that a naive walk makes
quadratic (tests in each language's merge tests).

**Spread between runs.** Workloads 1, 2, 6a (write) and 8 (sign) commit one
durable transaction per operation and spend about two thirds of their time
waiting for `fsync`. Their spread (up to 1.5× between fastest and slowest
run) moves all languages at once: it comes from the host's storage, not from
the libraries. Run the benchmark on mains power: on battery the timings are distorted.
