# CLAUDE.md

Guidance for coding agents and people working on this repository. The format
itself is defined in [SPECIFICATION.md](SPECIFICATION.md); read sections 2
(concepts) and 3 (operations, error codes, check order) before changing
behaviour. [README.md](README.md) is the user guide.

## What this repository is

Amqhora is a file format: one SQLite database holding a tree of folders and
versioned files. The repository holds the format's definition and four
implementations that must behave identically:

| Path | Role | Edit by hand? |
|---|---|---|
| `README.md` | User guide: background, install, quick start, API tour, plain SQL | Yes |
| `SPECIFICATION.md` | The format in detail: concepts, operations, errors, rules R1–R13, merging | Yes, except the schema appendix |
| `schema/amqhora-1.sql` | The canonical schema | Yes, the only place to change the schema |
| `spec/Amqhora/*.lean` | Executable Lean 4 model of every operation, invariants, proofs | Yes |
| `spec/Vectors.lean` | Generator of the conformance tests | Yes |
| `spec/ExchangeVectors.lean` | Generator of `conformance/exchange.json`: archives built byte by byte, imports as model operations | Yes |
| `conformance/*.json` | Generated tests | **No**: `make conformance` |
| `SPECIFICATION.md` appendix, `impl/dart/lib/src/schema.dart`, `impl/go/schema.sql`, `impl/rust/schema.sql`, `impl/kotlin/src/main/resources/io/github/ulbrich/amqhora/schema.sql` | Copies of the schema | **No**: `make schema-sync` |
| `impl/dart/` | Dart package (synchronous API on `package:sqlite3`) | Yes |
| `impl/dart/example/` | Amqhora Browser: Flutter app, state with Riverpod | Yes |
| `impl/dart/example/assets/example.amqhora` | The app's bundled container | **No**: `make example-container` |
| `impl/go/` | Go module (`modernc.org/sqlite`, every call takes a `context.Context`) | Yes |
| `impl/rust/` | Rust crate (`rusqlite` with bundled SQLite, synchronous API) | Yes |
| `impl/kotlin/` | Kotlin/JVM library (`sqlite-jdbc` with bundled SQLite, synchronous API) | Yes |
| `cli/` | The `amqhora` command line (Rust, `clap`), on `impl/rust`; integration tests run the binary | Yes |
| `TODO.md` | Agreed work not done yet | Yes |

The Lean model is the source of truth for behaviour; the schema for what a
valid file contains. When they and an implementation disagree, the
implementation is wrong, unless the specification is, in which case all of them
change together.

## Commands

Run from the repository root. The toolchains (Dart, Go and Flutter via
asdf; Rust via rustup, pinned in `rust-toolchain.toml`; a JDK 21 for Kotlin; Lean via elan) must be on `PATH`; `make setup` installs them and `make doctor` shows
what is found.

| Command | Use |
|---|---|
| `make check` | Everything CI checks. Run before you call any change done |
| `make spec` | Build the Lean model and check all proofs (`cd spec && lake build`) |
| `make spec-axioms` | Fails if a proof uses `sorry` |
| `make conformance` | Regenerate `conformance/` after changing the model or the generator; prints case and error-code counts |
| `make conformance-cross` | Run the four runners and compare the bytes they store (salts, nonces, ciphertexts), which the model cannot compute; part of `make check` |
| `make schema-sync` | Copy the schema into the SPECIFICATION.md appendix and the implementations |
| `make dart-test`, `make go-test`, `make rust-test`, `make kotlin-test` | One implementation's tests, conformance included |
| `make cli-test`, `make cli-lint` | The command line's tests, and its `cargo fmt --check` and clippy |
| `make cli-build`, `make cli-install`, `make cli-uninstall` | Build the command line (release), install it into `~/.cargo/bin` (or `PREFIX/bin` with `PREFIX=…`), remove it again |
| `make dart-analyze`, `make go-vet`, `make rust-lint`, `make kotlin-lint` | Formatting and static checks (`rust-lint`: `cargo fmt --check` and clippy; `kotlin-lint`: ktlint) |
| `make example-analyze`, `make example-test` | The Flutter example app; the tests also check that its bundled container is current |
| `make example-container` | Rewrite the bundled container after changing `example/lib/src/example_content.dart` |
| `make clean` | Remove build outputs and caches; the next build of the Lean model starts from scratch |

## Changing behaviour: spec first

Every change to what an operation does goes through the same steps, in order:

