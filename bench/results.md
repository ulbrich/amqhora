# Amqhora benchmark results

2026-12-20 08:06 UTC; scale 1.0, 5 runs per workload.

- Machine: Apple M4 Pro (arm64), 14 cores, 48.0 GiB RAM; macOS 26.7.3
- Toolchains: Dart: Dart SDK version: 3.14.2 (stable) (Tue Dec 1 00:07:37 2026 -0800) on "macos_arm64"; Go: go version go1.27.4 darwin/arm64; Rust: rustc 1.100.1 (20ddd0171 2026-11-25); Kotlin: OpenJDK Runtime Environment Temurin-21.0.13.1+2, Kotlin 2.2.21; Elixir: Elixir 1.20.5 (compiled with Erlang/OTP 29); TypeScript: Node.js v26.15.1

Wall time of the timed operations only: median, then the fastest run in brackets. Every language gave the same results (checks and dumps); see `README.md` for the workloads.

*Kotlin* is a new JVM per run, like every other language. *Kotlin warm* repeats the workload in one JVM and reports the last repetition (`BENCH_WARM`, default 5): the figure of a long-running process after JIT compilation.

| # | Workload | Phase | Ops | Dart | Go | Rust | Kotlin | Kotlin warm | Elixir | TypeScript |
|---|---|---|--:|--:|--:|--:|--:|--:|--:|--:|
| 1 | tree | create | 10,000 | 7.50 s (2.88 s) | 3.66 s (3.12 s) | 4.10 s (2.79 s) | 3.85 s (3.19 s) | 5.57 s (3.07 s) | 4.42 s (3.72 s) | 3.44 s (2.91 s) |
| 2 | small-writes | write | 1,000 | 605.6 ms (576.9 ms) | 612.9 ms (583.0 ms) | 598.1 ms (547.8 ms) | 626.4 ms (621.0 ms) | 713.3 ms (587.4 ms) | 1.03 s (725.3 ms) | 679.5 ms (567.4 ms) |
| 3 | history | write | 500 | 293.8 ms (286.7 ms) | 337.5 ms (288.8 ms) | 322.2 ms (315.2 ms) | 379.8 ms (362.5 ms) | 311.4 ms (287.6 ms) | 422.7 ms (387.0 ms) | 305.1 ms (287.3 ms) |
| 4 | large | write | 1 | 455.9 ms (432.2 ms), 561 MiB/s | 767.6 ms (734.5 ms), 334 MiB/s | 682.2 ms (654.2 ms), 375 MiB/s | 700.8 ms (696.4 ms), 365 MiB/s | 670.4 ms (664.9 ms), 382 MiB/s | 668.1 ms (640.6 ms), 383 MiB/s | 655.0 ms (651.2 ms), 391 MiB/s |
| 4 | large | read | 1 | 133.2 ms (131.3 ms), 1922 MiB/s | 134.9 ms (133.2 ms), 1897 MiB/s | 130.5 ms (129.1 ms), 1962 MiB/s | 148.0 ms (147.3 ms), 1729 MiB/s | 141.0 ms (136.6 ms), 1816 MiB/s | 126.3 ms (125.7 ms), 2028 MiB/s | 118.8 ms (117.5 ms), 2155 MiB/s |
| 5 | reads | read | 3,000 | 84.3 ms (83.6 ms) | 54.8 ms (53.3 ms) | 28.4 ms (28.3 ms) | 128.6 ms (127.4 ms) | 101.5 ms (100.8 ms) | 142.4 ms (141.3 ms) | 69.6 ms (67.9 ms) |
| 6a | encryption | write | 1,000 | 5.80 s (1.25 s) | 1.09 s (993.6 ms) | 1.07 s (987.2 ms) | 1.16 s (1.09 s) | 978.0 ms (948.7 ms) | 1.46 s (1.21 s) | 1.35 s (1.22 s) |
| 6a | encryption | read | 1,000 | 44.3 ms (43.6 ms) | 30.3 ms (28.8 ms) | 15.3 ms (15.1 ms) | 75.9 ms (72.4 ms) | 56.0 ms (55.0 ms) | 99.8 ms (95.2 ms) | 37.6 ms (36.6 ms) |
| 6b | unlock | unlock | 1 | 79.7 ms (78.9 ms) | 98.7 ms (97.9 ms) | 64.9 ms (64.6 ms) | 111.4 ms (108.0 ms) | 101.5 ms (100.4 ms) | 71.4 ms (71.2 ms) | 72.4 ms (72.0 ms) |
| 7 | seal | seal | 1 | 112.8 ms (109.7 ms) | 71.8 ms (69.2 ms) | 48.4 ms (46.3 ms) | 158.6 ms (158.2 ms) | 99.7 ms (98.8 ms) | 181.5 ms (181.1 ms) | 83.2 ms (82.1 ms) |
| 8 | signatures | sign | 1,000 | 353.8 ms (328.3 ms) | 356.3 ms (317.1 ms) | 339.9 ms (285.5 ms) | 510.0 ms (499.0 ms) | 407.2 ms (386.3 ms) | 549.2 ms (467.1 ms) | 408.2 ms (380.0 ms) |
| 8 | signatures | verify | 1,000 | 48.6 ms (48.0 ms) | 51.1 ms (50.8 ms) | 32.5 ms (32.0 ms) | 88.6 ms (88.1 ms) | 83.6 ms (83.0 ms) | 94.4 ms (92.6 ms) | 61.9 ms (60.9 ms) |
| 9 | exchange | export-zip | 1,000 | 124.5 ms (120.2 ms) | 211.0 ms (158.7 ms) | 313.5 ms (225.8 ms) | 525.6 ms (366.6 ms) | 299.5 ms (136.0 ms) | 127.4 ms (107.9 ms) | 92.8 ms (88.2 ms) |
| 9 | exchange | import-zip | 1,000 | 110.9 ms (107.8 ms) | 145.1 ms (126.5 ms) | 104.0 ms (84.3 ms) | 193.1 ms (185.4 ms) | 132.8 ms (110.4 ms) | 530.4 ms (521.0 ms) | 91.6 ms (88.6 ms) |
| 9 | exchange | export-sqlar | 1,000 | 73.8 ms (72.0 ms) | 103.1 ms (85.4 ms) | 46.5 ms (44.9 ms) | 83.2 ms (82.2 ms) | 73.7 ms (73.5 ms) | 99.5 ms (97.0 ms) | 65.5 ms (62.2 ms) |
| 9 | exchange | import-sqlar | 1,000 | 99.5 ms (98.4 ms) | 124.6 ms (121.4 ms) | 70.2 ms (67.9 ms) | 134.8 ms (132.2 ms) | 120.9 ms (116.8 ms) | 245.8 ms (233.2 ms) | 94.0 ms (91.6 ms) |
| 9 | exchange | export-folder | 1,000 | 125.6 ms (123.9 ms) | 106.8 ms (102.8 ms) | 94.4 ms (91.3 ms) | 174.6 ms (166.0 ms) | 144.1 ms (142.5 ms) | 156.6 ms (153.2 ms) | 111.8 ms (109.2 ms) |
| 9 | exchange | import-folder | 1,000 | 209.3 ms (204.9 ms) | 154.3 ms (152.8 ms) | 101.7 ms (100.3 ms) | 151.3 ms (148.1 ms) | 133.9 ms (131.8 ms) | 400.0 ms (387.0 ms) | 160.3 ms (149.6 ms) |
| 10 | merge | merge | 1 | 90.5 ms (89.4 ms) | 45.8 ms (41.6 ms) | 34.4 ms (31.4 ms) | 135.5 ms (127.0 ms) | 90.7 ms (87.7 ms) | 106.7 ms (101.1 ms) | 77.1 ms (74.8 ms) |
| 11 | open | open | 20 | 288.0 ms (282.2 ms) | 548.1 ms (501.2 ms) | 295.5 ms (280.3 ms) | 644.4 ms (434.4 ms) | 439.0 ms (420.4 ms) | 394.9 ms (379.5 ms) | 291.4 ms (282.2 ms) |
| 12 | check | check | 1 | 13.9 ms (13.2 ms) | 16.5 ms (16.1 ms) | 10.7 ms (10.5 ms) | 23.7 ms (23.1 ms) | 14.0 ms (13.7 ms) | 19.9 ms (18.9 ms) | 14.6 ms (14.4 ms) |

