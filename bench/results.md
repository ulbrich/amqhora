# Amqhora benchmark results

2026-12-09 21:54 UTC; scale 1.0, 5 runs per workload.

- Machine: Apple (aarch64), 14 cores, 23.8 GiB RAM; Docker Hardened Images/Debian GNU/Linux 13 (trixie), kernel 7.0.14-sailor.8-arm64-16k
- Toolchains: Dart: Dart SDK version: 3.14.2 (stable) (Tue Dec 1 00:07:37 2026 -0800) on "linux_arm64"; Go: go version go1.27.4 linux/arm64; Rust: rustc 1.100.1 (20ddd0171 2026-11-25); Kotlin: OpenJDK Runtime Environment Temurin-21.0.13.1+2, Kotlin 2.2.21

Wall time of the timed operations only: median, then the fastest run in brackets. Every language gave the same results (checks and dumps); see `README.md` for the workloads.

*Kotlin* is a new JVM per run, like every other language. *Kotlin warm* repeats the workload in one JVM and reports the last repetition (`BENCH_WARM`, default 5): the figure of a long-running process after JIT compilation.

| # | Workload | Phase | Ops | Dart | Go | Rust | Kotlin | Kotlin warm |
|---|---|---|--:|--:|--:|--:|--:|--:|
| 1 | tree | create | 10,000 | 11.10 s (6.23 s) | 7.65 s (5.69 s) | 7.74 s (5.76 s) | 9.33 s (5.92 s) | 7.98 s (5.62 s) |
| 2 | small-writes | write | 1,000 | 532.1 ms (500.3 ms) | 551.5 ms (529.7 ms) | 557.8 ms (493.3 ms) | 565.7 ms (547.7 ms) | 551.0 ms (519.3 ms) |
| 3 | history | write | 500 | 347.2 ms (335.1 ms) | 326.1 ms (319.6 ms) | 276.9 ms (268.5 ms) | 421.0 ms (402.0 ms) | 340.2 ms (336.3 ms) |
| 4 | large | write | 1 | 737.2 ms (729.6 ms), 347 MiB/s | 417.9 ms (412.4 ms), 613 MiB/s | 356.8 ms (352.7 ms), 717 MiB/s | 431.6 ms (426.2 ms), 593 MiB/s | 344.9 ms (334.4 ms), 742 MiB/s |
| 4 | large | read | 1 | 563.2 ms (558.6 ms), 455 MiB/s | 142.5 ms (138.5 ms), 1796 MiB/s | 127.8 ms (127.4 ms), 2002 MiB/s | 140.3 ms (137.0 ms), 1824 MiB/s | 139.0 ms (135.3 ms), 1842 MiB/s |
| 5 | reads | read | 3,000 | 103.6 ms (102.0 ms) | 57.3 ms (57.2 ms) | 68.7 ms (67.4 ms) | 110.2 ms (109.3 ms) | 85.6 ms (85.2 ms) |
| 6a | encryption | write | 1,000 | 1.24 s (1.14 s) | 1.39 s (1.17 s) | 1.47 s (1.09 s) | 1.69 s (1.38 s) | 1.40 s (1.14 s) |
| 6a | encryption | read | 1,000 | 55.7 ms (52.3 ms) | 27.4 ms (27.4 ms) | 30.7 ms (29.5 ms) | 68.0 ms (67.9 ms) | 49.3 ms (47.8 ms) |
| 6b | unlock | unlock | 1 | 65.2 ms (64.7 ms) | 100.5 ms (98.9 ms) | 65.6 ms (64.8 ms) | 107.9 ms (106.0 ms) | 102.8 ms (101.3 ms) |
| 7 | seal | seal | 1 | 130.6 ms (127.7 ms) | 64.1 ms (63.9 ms) | 50.1 ms (47.1 ms) | 135.4 ms (130.9 ms) | 75.8 ms (74.9 ms) |
| 8 | signatures | sign | 1,000 | 770.5 ms (685.4 ms) | 1.15 s (791.3 ms) | 703.9 ms (517.8 ms) | 651.3 ms (589.3 ms) | 671.1 ms (506.0 ms) |
| 8 | signatures | verify | 1,000 | 55.5 ms (51.8 ms) | 56.9 ms (54.6 ms) | 46.2 ms (45.4 ms) | 97.0 ms (96.8 ms) | 74.8 ms (73.9 ms) |
| 9 | exchange | export-zip | 1,000 | 100.3 ms (99.5 ms) | 136.6 ms (135.5 ms) | 70.1 ms (69.2 ms) | 91.5 ms (88.4 ms) | 77.2 ms (74.6 ms) |
| 9 | exchange | import-zip | 1,000 | 109.0 ms (106.5 ms) | 107.2 ms (106.3 ms) | 70.1 ms (67.1 ms) | 129.8 ms (128.1 ms) | 89.0 ms (85.0 ms) |
| 9 | exchange | export-sqlar | 1,000 | 82.5 ms (77.3 ms) | 138.1 ms (100.8 ms) | 73.6 ms (63.2 ms) | 83.3 ms (82.1 ms) | 84.6 ms (77.8 ms) |
| 9 | exchange | import-sqlar | 1,000 | 96.1 ms (94.7 ms) | 110.8 ms (109.9 ms) | 74.1 ms (67.6 ms) | 107.5 ms (107.1 ms) | 96.7 ms (95.2 ms) |
| 9 | exchange | export-folder | 1,000 | 200.6 ms (192.7 ms) | 178.5 ms (173.2 ms) | 170.1 ms (167.5 ms) | 213.0 ms (201.8 ms) | 201.5 ms (180.9 ms) |
| 9 | exchange | import-folder | 1,000 | 222.3 ms (216.7 ms) | 110.2 ms (108.0 ms) | 66.5 ms (64.0 ms) | 100.7 ms (98.9 ms) | 92.8 ms (90.0 ms) |
| 10 | merge | merge | 1 | 94.1 ms (91.4 ms) | 72.3 ms (71.6 ms) | 55.5 ms (52.9 ms) | 136.7 ms (133.9 ms) | 93.6 ms (93.3 ms) |
| 11 | open | open | 20 | 258.9 ms (256.0 ms) | 472.5 ms (470.8 ms) | 298.5 ms (294.4 ms) | 440.3 ms (436.9 ms) | 426.3 ms (423.9 ms) |
| 12 | check | check | 1 | 20.3 ms (20.2 ms) | 15.2 ms (15.1 ms) | 9.9 ms (9.9 ms) | 18.1 ms (18.0 ms) | 12.1 ms (12.0 ms) |

File sizes after the workload (first run):

| # | Workload | File | Dart | Go | Rust | Kotlin | Kotlin warm |
|---|---|---|--:|--:|--:|--:|--:|
| 1 | tree | container | 2.0 MiB | 2.0 MiB | 2.0 MiB | 2.0 MiB | 2.0 MiB |
| 2 | small-writes | container | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB |
| 3 | history | container | 8.3 MiB | 8.3 MiB | 8.3 MiB | 8.3 MiB | 8.3 MiB |
| 4 | large | container | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB |
| 6a | encryption | container | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB |
| 7 | seal | container | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB |
| 8 | signatures | container | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB |
| 9 | exchange | sqlar | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB |
| 9 | exchange | zip | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB |
| 10 | merge | container | 14.9 MiB | 14.9 MiB | 14.9 MiB | 14.9 MiB | 14.9 MiB |
| 11 | open | container | 6.8 MiB | 6.8 MiB | 6.8 MiB | 6.8 MiB | 6.8 MiB |
