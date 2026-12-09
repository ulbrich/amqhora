# Amqhora benchmark results

2026-12-09 15:00 UTC; scale 1.0, 5 runs per workload.

- Machine: Apple (aarch64), 14 cores, 23.8 GiB RAM; Docker Hardened Images/Debian GNU/Linux 13 (trixie), kernel 7.0.14-sailor.8-arm64-16k
- Toolchains: Dart: Dart SDK version: 3.14.2 (stable) (Tue Dec 1 00:07:37 2026 -0800) on "linux_arm64"; Go: go version go1.27.4 linux/arm64; Rust: rustc 1.100.1 (20ddd0171 2026-11-25); Kotlin: OpenJDK Runtime Environment Temurin-21.0.13.1+2, Kotlin 2.2.21

Wall time of the timed operations only: median, then the fastest run in brackets. Every language gave the same results (checks and dumps); see `README.md` for the workloads.

*Kotlin* is a new JVM per run, like every other language. *Kotlin warm* repeats the workload in one JVM and reports the last repetition (`BENCH_WARM`, default 5): the figure of a long-running process after JIT compilation.

| # | Workload | Phase | Ops | Dart | Go | Rust | Kotlin | Kotlin warm |
|---|---|---|--:|--:|--:|--:|--:|--:|
| 1 | tree | create | 10,000 | 6.41 s (5.85 s) | 9.36 s (6.30 s) | 7.26 s (4.86 s) | 7.77 s (5.38 s) | 6.73 s (5.34 s) |
| 2 | small-writes | write | 1,000 | 1.14 s (847.1 ms) | 919.5 ms (911.6 ms) | 872.0 ms (569.2 ms) | 730.2 ms (608.8 ms) | 733.0 ms (585.6 ms) |
| 3 | history | write | 500 | 428.9 ms (411.2 ms) | 400.3 ms (395.2 ms) | 294.6 ms (274.8 ms) | 422.7 ms (410.9 ms) | 332.9 ms (327.4 ms) |
| 4 | large | write | 1 | 1.34 s (1.34 s), 191 MiB/s | 461.7 ms (458.3 ms), 555 MiB/s | 401.3 ms (390.7 ms), 638 MiB/s | 449.3 ms (447.8 ms), 570 MiB/s | 356.9 ms (348.5 ms), 717 MiB/s |
| 4 | large | read | 1 | 1.15 s (1.15 s), 222 MiB/s | 145.0 ms (138.8 ms), 1765 MiB/s | 132.3 ms (131.7 ms), 1935 MiB/s | 140.4 ms (140.3 ms), 1823 MiB/s | 138.1 ms (136.4 ms), 1853 MiB/s |
| 5 | reads | read | 3,000 | 199.3 ms (197.8 ms) | 125.8 ms (124.8 ms) | 70.9 ms (69.6 ms) | 111.3 ms (111.0 ms) | 90.2 ms (89.4 ms) |
| 6a | encryption | write | 1,000 | 1.37 s (1.35 s) | 1.52 s (1.50 s) | 1.29 s (1.21 s) | 1.43 s (1.41 s) | 1.50 s (1.19 s) |
| 6a | encryption | read | 1,000 | 82.1 ms (79.4 ms) | 50.1 ms (49.7 ms) | 30.6 ms (30.0 ms) | 67.9 ms (64.8 ms) | 53.4 ms (50.6 ms) |
| 6b | unlock | unlock | 1 | 67.8 ms (65.5 ms) | 103.9 ms (97.7 ms) | 67.9 ms (67.6 ms) | 107.3 ms (105.9 ms) | 103.6 ms (99.0 ms) |
| 7 | seal | seal | 1 | 229.9 ms (219.6 ms) | 183.9 ms (178.8 ms) | 68.3 ms (67.7 ms) | 161.6 ms (156.9 ms) | 103.3 ms (101.3 ms) |
| 8 | signatures | sign | 1,000 | 769.0 ms (728.5 ms) | 808.5 ms (605.7 ms) | 762.7 ms (724.4 ms) | 794.3 ms (620.6 ms) | 761.2 ms (673.7 ms) |
| 8 | signatures | verify | 1,000 | 67.0 ms (66.8 ms) | 66.0 ms (65.8 ms) | 47.8 ms (47.4 ms) | 1.97 s (1.97 s) | 1.88 s (1.87 s) |
| 9 | exchange | export-zip | 1,000 | 118.8 ms (111.1 ms) | 156.7 ms (152.0 ms) | 70.1 ms (68.7 ms) | 92.0 ms (90.7 ms) | 76.3 ms (75.7 ms) |
| 9 | exchange | import-zip | 1,000 | 228.5 ms (216.9 ms) | 264.3 ms (259.0 ms) | 75.7 ms (73.5 ms) | 126.3 ms (124.6 ms) | 85.6 ms (85.1 ms) |
| 9 | exchange | export-sqlar | 1,000 | 108.5 ms (105.6 ms) | 156.0 ms (124.5 ms) | 70.5 ms (59.2 ms) | 84.7 ms (83.3 ms) | 81.0 ms (78.8 ms) |
| 9 | exchange | import-sqlar | 1,000 | 210.6 ms (209.7 ms) | 274.0 ms (269.7 ms) | 81.5 ms (67.2 ms) | 104.0 ms (102.7 ms) | 93.1 ms (92.4 ms) |
| 9 | exchange | export-folder | 1,000 | 232.9 ms (217.3 ms) | 196.6 ms (186.5 ms) | 181.4 ms (164.6 ms) | 211.9 ms (198.6 ms) | 179.6 ms (177.1 ms) |
| 9 | exchange | import-folder | 1,000 | 492.6 ms (357.7 ms) | 267.3 ms (260.1 ms) | 74.9 ms (63.2 ms) | 99.3 ms (98.4 ms) | 90.3 ms (89.6 ms) |
| 10 | merge | merge | 1 | 136.5 ms (135.2 ms) | 154.6 ms (152.5 ms) | 78.9 ms (78.4 ms) | 162.3 ms (160.7 ms) | 120.9 ms (119.4 ms) |
| 11 | open | open | 20 | 238.3 ms (236.4 ms) | 465.9 ms (465.2 ms) | 270.2 ms (268.0 ms) | 405.4 ms (402.7 ms) | 391.1 ms (389.3 ms) |
| 12 | check | check | 1 | 50.6 ms (50.3 ms) | 63.8 ms (63.4 ms) | 31.5 ms (31.0 ms) | 44.9 ms (43.8 ms) | 38.0 ms (37.9 ms) |

