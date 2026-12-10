# Amqhora benchmark results

2026-12-10 19:41 UTC; scale 1.0, 5 runs per workload.

- Machine: Apple (aarch64), 14 cores, 23.8 GiB RAM; Docker Hardened Images/Debian GNU/Linux 13 (trixie), kernel 7.0.14-sailor.8-arm64-16k
- Toolchains: Dart: Dart SDK version: 3.14.2 (stable) (Tue Dec 1 00:07:37 2026 -0800) on "linux_arm64"; Go: go version go1.27.4 linux/arm64; Rust: rustc 1.100.1 (20ddd0171 2026-11-25); Kotlin: OpenJDK Runtime Environment Temurin-21.0.13.1+2, Kotlin 2.2.21

Wall time of the timed operations only: median, then the fastest run in brackets. Every language gave the same results (checks and dumps); see `README.md` for the workloads.

*Kotlin* is a new JVM per run, like every other language. *Kotlin warm* repeats the workload in one JVM and reports the last repetition (`BENCH_WARM`, default 5): the figure of a long-running process after JIT compilation.

| # | Workload | Phase | Ops | Dart | Go | Rust | Kotlin | Kotlin warm |
|---|---|---|--:|--:|--:|--:|--:|--:|
| 1 | tree | create | 10,000 | 8.23 s (5.93 s) | 6.98 s (6.44 s) | 6.49 s (5.84 s) | 8.97 s (6.79 s) | 6.47 s (6.15 s) |
| 2 | small-writes | write | 1,000 | 691.9 ms (558.1 ms) | 706.6 ms (634.2 ms) | 726.6 ms (589.0 ms) | 680.2 ms (642.0 ms) | 728.6 ms (586.5 ms) |
| 3 | history | write | 500 | 314.4 ms (309.8 ms) | 325.1 ms (306.6 ms) | 352.0 ms (342.0 ms) | 406.9 ms (392.7 ms) | 307.0 ms (301.6 ms) |
| 4 | large | write | 1 | 350.9 ms (344.2 ms), 730 MiB/s | 492.9 ms (483.0 ms), 519 MiB/s | 436.3 ms (426.7 ms), 587 MiB/s | 495.4 ms (487.4 ms), 517 MiB/s | 384.1 ms (379.6 ms), 667 MiB/s |
| 4 | large | read | 1 | 146.3 ms (145.5 ms), 1749 MiB/s | 155.6 ms (153.1 ms), 1645 MiB/s | 145.2 ms (144.5 ms), 1763 MiB/s | 158.2 ms (156.4 ms), 1618 MiB/s | 154.7 ms (153.5 ms), 1655 MiB/s |
| 5 | reads | read | 3,000 | 87.4 ms (85.1 ms) | 61.3 ms (59.4 ms) | 78.4 ms (74.3 ms) | 114.3 ms (113.2 ms) | 94.0 ms (93.4 ms) |
| 6a | encryption | write | 1,000 | 1.37 s (1.34 s) | 1.40 s (1.39 s) | 1.31 s (1.28 s) | 1.56 s (1.51 s) | 1.49 s (1.33 s) |
| 6a | encryption | read | 1,000 | 49.0 ms (47.9 ms) | 27.7 ms (27.1 ms) | 32.1 ms (30.6 ms) | 70.8 ms (69.0 ms) | 54.6 ms (52.8 ms) |
| 6b | unlock | unlock | 1 | 70.0 ms (68.8 ms) | 104.1 ms (103.3 ms) | 71.0 ms (67.5 ms) | 111.8 ms (108.9 ms) | 104.8 ms (104.6 ms) |
| 7 | seal | seal | 1 | 122.4 ms (117.9 ms) | 69.0 ms (68.1 ms) | 51.1 ms (48.7 ms) | 145.8 ms (140.5 ms) | 89.2 ms (86.1 ms) |
| 8 | signatures | sign | 1,000 | 779.0 ms (642.4 ms) | 938.8 ms (625.7 ms) | 858.0 ms (779.8 ms) | 980.5 ms (665.8 ms) | 821.1 ms (680.3 ms) |
| 8 | signatures | verify | 1,000 | 54.5 ms (52.4 ms) | 55.4 ms (54.8 ms) | 48.0 ms (47.1 ms) | 104.2 ms (99.6 ms) | 79.5 ms (78.7 ms) |
| 9 | exchange | export-zip | 1,000 | 134.9 ms (131.6 ms) | 150.5 ms (146.5 ms) | 88.0 ms (84.2 ms) | 114.7 ms (111.8 ms) | 90.7 ms (86.4 ms) |
| 9 | exchange | import-zip | 1,000 | 107.1 ms (103.7 ms) | 114.8 ms (112.0 ms) | 74.0 ms (70.2 ms) | 136.8 ms (135.8 ms) | 92.8 ms (92.0 ms) |
| 9 | exchange | export-sqlar | 1,000 | 81.7 ms (78.5 ms) | 144.6 ms (136.1 ms) | 71.1 ms (67.4 ms) | 87.1 ms (86.6 ms) | 82.1 ms (78.8 ms) |
| 9 | exchange | import-sqlar | 1,000 | 97.0 ms (94.6 ms) | 123.7 ms (120.6 ms) | 75.3 ms (69.1 ms) | 117.1 ms (113.3 ms) | 104.1 ms (100.9 ms) |
| 9 | exchange | export-folder | 1,000 | 221.7 ms (208.4 ms) | 211.3 ms (182.7 ms) | 199.4 ms (186.6 ms) | 240.0 ms (233.2 ms) | 200.2 ms (193.1 ms) |
| 9 | exchange | import-folder | 1,000 | 141.7 ms (137.3 ms) | 120.3 ms (118.6 ms) | 71.4 ms (65.1 ms) | 110.7 ms (107.5 ms) | 98.7 ms (96.6 ms) |
| 10 | merge | merge | 1 | 119.4 ms (115.5 ms) | 84.6 ms (82.5 ms) | 68.0 ms (63.0 ms) | 156.4 ms (152.6 ms) | 109.0 ms (106.7 ms) |
| 11 | open | open | 20 | 280.2 ms (270.2 ms) | 516.5 ms (501.6 ms) | 301.9 ms (293.8 ms) | 457.0 ms (442.3 ms) | 442.4 ms (428.2 ms) |
| 12 | check | check | 1 | 13.0 ms (12.9 ms) | 16.7 ms (16.0 ms) | 11.0 ms (10.8 ms) | 20.4 ms (20.2 ms) | 13.4 ms (12.8 ms) |

File sizes after the workload (first run):

| # | Workload | File | Dart | Go | Rust | Kotlin | Kotlin warm |
|---|---|---|--:|--:|--:|--:|--:|
| 1 | tree | container | 2.0 MiB | 2.0 MiB | 2.0 MiB | 2.0 MiB | 2.0 MiB |
| 2 | small-writes | container | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB |
| 3 | history | container | 8.4 MiB | 8.4 MiB | 8.4 MiB | 8.4 MiB | 8.4 MiB |
| 4 | large | container | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB |
| 6a | encryption | container | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB |
| 7 | seal | container | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB |
| 8 | signatures | container | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB |
| 9 | exchange | sqlar | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB |
| 9 | exchange | zip | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB |
| 10 | merge | container | 14.9 MiB | 14.9 MiB | 14.9 MiB | 14.9 MiB | 14.9 MiB |
| 11 | open | container | 6.9 MiB | 6.9 MiB | 6.9 MiB | 6.9 MiB | 6.9 MiB |