```mermaid
flowchart LR
  l["Lean model<br/>spec/Amqhora"] --> p["Proofs build"] --> v["Vectors.lean<br/>scenarios"] --> c["make conformance"] --> d["Dart"] --> g["Go"] --> doc["SPECIFICATION, README, TODO"] --> k["make check"]
```

Checklist for a new operation, error code or limit (each item is easy to
miss):

1. **Lean.** `Basic.lean`: the `Error` case and its `code`, constants,
   validity functions, new `State` fields. `Tree.lean`, `Content.lean` or
   `Trash.lean`: the operation, with its checks in the order rule of SPECIFICATION
   3.3. `Ops.lean`: the
   `Op` case and `Op.apply`. `Invariants.lean`: extend `State.wellFormed`.
2. **Proofs.** `Proofs.lean`: an `_ok` lemma for the new operation and a case
   in `theorem outcome` (an existing `Outcome` constructor, or a new one plus a
   case in every theorem that matches on it). New `simp only [...]` lists may
   need the new helper names.
3. **Generator.** `Vectors.lean`: `opJson` (the JSON name and fields),
   `stateJson` if the dump changes, hand-written scenarios that hit every new
   error and every boundary (limit and limit + 1), the check order against
   neighbouring errors, and the slice's codes (`treeCodes`, `contentCodes`, …). The generator fails
   if a listed code is never produced or an invariant breaks after any step.
4. **Implementations.** All four: the error code (`errors.dart`, `errors.go`,
   `error.rs`, `Errors.kt`), the operation with the same check order, the
   dump, and the conformance runner (`test/conformance_test.dart`,
   `conformance_test.go`, `tests/conformance.rs`, `ConformanceTest.kt`). If
   the command line (`cli/`) uses the operation, update it and its tests. Add unit tests for
   what the conformance tests cannot reach (opening damaged files, rollback).
5. **Docs.** SPECIFICATION.md: concepts (section 2), operation table (3.1),
   error table (3.2), check order (3.3), limits (R13), the status counts in
   8.6 (from the output of `make conformance`). README.md when users see the
   change: the API tour, errors, the implementations table.
   `conformance/README.md` for new op fields or dump keys; `spec/README.md`
   for proof status; `TODO.md`.

## Rules every implementation keeps

- **A failed operation changes nothing**, and the runners check that after
  every failing step. Do all checks before the first write in a transaction.
- **The first failing check wins**, in the model's order. Do not reorder checks
  for convenience.
- **An operation that would change nothing succeeds and changes nothing**: no
  timestamp, no `change_count`.
- **Error codes are identical across languages**; messages are free.
- **Names are bytes**: never normalise, trim or case-fold them.
- **No hidden clocks or randomness**: time, IDs and random bytes come only
  from the replaceable clock, ID source and random source; the triggers read
  none. The order of the random draws is part of the contract
  (`conformance/README.md`, "Random bytes"): rows by ID or hash, never in an
  order a query happens to give.
- **Triggers and CHECK constraints are the second line of defence.** The
  libraries check first so that callers get an error code. `PRAGMA
  quick_check` on open also reports broken CHECK constraints as `CORRUPT`.
- **Opening untrusted files** follows rules R8–R10 of SPECIFICATION.md; the schema
  comparison tolerates only `x_…` extension tables and their indexes (R12).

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
- **Rust:** `cargo fmt` (`rustfmt.toml`), `cargo clippy -D warnings`; a broken
  rule of the format is `Error::Format`, whose `code()` is a `Code`.
- **Kotlin:** ktlint (`ktlint_official`, 120 columns, `.editorconfig`); run
  `./gradlew ktlintFormat` in `impl/kotlin`. Compiles with `allWarningsAsErrors`
  and explicit API mode; JDK 21 toolchain, bytecode for Java 17. A broken rule
  of the format is a `FormatException`, whose `code` is the code string.
- **Conformance tests:** IDs in the model are natural numbers; the tests write
  ID `n` as the UUID whose last bytes hold `n`, and `0` is the root. A step's
  `value` is a boolean for `set_deletable` and `set_writable`, text for
  `set_property`, and a number or `null` for `set_keep_copies`. Binary data
  (preview images) is hex.
- **Docs:** plain English, short sentences, British spelling (as in the
  README). Describe the format as it is; mark planned parts as 📐 rather than
  describing history. Mermaid diagrams must parse (GitHub renders a broken one
  as an error box).
- **Cross-references:** refer to reader and writer rules as R1–R13 and to
  implementation requirements as I1–I6; these IDs are stable, section numbers
  less so.