File sizes after the workload (first run):

| # | Workload | File | Dart | Go | Rust | Kotlin | Kotlin warm |
|---|---|---|--:|--:|--:|--:|--:|
| 1 | tree | container | 1.7 MiB | 1.7 MiB | 1.7 MiB | 1.7 MiB | 1.7 MiB |
| 2 | small-writes | container | 5.1 MiB | 5.1 MiB | 5.1 MiB | 5.1 MiB | 5.1 MiB |
| 3 | history | container | 8.3 MiB | 8.3 MiB | 8.3 MiB | 8.3 MiB | 8.3 MiB |
| 4 | large | container | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB |
| 6a | encryption | container | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB |
| 7 | seal | container | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB |
| 8 | signatures | container | 5.6 MiB | 5.6 MiB | 5.6 MiB | 5.6 MiB | 5.6 MiB |
| 9 | exchange | sqlar | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB |
| 9 | exchange | zip | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB |
| 10 | merge | container | 14.8 MiB | 14.8 MiB | 14.8 MiB | 14.8 MiB | 14.8 MiB |
| 11 | open | container | 6.5 MiB | 6.5 MiB | 6.5 MiB | 6.5 MiB | 6.5 MiB |

## About this run

- The machine is a Linux VM (Docker on an Apple Silicon Mac; the CPU model is not
  exposed, only "Apple"). The containers lived on the VM's overlay file system in
  `/tmp`. Python 3.14.10 ran the harness.
