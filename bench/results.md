# Amqhora benchmark results

2026-12-19 14:01 UTC; scale 1.0, 5 runs per workload.

- Machine: Apple M4 Pro (arm64), 14 cores, None GiB RAM; macOS-26.7.3-arm64-arm-64bit-Mach-O
- Toolchains: Dart: Dart SDK version: 3.14.2 (stable) (Tue Dec 1 00:07:37 2026 -0800) on "macos_arm64"; Go: go version go1.27.4 darwin/arm64; Rust: rustc 1.100.1 (20ddd0171 2026-11-25); Kotlin: OpenJDK Runtime Environment Temurin-21.0.13.1+2, Kotlin 2.2.21; Elixir: Elixir 1.20.5 (compiled with Erlang/OTP 29); TypeScript: Node.js v26.15.1

Wall time of the timed operations only: median, then the fastest run in brackets. Every language gave the same results (checks and dumps); see `README.md` for the workloads.

*Kotlin* is a new JVM per run, like every other language. *Kotlin warm* repeats the workload in one JVM and reports the last repetition (`BENCH_WARM`, default 5): the figure of a long-running process after JIT compilation.

| # | Workload | Phase | Ops | Dart | Go | Rust | Kotlin | Kotlin warm | Elixir | TypeScript |
|---|---|---|--:|--:|--:|--:|--:|--:|--:|--:|
| 1 | tree | create | 10,000 | 3.55 s (3.14 s) | 9.44 s (4.54 s) | 4.15 s (3.29 s) | 10.12 s (5.22 s) | 9.62 s (9.36 s) | 331.17 s (10.70 s) | 3.72 s (3.18 s) |
| 2 | small-writes | write | 1,000 | 848.0 ms (747.8 ms) | 884.4 ms (750.0 ms) | 820.8 ms (616.8 ms) | 961.0 ms (637.9 ms) | 839.3 ms (693.2 ms) | 29.21 s (744.5 ms) | 736.7 ms (609.4 ms) |
| 3 | history | write | 500 | 422.3 ms (349.3 ms) | 426.9 ms (356.0 ms) | 480.6 ms (446.8 ms) | 534.4 ms (479.3 ms) | 422.7 ms (361.7 ms) | 9.89 s (562.9 ms) | 429.7 ms (394.1 ms) |
| 4 | large | write | 1 | 877.0 ms (725.9 ms), 292 MiB/s | 1.44 s (1.20 s), 178 MiB/s | 1.06 s (828.6 ms), 242 MiB/s | 977.9 ms (837.8 ms), 262 MiB/s | 1.09 s (889.5 ms), 236 MiB/s | 3.58 s (883.1 ms), 72 MiB/s | 1.04 s (843.5 ms), 246 MiB/s |
| 4 | large | read | 1 | 279.0 ms (259.2 ms), 918 MiB/s | 317.9 ms (182.1 ms), 805 MiB/s | 204.1 ms (169.2 ms), 1254 MiB/s | 246.7 ms (185.9 ms), 1038 MiB/s | 215.5 ms (171.8 ms), 1188 MiB/s | 703.9 ms (161.3 ms), 364 MiB/s | 179.8 ms (151.0 ms), 1424 MiB/s |
| 5 | reads | read | 3,000 | 85.5 ms (84.9 ms) | 59.9 ms (54.0 ms) | 29.2 ms (28.4 ms) | 139.2 ms (133.7 ms) | 108.4 ms (99.7 ms) | 146.9 ms (136.8 ms) | 70.8 ms (68.1 ms) |
| 6a | encryption | write | 1,000 | 1.05 s (988.4 ms) | 1.16 s (1.06 s) | 1.23 s (1.12 s) | 2.15 s (1.25 s) | 1.11 s (999.7 ms) | 1.89 s (1.21 s) | 1.28 s (1.04 s) |
| 6a | encryption | read | 1,000 | 45.2 ms (44.4 ms) | 33.3 ms (31.1 ms) | 17.6 ms (15.3 ms) | 82.1 ms (76.8 ms) | 58.8 ms (56.1 ms) | 113.5 ms (96.5 ms) | 40.9 ms (37.6 ms) |
| 6b | unlock | unlock | 1 | 88.3 ms (83.4 ms) | 109.7 ms (102.2 ms) | 72.2 ms (68.7 ms) | 121.3 ms (107.1 ms) | 116.6 ms (107.7 ms) | 77.1 ms (72.2 ms) | 81.2 ms (72.0 ms) |
| 7 | seal | seal | 1 | 113.6 ms (111.6 ms) | 93.6 ms (75.8 ms) | 47.9 ms (47.4 ms) | 171.0 ms (156.1 ms) | 106.7 ms (102.7 ms) | 256.9 ms (215.1 ms) | 99.7 ms (95.0 ms) |
| 8 | signatures | sign | 1,000 | 417.3 ms (363.4 ms) | 577.5 ms (453.3 ms) | 425.8 ms (364.1 ms) | 708.6 ms (663.5 ms) | 575.4 ms (433.3 ms) | 1.97 s (1.03 s) | 575.4 ms (405.7 ms) |
| 8 | signatures | verify | 1,000 | 55.6 ms (48.0 ms) | 67.2 ms (59.1 ms) | 42.5 ms (35.9 ms) | 115.1 ms (94.9 ms) | 106.6 ms (79.7 ms) | 467.7 ms (424.0 ms) | 75.5 ms (61.9 ms) |
| 9 | exchange | export-zip | 1,000 | 156.4 ms (132.4 ms) | 140.5 ms (112.2 ms) | 312.3 ms (121.6 ms) | 428.0 ms (270.2 ms) | 338.8 ms (192.5 ms) | 146.8 ms (122.8 ms) | 103.1 ms (91.1 ms) |
| 9 | exchange | import-zip | 1,000 | 145.4 ms (112.7 ms) | 143.0 ms (139.9 ms) | 97.0 ms (74.3 ms) | 213.3 ms (178.7 ms) | 149.7 ms (135.2 ms) | 616.3 ms (593.9 ms) | 108.2 ms (86.8 ms) |
| 9 | exchange | export-sqlar | 1,000 | 83.7 ms (76.6 ms) | 119.9 ms (97.2 ms) | 56.3 ms (49.4 ms) | 95.9 ms (88.0 ms) | 90.8 ms (73.2 ms) | 123.1 ms (96.2 ms) | 83.0 ms (61.0 ms) |
| 9 | exchange | import-sqlar | 1,000 | 130.7 ms (103.4 ms) | 145.5 ms (131.0 ms) | 92.4 ms (72.5 ms) | 154.5 ms (141.9 ms) | 140.1 ms (117.8 ms) | 299.7 ms (253.2 ms) | 119.8 ms (89.1 ms) |
| 9 | exchange | export-folder | 1,000 | 159.0 ms (134.0 ms) | 4.52 s (3.78 s) | 4.62 s (4.06 s) | 5.32 s (4.63 s) | 5.26 s (5.18 s) | 1.25 s (1.06 s) | 5.27 s (4.48 s) |
| 9 | exchange | import-folder | 1,000 | 250.1 ms (214.1 ms) | 203.5 ms (181.3 ms) | 135.5 ms (116.9 ms) | 195.5 ms (167.8 ms) | 174.3 ms (159.3 ms) | 551.4 ms (402.9 ms) | 230.3 ms (209.1 ms) |
| 10 | merge | merge | 1 | 90.5 ms (88.9 ms) | 42.0 ms (40.3 ms) | 29.9 ms (28.7 ms) | 121.7 ms (119.4 ms) | 85.3 ms (84.9 ms) | 95.3 ms (92.1 ms) | 73.1 ms (71.8 ms) |
| 11 | open | open | 20 | 263.3 ms (261.2 ms) | 483.2 ms (479.9 ms) | 272.1 ms (266.2 ms) | 415.9 ms (414.6 ms) | 399.2 ms (395.2 ms) | 350.9 ms (347.5 ms) | 262.2 ms (259.9 ms) |
| 12 | check | check | 1 | 12.5 ms (12.5 ms) | 15.5 ms (15.3 ms) | 10.1 ms (9.9 ms) | 22.3 ms (21.9 ms) | 13.6 ms (13.1 ms) | 17.4 ms (16.2 ms) | 13.8 ms (13.6 ms) |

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
