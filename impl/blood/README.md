# amqhora (Blood)

The [Blood](https://github.com/anomalyco/blood) implementation of
[Amqhora](../../README.md): one SQLite database that holds a tree of folders
and versioned files. The format is defined in
[SPECIFICATION.md](../../SPECIFICATION.md).

📐 **Experimental.** Blood is a pre-alpha language (this package is pinned to
toolchain 0.0.25 in [`workspace.blood`](workspace.blood)). The library
passes every conformance case and stores the same bytes as the other six
(`make conformance-cross`), but Blood itself, and so this package's API, may
change with any release.

## Install

You need the Blood toolchain and Clang 16 or later, which Blood compiles
through:

```sh
curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version 0.0.25
impl/blood/fetch-sqlite.sh   # SQLite 3.54.1, checked against its SHA-256
```

The installer puts the compiler in `~/.blood/bin` and changes no shell
profile; it runs on macOS 15 or later on arm64, Linux x86-64-v3 and Linux
arm64. Blood looks for `clang` on the `PATH`, or the compiler `BLOOD_CC`
names. `fetch-sqlite.sh` needs curl and unzip, and does nothing when
`vendor/sqlite` already holds the right files.

`make setup` does all of this at the version `workspace.blood` pins. Where
Clang 16 or later is missing, it installs LLVM with Homebrew if there is
one (set `BLOOD_CC` as it then says) and otherwise tells you what to
install. `make doctor` shows what it finds, and whether Blood has a release
newer than the pin: Blood is pre-alpha and releases often. `make
blood-get` runs `fetch-sqlite.sh` alone; `make blood-test` and `make
blood-lint` run it first.

The package is not published. Use it as a path dependency of a package in
the same Blood workspace, as the benchmark program in [`bench/`](bench) does.
Blood refuses a path dependency outside a workspace, and a workspace member
outside the workspace's folder, so an app outside this repository declares
a workspace in a folder that holds both:

```
Package {
    name: "myapp"
    deps: [Dep { name: "amqhora", source: .Path { path: "../amqhora/impl/blood" }, allow_ffi: true }]
}
```

`allow_ffi` is needed because the package links SQLite and a small C file
of its own. SQLite is the amalgamation that `fetch-sqlite.sh` puts in
`vendor/sqlite` (not checked in), built with FTS5 and foreign keys on: SQLite
3.54.1, the version the Rust library bundles. The cryptography is Blood's standard
library (SHA-256, HMAC, HKDF, XChaCha20-Poly1305, Argon2id, Ed25519).

The API is synchronous: every call runs to its end before it returns, a
change in one write transaction. Calls that touch the file need the
`amqhora.Native` service (`needs { amqhora.Native }`). A program provides
it, with the host, around its calls: `provide { std.sys.Host,
amqhora.Native } { … }`, as the benchmark's `main` and the tests do.

## Quick start

Blood has no imports, so names are written in full.

```blood
fn notes() needs { amqhora.Native } fails { amqhora.Error } {
    let c = amqhora.Container.create("notes.amqhora", amqhora.CreateOptions {})?
    defer c.close()
    let root = amqhora.Id.root()
    let docs = c.create_folder(root, "Docs")?
    let md = amqhora.VersionOptions { media_type: .Some("text/markdown"), comment: "First draft", author: "Jane Doe" }
    let readme = c.create_file_with_content(docs, "readme.md", false, std.bytes.of_str("# Notes"), md)? // "1"
    let v1 = c.node(readme)?.head ?? root

    c.set_keep_copies(readme, .None)? // a new file keeps 3 previous versions per branch; .None keeps all
    let _ = c.write(readme, std.bytes.of_str("# Notes\n\nMilk."), amqhora.VersionOptions {})? // "2"
    c.set_head(readme, v1)? // back to "1"
    let _ = c.write(readme, std.bytes.of_str("# Ideas"), amqhora.VersionOptions {})? // a branch: "1.1.1"
    let labels: Vec<str> = []
    for v in c.versions_of(readme)? { labels.push(v.label.clone()) }
    assert labels == ["1", "2", "1.1.1"] // oldest first

    c.soft_delete(docs)? // to the trash, with everything in it
    c.restore(docs, .None)?

    c.set_node_property(readme, "purpose", "Shopping notes.")?
    let hits = c.search("shopping", 10)?
    assert hits.len() == 1 && hits[0].path == "Docs/readme.md"

    let code = try { let _ = c.create_folder(root, "Docs")?
        "" } catch { e => e.name() }
    assert code == "NAME_TAKEN" // the same code in every language
}
```

Content is a byte slice in memory, or comes in pieces. `begin_write` and
`begin_create` run the first checks and return a `ContentWriter`: `add`
takes one piece at a time, `finish` stores the version and `abort` gives
it up. The pieces are staged chunk by chunk in a temporary table (sealed
content sealed with a throw-away key), so the content never has to fit in
memory; `finish` runs the checks again and stores the version in one
transaction. `write_from` and `create_file_from` do the same for a list of
pieces. Without `media_type`, a version gets the media type of the file's
current one (`application/octet-stream` for the first).

`sealing` chooses whether a new version is sealed: `.LikeCurrent`, the
default, seals it if the file's current version is sealed, so writing over
sealed content needs the key (`LOCKED`) rather than storing it plain; a new
file's first version is plain. `.Sealed` always seals; `.Plain` always
stores plain content, also over sealed content, and is the way to unseal a
file. `revert(file, version, options)` writes an old version again with its
media type.

## API

The operations are methods of `Container`:

| Subject | Methods |
|---|---|
| Open and close | `Container.open(path, OpenOptions { read_only, full_sync })`, `Container.create(path, CreateOptions { chunk_size, created_by, document_type, full_sync })`, `close`, the fields `info`, `read_only`, `closed`; `amqhora.MEMORY` as the path for a container in memory |
| Tree | `create_folder`, `create_sealed_folder`, `create_file`, `create_sealed_file`, `rename`, `move_to`, `move_as`, `copy_to`, `node`, `node_at`, `path_of`, `children`, `role`, `set_writable`, `set_deletable` |
| Content | `write`, `write_from`, `create_file_with_content`, `create_file_from`, `begin_write`, `begin_create` (a `ContentWriter`: `add`, `finish`, `abort`), `read`, `open_reader` (a `ContentReader`: `len`, `next_chunk`, `read_all`), `version_by_id`, `versions_of`, `set_head`, `revert`, `set_keep_copies` |
| Trash | `soft_delete`, `restore`, `purge`, `is_in_trash`, `delete_version`, `restore_version`, `empty_trash` |
| Properties and extensions | `property`, `properties`, `set_property`, `remove_property`, `node_property`, `node_properties`, `set_node_property`, `remove_node_property`, `register_extension`, `extensions`, `remove_extension` |
| Search | `search`, `refresh_search`, `drop_search` |
| Encryption | `add_password`, `add_key`, `unlock`, `unlock_with_key`, `lock`, `is_unlocked`, `seal_node`, `rekey_with_password`, `rekey_with_key`, `remove_key`, `keys`, `seal_value`, `open_value` |
| Previews | `set_preview`, `preview`, `previews`, `preview_image_of`, `use_as_container_preview`, `remove_previews` |
| Signatures | `sign_version`, `sign_container` (with an `ed25519_signer(seed)`), `signatures`, `signatures_of`, `verify` |
| Exchange | `export_to(path, ArchiveFormat.Zip / .Sqlar / .Folder, from)`, `import_from(path, format, ImportOptions { … })`, `clean_copy` |
| Merge | `merge(other)`: a list of `Conflict`s |
| Maintenance | `check`, `repair`, `collect_garbage`, `compact` |
| Your own tables | `write_with`, `create_file_with`, `write_from_with`, `create_file_from_with`, `ContentWriter.finish_with`, `open_app_connection` (an `AppConnection`: `exec`, `run`, `rows`, `value`, `close`) |
| Tests | `amqhora.create_container_with(path, options, sources)` and `open_container_with`, with a `Sources` whose fields fix the clock (`fixed_now`), the IDs and random bytes, and the Argon2id cost; `dump` and `raw_dump` |

IDs are `Id` values (UUIDs; `Id.parse`, `uuid`, `hex`); `Id.root()` is
the root folder. Times are milliseconds since the epoch. Values bound to
SQL are `amqhora.Val`, built with `txt`, `blob`, `idv`, `flag` and the
`_opt` forms for `Option`s. Functions that are public but not listed here
(`begin`, `apply_write`, `check_*`, `version`, `Db`, …) are internals that
Blood's package visibility cannot hide from the conformance runner; do not
rely on them.

`read_only` opens the file in SQLite's read-only mode with `PRAGMA
query_only` on: every change fails with SQLite's read-only error before its
own checks. `search` still works, with its index in a temporary database of
its own instead of the file's `cache_search`. The file is never written
(rule R6), and every read checks the values it takes from a row against the
schema's constraints, since SQLite skips CHECK constraints on a read-only
connection (rule R10).

## Errors

Every failure is an `amqhora.Error` with a `kind` and a `message`. A broken
rule of the format is `kind: .Format(code)`, and `e.name()` gives the code
as every library spells it (`"NAME_TAKEN"`). The errors SPECIFICATION 3.2
leaves without a code are kinds of their own: `.InvalidArgument`,
`.DamagedArchive`, `.UnportableName`, `.TooLargeForZip`, `.ContentChanged`,
`.SignedChanged`, `.Closed`, `.Io`, and `.Sqlite(code)` for a failure of
SQLite the format does not name, such as a full disk. A failed operation
changes nothing.

## Your own tables and SQL

Rows of the app's own tables (`x_<vendor>_<name>`, rule R12) that belong to
a new version are written in the version's own transaction, by a callback:

```blood
let v = c.write_with(file, data, amqhora.VersionOptions {}) { tx =>
    let _ = tx.execute("INSERT INTO x_acme_log (version) VALUES (?)", [amqhora.idv(tx.version)])?
    tx.set_keep_copies(tx.file, .Some(10))?
}?
```

`execute` runs exactly one statement with positional values (`?`, `?NNN`)
and returns the number of rows it changed. While it compiles and runs,
SQLite's authorizer holds it to the line every library draws: it may read
the ordinary tables of the main database, except the search index, and write
only the app's own `x_…` and `cache_…` tables; no PRAGMA, ATTACH,
transaction, schema change, virtual table or recursive query, and no
EXPLAIN or VACUUM. The rest is checked around the compilation: exactly one
statement (no NUL, nothing but white space and comments after it),
positional parameters only, exactly as many values as it takes, text as
valid UTF-8. A refused statement, and one that does not compile, is an
`.InvalidArgument`. The first call that fails, refused or failed in SQLite,
fails the whole write with its error, even if the callback catches it, and
every later call is refused; write a statement whose failure you expect so
that it does not fail (`INSERT … ON CONFLICT DO NOTHING`). If the callback
itself fails, the write fails with that failure and nothing is stored. The
callback cannot call its container, which the write holds while it runs.

`c.open_app_connection(wal)` opens a second connection on the file, with
foreign keys on, `trusted_schema` off and a busy wait of 5 s, for the app's
own SQL: `exec` for SQL text, `run`, `rows` and `value` for one statement
with values. It is read-only for a read-only container. `wal` puts the file
in WAL mode until the last connection closes; a container in memory has no
connection to open, and a read-only one refuses WAL. A file operation and
the app's SQL are two transactions and cannot commit together: rows that
must commit with a version go through the callback.

Encryption covers files, not the app's rows. `seal_value` seals a single
value for its place in the app's table, and `open_value` opens it; the
password and the data key stay in the library, and a rekey by any program
that uses an Amqhora library seals the value again. The table is `STRICT`
with a primary key, the column a `BLOB`. Seal and store in one write
transaction of the app's connection (`BEGIN IMMEDIATE`), so that no rekey
comes between them.

## Tests

```sh
make blood-test   # every unit test and the thirteen conformance files
make blood-lint   # blood check of the library and the benchmark, and blood lint
```

`src/conformance_tests.blood` runs the generated cases of
[`conformance/`](../../conformance) through `src/harness.blood`,
`src/open_harness.blood` and `src/merge_harness.blood`;
`AMQHORA_RAW_DUMP_DIR` makes it write the raw dumps that
`make conformance-cross` compares with the other libraries byte for byte.
The other `*_tests.blood` files cover what the cases cannot reach: the
guard of the write callback (the cases of Rust's and TypeScript's tests),
the app's connection, every statement of 22 operations failing in turn
(`fault_tests.blood`), the cryptography against `conformance/crypto.json`,
and opening damaged files.

`blood-lint.json`, beside `workspace.blood`, allows two of `blood lint`'s
warnings, `silent_catch` and `empty_catch_swallow`: the library drops a
failure on purpose where the other libraries do too, such as a rollback
after a failure that is already being reported, or a stage that is deleted
when the write gave up.

## How it is built

- **SQLite through C.** `csrc/amqhora_native.c` is a thin layer over
  SQLite's C API with the `amq_` names `src/native.blood` declares, plus
  what Blood cannot give a C callback: SQLite's authorizer for the write
  callback and a busy handler that waits in steps of 20 µs to 1 ms. Both
  keep their state in one allocation per connection, so any number of
  containers can be open at once.
- **Inflate and ZIP of its own.** `src/inflate.blood` is a streaming
  DEFLATE decoder. Blood's standard library deflates whole buffers only, so
  a ZIP export deflates content of up to 16 MiB in memory (and stores it
  when that is not smaller) and stores larger content as it reads it, so
  that memory stays bounded. It never writes ZIP64.
- **Ed25519 strictness.** Verification follows libsodium. It first applies
  libsodium's checks (S below L, A canonical and not of small order, R not
  of small order, which `std.crypto` accepts), then asks `std.crypto`,
  whose yes is final.
  `std.crypto` refuses a key of mixed order, which libsodium accepts, so a
  no is decided by a verifier of its own (`src/ed25519.blood`).
- **Folder import** walks the folder with `lstat` and refuses a link, as
  every library does; each file is read in pieces of at most 1 MiB.
- **Merge** keys its maps by IDs and hashes written in hex. They come from
  the two containers, and Blood's `Map` takes no random seed, so a hostile
  container could make a merge's lookups slow; it cannot make one wrong.
- **Speed.** `make bench` runs the same workloads on all seven libraries
  ([`bench/README.md`](../../bench/README.md)); the program is
  [`bench/src/main.blood`](bench/src/main.blood), built with `--release`
  by the repository's `bench/blood/build.sh`. The last full run in `bench/results.md` has
  no Blood column yet.
