# CLAUDE.md

Guidance for coding agents and people working on this repository. The format
itself is defined in [SPECIFICATION.md](SPECIFICATION.md); read sections 2
(concepts) and 3 (operations, error codes, check order) before changing
behaviour. [README.md](README.md) is the user guide.

## What this repository is

Amqhora is a file format: one SQLite database holding a tree of folders and
versioned files. The repository holds the format's definition, seven
libraries that must behave identically (one of them, Blood, experimental),
and two tools built on the Rust library.

```mermaid
flowchart LR
  schema["schema/amqhora-1.sql<br/>what a valid file contains"]
  lean["spec/ (Lean 4)<br/>what each operation does"]
  conf["conformance/*.json<br/>generated tests"]
  libs["impl/dart, impl/go, impl/rust,<br/>impl/kotlin, impl/elixir, impl/typescript,<br/>impl/blood"]
  tools["cli/ (amqhora)<br/>amqhorad/ (server)"]
  schema -- "make schema-sync" --> libs
  lean -- "make conformance" --> conf
  conf -- "every runner" --> libs
  libs -- "impl/rust" --> tools
```

| Path | Role | Edit by hand? |
|---|---|---|
| `README.md` | User guide: background, install, quick start, API tour, plain SQL | Yes |
| `SPECIFICATION.md` | The format in detail: concepts, operations, errors, rules R1–R13, merging | Yes, except the check-order table of 3.3 and the schema appendix |
| `schema/amqhora-1.sql` | The canonical schema | Yes, the only place to change the schema |
| `schema/format.lock` | The format version and the hash of the normalised schema, which `make schema-check` compares | **No**: `make schema-lock` |
| `spec/Amqhora/*.lean` | Executable Lean 4 model of every operation, invariants, proofs | Yes |
| `spec/Vectors.lean`, `spec/Vectors/*.lean` | Generator of the conformance tests: JSON, harness, random steps, one file of scenarios per slice | Yes |
| `spec/ExchangeVectors.lean` | Generator of `conformance/exchange.json`: archives built byte by byte, imports as model operations | Yes |
| `spec/WriteGuardVectors.lean` | Generator of `conformance/write_guard.json`: the statements a write's callback may and may not run, written by hand from SPECIFICATION 5.6 | Yes |
| `conformance/*.json` | Generated tests | **No**: `make conformance` |
| `SPECIFICATION.md` appendix, `impl/dart/lib/src/schema.dart`, `impl/go/schema.sql`, `impl/rust/schema.sql`, `impl/kotlin/src/main/resources/org/amqhora/schema.sql`, `impl/elixir/lib/amqhora/schema.sql`, `impl/typescript/src/schema.ts`, `impl/blood/src/schema.blood` | Copies of the schema | **No**: `make schema-sync` |
| `impl/dart/` | Dart package (synchronous API on `package:sqlite3`) | Yes |
| `impl/dart/example/` | Amqhora Browser: Flutter app, state with Riverpod | Yes |
| `impl/dart/example/assets/example.amqhora` | The app's bundled container | **No**: `make example-container` |
| `impl/go/` | Go module (`modernc.org/sqlite`, every call takes a `context.Context`) | Yes |
| `impl/rust/` | Rust crate (`rusqlite` with bundled SQLite, synchronous API) | Yes |
| `impl/kotlin/` | Kotlin/JVM library (`sqlite-jdbc` with bundled SQLite, synchronous API) | Yes |
| `impl/elixir/` | Elixir library (`exqlite` with bundled SQLite; each open container is a process; C for Argon2id and for the SQLite settings exqlite lacks; Ecto support) | Yes |
| `impl/typescript/` | TypeScript library for Node.js (built-in `node:sqlite` and `node:crypto`, synchronous API, `AsyncContainer` on a worker thread) | Yes |
| `impl/blood/` | Blood library, 📐 experimental (the SQLite amalgamation through a C layer of its own, `csrc/`; synchronous API). Its `workspace.blood` pins the toolchain and holds it and the benchmark program in `bench/` (built by `bench/blood/build.sh`: a path dependency must be in the same workspace); `blood-lint.json` beside it configures `blood lint`; `fetch-sqlite.sh` fetches SQLite into the ignored `vendor/` | Yes |
| `cli/` | The `amqhora` command line (Rust, `clap`), on `impl/rust`; integration tests run the binary. `cli/tests/fixtures/keys/`: fixed test keys, never real ones | Yes |
| `media-types/` | Rust crate `amqhora-media-types`: the media type that `cli/` and `amqhorad/` guess for a new file from its name, one function for both; tested and linted by `make cli-test` and `make cli-lint`, built into `cli/target` | Yes |
| `amqhorad/` | Server for the containers of a folder over S3 (`s3s`), WebDAV (`dav-server`), SQL (Hrana, guarded by SQLite's authorizer), `/sync/` (copies elsewhere, joined by `merge`) and as static pages (`/artefacts/`), each of which can be off, on `impl/rust`; tests use the AWS SDK and plain HTTP. `amqhorad/proxy/`: Caddy and Traefik configurations for HTTPS in front of it. `amqhorad/bench/`: load test against sqld and MinIO, outside `make check`. `amqhorad/litmus/`: the WebDAV test suite litmus against it (`make amqhorad-litmus`) | Yes |
| `bench/` | The same workloads timed on all seven libraries (`make bench`), outside `make check`; `results.md` is the last full run, and a library without a column there was not part of it | Yes, except `results.*` (`make bench`) |
| `scripts/` | `schema-sync.sh`, `schema-lock.sh`, `conformance-cross.sh`, `coverage.sh` and its summariser `coverage-summary/`, called by `make` | Yes |
| `artwork/` | Logos, `BRAND.md` (the brand's colours, type and voice) and its design tokens `amqhora.tokens.json` | Yes |
| `.github/workflows/check.yml` | CI: `make doctor` and `make check` on Linux (macOS is off for now: its runners lacked capacity) | Yes |
| `TODO.md` | Agreed work not done yet | Yes |
| `SECURITY.md` | How to report a vulnerability, and what counts as one | Yes |

The Lean model is the source of truth for behaviour; the schema for what a
valid file contains. When they and an implementation disagree, the
implementation is wrong, unless the specification is, in which case all of them
change together.

## Why it is built this way

- **A format, not a library.** A container outlives the program that wrote
  it and travels to programs in other languages. So the definition lives
  apart from any code, and every library is held to it by the same tests.
- **An executable model in Lean.** Prose leaves gaps that seven
  implementations fill seven ways. The model runs every operation, so it
  answers exactly what a step returns; its proofs show that no sequence of
  operations breaks an invariant; and it generates the tests, so a rule
  that is proven is also tested in every language.
- **Seven libraries.** Each serves a platform the others serve badly: Dart
  for Flutter apps, Go without a C compiler, Rust for native tools (the
  command line and the server build on it), Kotlin for the JVM and Android,
  Elixir for apps on the BEAM (Phoenix, and Ecto on the container's own
  file), TypeScript for Node.js tools and Electron-style desktop apps.
  Blood, a pre-alpha language, is experimental: it shows that the format
  and its tests carry to a new language. The libraries share no code, so
  agreement comes only from the conformance tests and
  `make conformance-cross`. The web is not a target: a browser cannot edit
  a user's file in place.
- **A fixed check order.** When a call breaks several rules, every
  implementation reports the same code. Callers can then branch on codes,
  and the tests can compare results exactly.
- **Replaceable clock, ID source and random source.** With them fixed, the
  same steps give the same bytes in every language, which is what lets
  `make conformance-cross` compare salts, nonces and ciphertexts. Tests and
  benchmarks fix them, the Argon2id cost and get the canonical dump through
  each library's testing entry point (`amqhora::testing` with the `testing`
  feature, `amqhoratest`, `package:amqhora/testing.dart`,
  `org.amqhora.testing`, `Amqhora.Testing`, `amqhora/testing`; Blood's
  `Sources` fields and `Container.dump`), so the ordinary options carry
  only what an app needs.
- **Checks in the library, triggers in the schema.** The libraries check
  first, so callers get an error code. The triggers and CHECK constraints
  still hold when someone writes with plain SQL: an app's own connection,
  `amqhorad`'s SQL endpoint, or a hand-edited file.

## Your first day

1. **Toolchains.** `make setup` installs the pinned versions (Dart, Go,
   Flutter, Erlang, Elixir and Node.js via asdf from `.tool-versions`; Rust
   via rustup from `rust-toolchain.toml`; Lean via elan from
   `spec/lean-toolchain`; Blood with its installer from
   `impl/blood/workspace.blood`, Clang 16 if missing and SQLite's source)
   and checks for a JDK 21 and libsodium. `make doctor` shows what it finds,
   and whether Blood has a release newer than the pin.
2. **Read**, in this order: README.md ("Why Amqhora", "A tour of the API");
   SPECIFICATION.md sections 2 and 3; `spec/README.md`, then
   `spec/Amqhora/Tree.lean` as an example of an operation written as checks
   and an effect; `conformance/README.md`; one implementation's README and
   its `tree` and `content` files.
3. **Build and test.** `make check` runs everything CI runs. The first run
   is slow: Lean builds the model and every proof, and Gradle, Cargo and
   Flutter fetch their dependencies. While you work on one part, run its own
   target (`make spec`, `make go-test`, …) and `make check` before you call
   the change done.
4. **Pick the path** for your change below. Behaviour goes through the model
   first; everything else does not.

## Commands

Run from the repository root. `make help` lists every target.

| Command | Use |
|---|---|
| `make setup`, `make doctor` | Install the pinned toolchains; show what is installed and whether Blood has a newer release |
| `make check` | Everything CI checks. Run before you call any change done |
| `make spec` | Build the Lean model and check all proofs (`cd spec && lake build`) |
| `make spec-axioms` | Fails if any theorem or definition rests on `sorry`, `native_decide` or an axiom of its own (`spec/CheckAxioms.lean` walks all of them); `lake build` already fails on a `sorry`, since warnings are errors |
| `make conformance` | Regenerate `conformance/` after changing the model or the generator; prints case and error-code counts |
| `make conformance-cross` | Run the seven runners and compare the bytes they store (salts, nonces, ciphertexts), which the model cannot compute; part of `make check` |
| `make schema-sync` | Copy the schema into the SPECIFICATION.md appendix and the implementations |
| `make schema-check`, `make conformance-check` | Fail if a schema copy or `schema/format.lock` is out of date; fail if `conformance/` or the check-order table is not what the model generates. Both are part of `make check` |
| `make schema-lock` | Record the format version and the hash of the normalised schema in `schema/format.lock`; refuses while the schema changed and the version did not |
| `make dart-test`, `make go-test`, `make rust-test`, `make kotlin-test`, `make elixir-test`, `make typescript-test`, `make blood-test` | One implementation's tests, conformance included |
| `make dart-get`, `make elixir-get`, `make typescript-get`, `make example-get`, `make blood-get` | Fetch a part's pinned dependencies (the test and lint targets call them) |
| `make dart-analyze`, `make go-vet`, `make rust-lint`, `make kotlin-lint`, `make elixir-lint`, `make typescript-lint`, `make blood-lint` | Formatting and static checks (`dart-analyze`: `dart format --set-exit-if-changed` and `dart analyze`; `blood-lint`: `blood check` and `blood lint`; `rust-lint`: `cargo fmt --check` and clippy; `kotlin-lint`: ktlint; `elixir-lint`: `mix format --check-formatted` and a compile with warnings as errors; `typescript-lint`: `tsc` and Prettier) |
| `make cli-test`, `make cli-lint` | The command line's tests, and its `cargo fmt --check` and clippy |
| `make cli-build`, `make cli-install`, `make cli-uninstall` | Build the command line (release), install it into `~/bin` (or `PREFIX/bin` with `PREFIX=…`), remove it again |
| `make amqhorad-test`, `make amqhorad-lint`, `make amqhorad-build` | The server's tests, its `cargo fmt --check` and clippy, and a release build |
| `make amqhorad-install`, `make amqhorad-uninstall` | Install the server into `~/bin` (or `PREFIX/bin` with `PREFIX=…`), as `cli-install` does, and remove it again |
| `make amqhorad-litmus` | Run the WebDAV suite litmus against the server (needs litmus); outside `make check` |
| `make example-analyze`, `make example-test` | The Flutter example app; the tests also check that its bundled container is current |
| `make example-container` | Rewrite the bundled container after changing `example/lib/src/example_content.dart` |
| `make bench-build`, `make bench` | Build the benchmark programs; run every workload on the seven libraries and rewrite `bench/results.md` |
| `make coverage` | Line coverage of the tests of each library, the command line and the server, and every file below `COVERAGE_MIN` (90) percent, worst first; reports in `coverage/`. Needs `cargo-llvm-cov` (`make setup`); outside `make check` |
| `make clean` | Remove build outputs and caches; the next build of the Lean model starts from scratch |

## Where things live

The seven libraries split their code by subject, mostly under the same
file names, so a change to one operation touches the same few files in
each:

| Subject | Go (`impl/go/`) | Rust (`impl/rust/src/`) | Dart (`impl/dart/lib/src/`) | Kotlin (`impl/kotlin/src/main/kotlin/org/amqhora/`) | Elixir (`impl/elixir/lib/amqhora/`) | TypeScript (`impl/typescript/src/`) | Blood (`impl/blood/src/`) |
|---|---|---|---|---|---|---|---|
| Open, create, close; rules R8–R10 | `container.go`, `schemacheck.go` | `container.rs`, `schema.rs` | `container.dart`, `connection.dart` | `Container.kt`, `Open.kt` | `state.ex`, `schema.ex`, `container.ex` | `open.ts`, `core.ts` | `open.blood`, `container.blood`, `db.blood` |
| Folder tree | `tree.go`, `node.go` | `tree.rs`, `node.rs` | `container.dart`, `node.dart` | `Tree.kt`, `Node.kt` | `tree.ex`, `node.ex` | `tree.ts` | `tree.blood` |
| Content, versions, streaming | `content.go`, `streaming.go`, `chains.go` | `content.rs`, `streaming.rs`, `chains.rs` | `container.dart`, `streaming.dart`, `chains.dart` | `Content.kt`, `Streaming.kt`, `Chains.kt` | `content.ex`, `streaming.ex`, `stream_write.ex`, `staging.ex` | `content.ts`, `chains.ts` | `content.blood`, `streaming.blood`, `chains.blood` |
| Trash, copy | `trash.go`, `tree.go`, `copy.go` | `trash.rs`, `copy.rs` | `container.dart`, `copy.dart` | `Trash.kt`, `Copy.kt` | `trash.ex`, `copy.ex` | `trash.ts`, `copy.ts` | `trash.blood`, `tree.blood`, `copy.blood` |
| Encryption | `encryption.go`, `sealing.go` | `encryption.rs`, `sealing.rs` | `encryption.dart`, `sealing.dart`, `sodium.dart` | `Encryption.kt`, `Keys.kt`, `Sealing.kt`, `Crypto.kt` | `encryption.ex`, `keys.ex`, `wrappings.ex`, `sealing.ex`, `reseal.ex`, `crypto.ex` | `encryption.ts`, `crypto.ts` | `encryption.blood`, `crypto.blood` |
| Signatures | `signatures.go` | `signatures.rs` | `signature.dart` | `Signatures.kt`, `Ed25519Verify.kt` | `signatures.ex` | `signatures.ts` | `signatures.blood`, `ed25519.blood` |
| Properties, extensions, search, previews | `metadata.go`, `search.go`, `previews.go` | `metadata.rs`, `search.rs`, `previews.rs` | `metadata.dart`, `preview.dart`, `container.dart` | `Metadata.kt`, `Properties.kt`, `Search.kt`, `Previews.kt` | `properties.ex`, `node_properties.ex`, `extensions.ex`, `search.ex`, `previews.ex` | `metadata.ts`, `container.ts`, `search.ts`, `previews.ts` | `metadata.blood`, `search.blood`, `previews.blood` |
| Exchange (ZIP, SQLite Archive, folders) | `exchange.go` | `exchange/`, `zip.rs` | `exchange.dart`, `zip.dart` | `Exchange.kt`, `Export.kt`, `Import.kt`, `Zip.kt` | `exchange.ex`, `zip.ex` | `exchange.ts`, `zip.ts`, `inflate.ts` | `exchange.blood`, `zip.blood`, `inflate.blood`, `files.blood` |
| Merge | `merge.go` | `merge/` | `merge.dart` | `Merge*.kt` | `merge.ex` | `merge.ts` | `merge*.blood` |
| Maintenance (check, repair, compact, clean copy) | `maintenance.go`, `exchange.go` | `maintenance.rs`, `exchange/clean_copy.rs` | `maintenance.dart`, `container.dart` | `Maintenance.kt`, `CleanCopy.kt` | `maintenance.ex` | `maintenance.ts`, `exchange.ts` | `maintenance.blood` |
| Error codes | `errors.go` | `error.rs` | `errors.dart` | `Errors.kt` | `error.ex`, `exchange_errors.ex` | `errors.ts` | `error.blood` |
| Limits and valid values | `validation.go` | `validation.rs` | `validation.dart` | `Validation.kt` | `validation.ex` | `validation.ts` | `validation.blood` |
| Clock, IDs, random bytes | `sources.go` | `sources.rs` | `sources.dart` | `Sources.kt` | `state.ex`, `id.ex`, `testing.ex` | `sources.ts` | `sources.blood`, `id.blood` |
| Canonical dump of the tests | `dump.go` | `dump.rs` | `container.dart` | `Dump.kt` | `testing.ex` | `dump.ts` | `dump.blood` |
| Conformance runner | `conformance_test.go`, `write_guard_test.go` | `tests/conformance.rs` | `test/conformance_test.dart`, `test/write_guard_conformance_test.dart` | `src/test/…/ConformanceTest.kt`, `WriteGuardConformanceTest.kt` | `test/conformance_test.exs`, `test/support/conformance.ex`, `test/write_guard_conformance_test.exs` | `test/harness.ts`, `test/conformance/*.test.ts` | `conformance_tests.blood`, `harness.blood`, `open_harness.blood`, `merge_harness.blood`, `write_guard_harness.blood` |

The groups of the API (`Trash()`, `Properties()`, …) are thin views:
`groups.rs`, `groups.dart` and TypeScript's `container.ts` hold them, and
the work is in the files above; in Elixir they are modules
(`Amqhora.Trash`, …) that take the container first. Dart keeps most
operations in `container.dart`. TypeScript's `async.ts`, `worker.ts` and
`wire.ts` run a container on a worker thread (`AsyncContainer`); Elixir's
`write_tx.ex`, `app_connection.ex` and `ecto.ex` hold the write callback,
the app's connection and the Ecto support; Blood's `write_tx.blood`,
`app_connection.blood` and `csrc/amqhora_native.c` hold the write callback,
the app's connection and the authorizer that guards the callback. To find where an
operation reports an error, `grep` for the code in each language's form
(`ErrNameTaken`, `Code::NameTaken`, `AmqhoraErrorCode.nameTaken`,
`Code.NAME_TAKEN`, `:name_taken`, `"NAME_TAKEN"`); the checks around it
are in the model's order.

## Which path a change takes

| Change | Path |
|---|---|
| What an operation does, accepts or reports; a new operation, error code or limit | "Changing behaviour: spec first", below, all of it |
| The schema | `schema/amqhora-1.sql`, then `make schema-sync`; if it changes what is valid, also the model's `wellFormed` and the libraries' checks. Anything beyond comments and white space makes older files unreadable (R9), so it needs a new format version in all seven libraries, then `make schema-lock`; `make schema-check` fails until then |
| A bug in one implementation | Add a conformance scenario that exposes it if the model can express it (then all seven run it), otherwise a unit test in that implementation; fix it; check whether the other six have the same bug |
| The line drawn around a write callback's SQL (SPECIFICATION 5.6) | The statements and their outcomes in `spec/WriteGuardVectors.lean`, then `make conformance`; the seven libraries' guards (Go and Rust: `container.*`, `streaming.*`; Dart: `streaming.dart`; Kotlin: `WriteTx.kt`; Elixir: `write_tx.ex`; TypeScript: `guard.ts`; Blood: `write_tx.blood`, `csrc/amqhora_native.c`) until each runs `write_guard.json` |
| Speed, internals, a platform detail | The implementation and its unit tests; `make check` shows that behaviour stayed the same. Before and after numbers from `make bench` for speed |
| The command line or the server | `cli/` or `amqhorad/` and their tests, their README; nothing upstream unless they need a library change |
| Docs only | The doc; keep the conventions below |

## Changing behaviour: spec first

Every change to what an operation does goes through the same steps, in order:

```mermaid
flowchart LR
  l["Lean model<br/>spec/Amqhora"] --> p["Proofs build"] --> v["spec/Vectors<br/>scenarios"] --> c["make conformance"] --> i["Dart, Go, Rust,<br/>Kotlin, Elixir, TypeScript,<br/>Blood"] --> t["cli, amqhorad<br/>if they use it"] --> doc["SPECIFICATION, READMEs, TODO"] --> k["make check"]
```

The model comes first because it is the cheapest place to be wrong: the
proofs and the generator's coverage checks find a missing case before seven
implementations copy it.

Checklist for a new operation, error code or limit (each item is easy to
miss):

1. **Lean.** `Basic.lean`: the `Error` case and its `code`, constants,
   validity functions, new `State` fields. `Tree.lean`, `Content.lean`,
   `Trash.lean` or the file of its subject: the operation as
   `runChecks (X.checks …) fun _ => effect`, with `@[checks] abbrev X.checks`
   a list of named `Check`s in the order rule of SPECIFICATION 3.3.
   `Ops.lean`: the `Op` case, `Op.apply`, `Op.checks`, `Op.name` and its
   entry in `Op.names` (`Op.mem_names` fails without it). `ProofsChecks.lean`:
   its case in `Op.keyOnlyForSealed` and in `Op.pairs` (the shared helpers
   with a proven pair that its checks contain, as `PairKind`s carrying the
   helper's arguments; `PairKind.checks` computes the checks from them). `Frame.lean`: its
   `Op.touches` (no wildcard) and its name in the `simp only` list of
   `Op.frame`. `Invariants.lean`: extend `State.wellFormed`.
2. **Proofs.** `Proofs.lean`: a case in `theorem outcome` (an existing
   `Outcome` constructor, or a new one plus a case in every theorem that
   matches on it); an operation touching neither nodes nor versions is
   `.keeps (KeepsNodes.of_frame …)`. Each `op_…Inv` in the `Proofs*.lean`
   files needs a case only if the operation touches its parts; the frame
   closes the rest. A new invariant is a field of `AllInv` (`ProofsAll.lean`).
3. **Generator.** `Vectors/Json.lean`: `opJson` (the JSON name and fields),
   `stateJson` if the dump changes. A new or changed read goes into
   `Amqhora/Reads.lean` and `readsOf` in `Vectors/Harness.lean`, and into
   every runner's check of `reads`. The slice's file in `Vectors/`:
   hand-written scenarios that hit every new error and every boundary (limit
   and limit + 1), a step failing each pair of neighbouring checks, and the
   slice's codes (`treeCodes`, `contentCodes`, …). The generator fails if a
   listed code is never produced, an `Error` case is in no slice's codes
   (unless `noSliceCode` says why), an invariant breaks after any step, a
   check is never the first failing check of a step (unless it is in
   `neverFails` or `writeOnNewFile`), or a pair of neighbouring checks is
   neither covered nor marked unreachable (`unreachable`, `neverFails` in
   `Vectors/Harness.lean`, with the reason), if a step fails a check of
   `neverFails`, if an operation's checks differ between steps, or if no step
   runs some `Op` constructor (`Op.names`). A new `neverFails` or
   `unreachable` claim needs a theorem under `AllInv` in `ProofsChecks.lean`
   that names the checks and proves they exist (`make spec-axioms` checks
   every theorem, so it needs no listing);
   a pair is exempt only through a helper listed in `Op.pairs`, never by
   names alone. A claim without a theorem must say "checked only" in its
   comment, with the reason (as `merge`'s `roots.intact` does).
   `container.encrypted` passes for the operations of
   `Op.keyOnlyForSealed`, which the generator reads.
   `make conformance` rewrites the check-order table of SPECIFICATION 3.3.
4. **Implementations.** All seven: the error code (`errors.dart`, `errors.go`,
   `error.rs`, `Errors.kt`, `error.ex`, `errors.ts`, `error.blood`), the operation with the
   same check order, the dump, and the conformance runner
   (`test/conformance_test.dart`, `conformance_test.go`,
   `tests/conformance.rs`, `ConformanceTest.kt`,
   `test/support/conformance.ex` run by `test/conformance_test.exs`,
   `test/harness.ts` run by `test/conformance/*.test.ts`,
   `src/harness.blood` run by `src/conformance_tests.blood`). If
   the command line (`cli/`) or the server (`amqhorad/`) uses the operation,
   update it and its tests. Add unit tests for
   what the conformance tests cannot reach (opening damaged files, rollback).
5. **Docs.** SPECIFICATION.md: concepts (section 2), operation table (3.1),
   error table (3.2), check order (3.3, generated), limits (R13), the status counts in
   8.6 (from the output of `make conformance`), security and privacy
   considerations (sections 9 and 10) when the change touches what they list. README.md when users see the
   change: the API tour, errors, the implementations table.
   `conformance/README.md` for new op fields or dump keys; `spec/README.md`
   for proof status; `TODO.md`.

## Rules every implementation keeps

- **A failed operation changes nothing**, and the runners check that after
  every failing step. Do all checks before the first write in a transaction.
  A caller can then retry or report without cleaning up.
- **The first failing check wins**, in the model's order. Do not reorder checks
  for convenience: the same mistake must give the same code in every
  language.
- **An operation that would change nothing succeeds and changes nothing**: no
  timestamp, no `change_count`. Apps use `change_count` for optimistic
  concurrency and merge breaks ties with it and the times, so a change that
  is none would look like a real one.
- **Error codes are identical across languages**; messages are free.
- **Names are bytes**: never normalise, trim or case-fold them. Languages
  and file systems normalise differently; only bytes compare the same
  everywhere.
- **No hidden clocks or randomness**: time, IDs and random bytes come only
  from the replaceable clock, ID source and random source; the triggers read
  none. The order of the random draws is part of the contract
  (`conformance/README.md`, "Random bytes"): rows by ID or hash, never in an
  order a query happens to give, or `make conformance-cross` fails.
- **Triggers and CHECK constraints are the second line of defence.** The
  libraries check first so that callers get an error code. `PRAGMA
  quick_check` on open also reports broken CHECK constraints as `CORRUPT`,
  except on a read-only open, where SQLite skips them.
- **Opening untrusted files** follows rules R8–R10 of SPECIFICATION.md; the schema
  comparison tolerates only `x_…` extension tables and their indexes (R12).
  A container may come from anyone, so no walk may trust the file to be
  acyclic or bounded (`chains.*` show how).

## Easy mistakes

- Changing the schema without bumping the format version. Opening compares
  a file's schema with the canonical one, comments and white space aside, so
  even an added CHECK constraint makes every existing file NOT_A_CONTAINER.
  `schema/format.lock` records the version and the hash of the normalised
  schema; `make schema-check` fails when the hash changes and the version
  does not.
- Editing a generated file (`conformance/*.json`, a schema copy, the
  check-order table, the bundled example container): the next `make check`
  overwrites or rejects it. Change the source and regenerate.
- Changing only the implementation you know. The other six then fail the
  conformance tests, or, worse, pass them while behaving differently in what
  the tests do not reach. Look at all seven.
- Iterating rows in the order SQLite returns them. It differs between
  SQLite builds and query plans; sort by ID or hash.
- Passing a check because of the setup of a test. Each check of an
  operation must be the first failing check of some generated step; the
  generator tells you which are not.
- Describing a change instead of the result in docs and comments. Write
  what the code does and why; git keeps the history.

## Conventions

- **Lean:** core library only (no Mathlib), Lean version pinned in
  `spec/lean-toolchain`. Unfold operations in proofs with the `op_cases` and
  `modifies_from` macros in `Proofs.lean`.
- **Dart:** `dart format` with page width 120 (`analysis_options.yaml`);
  `dart analyze --fatal-infos` must be clean.
- **Example app:** Flutter with Riverpod 3 (`Notifier`, `Provider`; no code
  generation), widgets from `package:material_ui` (Flutter 3.50 deprecates
  `package:flutter/material.dart`). The package's analysis excludes
  `example/`, which `make example-analyze` covers. Widget tests override
  `openerProvider` with an in-memory container. A change to the library's
  public API usually needs a look at the app.
- **Go:** `gofmt`, `go vet`; sentinel errors (`ErrNameTaken`) compared with
  `errors.Is`.
- **Rust** (`impl/rust`, `cli`, `amqhorad`, `media-types`): `cargo fmt` (`rustfmt.toml`),
  `cargo clippy -D warnings`; a broken rule of the format is
  `Error::Format`, whose `code()` is a `Code`.
- **Kotlin:** ktlint (`ktlint_official`, 120 columns, `.editorconfig`); run
  `./gradlew ktlintFormat` in `impl/kotlin`. Compiles with `allWarningsAsErrors`
  and explicit API mode; JDK 21 toolchain, bytecode for Java 17. A broken rule
  of the format is a `FormatException`, whose `code` is the code string.
  `impl/kotlin/api/amqhora.api` records the public API; update it with
  `./gradlew apiDump` when the API changes on purpose.
- **Elixir:** `mix format` (120 columns, `.formatter.exs`); compiles with
  warnings as errors. A broken rule of the format is `{:error,
  %Amqhora.Error{code: atom}}`, and every function has a `!` form that
  raises it; INVALID_ARGUMENT is an `ArgumentError`. Its C parts in
  `c_src/` (the Argon2id NIF, a SQLite extension for R10) need a C compiler.
- **TypeScript:** Prettier (120 columns, `.prettierrc.json`); `tsc --noEmit`
  strict with `erasableSyntaxOnly`, so Node runs the sources as they are. A
  broken rule of the format is an `AmqhoraError`, whose `code` is the code
  string. No runtime dependencies: `node:sqlite` and `node:crypto` only.
- **Blood:** toolchain pinned in `impl/blood/workspace.blood`; `blood check` and
  `blood lint` clean of warnings (`blood-lint.json` allows only the two
  kinds of deliberately dropped failure). Blood has no imports, so code
  outside the package writes `amqhora.X`. A broken rule of the format is an
  `amqhora.Error` of kind `.Format(code)`; `e.name()` is the code string.
  Needs Clang 16 or later (`BLOOD_CC` to name another) and SQLite from
  `impl/blood/fetch-sqlite.sh`.
- **Conformance tests:** IDs in the model are natural numbers; the tests write
  ID `n` as the UUID whose last bytes hold `n`, and `0` is the root. A step's
  `value` is a boolean for `set_deletable` and `set_writable`, text for
  `set_property`, and a number or `null` for `set_keep_copies`. Binary data
  (preview images) is hex.
- **Docs:** plain English, short sentences, British spelling (as in the
  README). Describe the format as it is, and say why where the reason is not
  obvious; mark planned parts as 📐 rather than describing history. Mermaid
  diagrams must parse (GitHub renders a broken one as an error box).
- **Cross-references:** refer to reader and writer rules as R1–R13 (parts
  of a rule as R10.1 and so on) and to implementation requirements as I1–I6;
  these IDs are stable, section numbers less so.
- **Requirement words in SPECIFICATION.md:** MUST, SHOULD and MAY in capitals
  are requirements (BCP 14, section 1.1); lowercase words only describe what
  the schema, the model or an error code already fixes. Sections 1 to 6 and
  appendix A are normative; say so when adding a section that is not. Code comments cite decisions about bytes, files and primitives as
  D1–G6; `spec/README.md`, "Not modelled", lists them.