- *Kotlin* starts a new JVM for every run (`-Xms2g -Xmx2g -XX:+AlwaysPreTouch`,
  G1); JVM start-up is outside the timed phases. *Kotlin warm* is the fifth
  repetition in one JVM.
- Workloads 1, 2, 6a (write) and 8 (sign) are one durable transaction per
  operation and spend about two thirds of their time waiting for `fsync`
  (Go profile of `tree`: 35 % on CPU). Their spread across runs (up to 4×
  between fastest and slowest) moved all languages at once in the same runs:
  it comes from the host's storage, not from the libraries.

## Peaks and their causes (profiled; nothing optimised yet)

A peak is a median more than 3× the fastest language's.

| Workload | Language | × fastest | Cause (profile) | Suggested fix |
|---|---|--:|---|---|
| 8 verify | Kotlin (cold and warm) | 41× | 98 % of samples in `Ed25519Verify.verify`: double-and-add scalar multiplication on `java.math.BigInteger`, 91 % in `BigInteger.mod` (JFR) | Keep the strict libsodium pre-checks (s < L, canonical A, small-order A and R), compute `[s]B - [h]A` with BouncyCastle's field arithmetic (`rfc8032.Ed25519`/`X25519Field`, fixed-base table, double-scalar multiplication) instead of `BigInteger` |
| 4 large write and read | Dart | 3.3×, 8.7× | 85–90 % in `package:crypto` SHA-256 (`_Sha32BitSink.updateHash`, `add32`); pure-Dart SHA-256 runs at 235 MiB/s on its own (1.09 s for 256 MiB). The `Stream` API costs < 1 % | Hash with native code: libsodium's `crypto_hash_sha256_*` and `crypto_auth_hmacsha256_*`, which the library already loads |
| 7 seal | Dart | 3.4× | 27 % `sqlite3_prepare_v3` (every `_select`/`execute` prepares its SQL anew), 20–29 % pure-Dart SHA-256/HMAC | Cache prepared statements per SQL text (as Rust's `prepare_cached` and Kotlin's `Session.prepare` do); native SHA-256 as above |
| 9 import (zip, sqlar, folder) | Dart | 2.6–6.6× | 42 % preparing statements, 10 % SHA-256, 9 % synchronous file reads (folder) | Statement cache; native SHA-256 |
| 9 import (zip, sqlar, folder) | Go | 3.4–3.6× | 55 % in `sqlite3RunParser` via `database/sql` `ExecContext`/`QueryRowContext` (`insertNewIn`, `writeItem`, `flag`): every statement is parsed again | A statement cache on the connection (`conn.PrepareContext` once per SQL text, reused in transactions) |

Workloads that scale worse than their size (scale 0.5 → 1 → 2, every language):

| Workload | Growth per doubling | Cause | Suggested fix |
|---|---|---|---|
| 12 check | 2.5–3.4× | The reachability query `WITH RECURSIVE down … JOIN down ON n.parent_id = down.id` finds no usable index: the only index on `parent_id` is the partial `nodes_unique_name` (`WHERE deleted_at IS NULL`). SQLite 3.54 (Go's modernc) plans `SCAN n` per recursive row: O(n²), 180 ms for 2,000 nodes, 80 % of `check` in Go. The same pattern is in subtree walks (seal, trash, depth checks) in all four libraries | Split the recursive step into `… AND n.deleted_at IS NULL` (uses `nodes_unique_name`) `UNION` `… AND n.deleted_at IS NOT NULL` (uses `nodes_trash`): 180 ms → 7 ms; or a plain index on `nodes(parent_id)` (schema change) |
| 10 merge | 2.2–3.2× | `DELETE FROM versions` in `mergeVersionRows` is 60 % of Go's merge: the foreign key `nodes.head_version_id → versions(id)` has no index, so every deleted version scans all of `nodes` (`EXPLAIN`: `OpenRead nodes; Rewind … Next`). Pruning old versions in big containers pays the same scan | An index on `nodes(head_version_id)` (schema change, all implementations) |