File sizes after the workload (first run):

| # | Workload | File | Dart | Go | Rust | Kotlin | Kotlin warm | Elixir | TypeScript |
|---|---|---|--:|--:|--:|--:|--:|--:|--:|
| 1 | tree | container | 2.1 MiB | 2.1 MiB | 2.1 MiB | 2.1 MiB | 2.1 MiB | 2.1 MiB | 2.1 MiB |
| 2 | small-writes | container | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB | 5.2 MiB |
| 3 | history | container | 8.4 MiB | 8.4 MiB | 8.4 MiB | 8.4 MiB | 8.4 MiB | 8.4 MiB | 8.4 MiB |
| 4 | large | container | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB | 256.7 MiB |
| 6a | encryption | container | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB | 5.3 MiB |
| 7 | seal | container | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB | 9.8 MiB |
| 8 | signatures | container | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB | 5.7 MiB |
| 9 | exchange | sqlar | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB | 4.4 MiB |
| 9 | exchange | zip | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB | 4.0 MiB |
| 10 | merge | container | 15.0 MiB | 15.0 MiB | 15.0 MiB | 15.0 MiB | 15.0 MiB | 15.0 MiB | 15.0 MiB |
| 11 | open | container | 6.9 MiB | 6.9 MiB | 6.9 MiB | 6.9 MiB | 6.9 MiB | 6.9 MiB | 6.9 MiB |
