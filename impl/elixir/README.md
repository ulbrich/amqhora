# amqhora (Elixir)

The Elixir implementation of [Amqhora](../../README.md): one SQLite
database that holds a tree of folders and versioned files. The format is
defined in [SPECIFICATION.md](../../SPECIFICATION.md).

## Install

```elixir
def deps do
  [
    {:amqhora, path: "path/to/amqhora/impl/elixir"},
    # only for Ecto on a container's file (below)
    {:ecto_sqlite3, "== 0.27.0"}
  ]
end
```

The package is not on Hex yet, so an app depends on a checkout of this
repository. It needs Elixir 1.20 and Erlang/OTP 29 (`.tool-versions` pins
the exact versions, which `make setup` installs with asdf). SQLite is
[exqlite](https://hex.pm/packages/exqlite) 0.44.0 with its bundled SQLite
3.55.0, the driver under `ecto_sqlite3`, so that an app can reach the
container's file through Ecto with the same copy of SQLite (which the format
requires of two connections in one process). The cryptography is Erlang's
`:crypto` (OpenSSL): HMAC, HKDF, ChaCha20-Poly1305 with HChaCha20 written in
Elixir for XChaCha20-Poly1305, and Ed25519, with the strict rule of
verification (SPECIFICATION 2.10) checked in Elixir first. Erlang has no
Argon2id, so the library has one NIF: the reference implementation of
Argon2id (`c_src/argon2`, CC0 1.0 or Apache 2.0), built by `mix compile`
through `elixir_make` and run on a dirty CPU scheduler. exqlite offers
neither `sqlite3_db_config` nor `sqlite3_limit`, so a small SQLite extension
(`c_src/amqhora_sqlite.c`, built with the NIF against exqlite's own
`sqlite3.h`) sets them on every connection the library opens, the app's and
Ecto's included: defensive mode, at most 256 MiB in a value and 1 MiB of SQL
(R10), and double-quoted strings as the other libraries' SQLite reads them
(exqlite builds SQLite without them). Building the library therefore needs a
C compiler.

## Quick start

```elixir
root = Amqhora.ID.root()
{:ok, c} = Amqhora.create("notes.amqhora") # Amqhora.open/2 for an existing file, ":memory:" for one in memory

{:ok, docs} = Amqhora.create_folder(c, root, "Docs")

{:ok, readme} =
  Amqhora.create_file(c, docs, "readme.md",
    content: "# Notes", # the first version, "1"
    media_type: "text/markdown",
    comment: "First draft",
    author: "Jane Doe"
  )

{:ok, %{head: v1}} = Amqhora.node(c, readme)
:ok = Amqhora.set_keep_copies(c, readme, :all) # a new file keeps 3 previous versions per branch
{:ok, _} = Amqhora.write(c, readme, "# Notes\n\nMilk.") # "2", text/markdown like "1"
:ok = Amqhora.set_head(c, readme, v1) # back to "1"
{:ok, _} = Amqhora.write(c, readme, "# Ideas") # a branch: "1.1.1"
{:ok, versions} = Amqhora.versions(c, readme) # oldest first

:ok = Amqhora.Trash.delete(c, docs) # to the trash, with everything in it
:ok = Amqhora.Trash.restore(c, docs)

:ok = Amqhora.NodeProperties.set(c, readme, "purpose", "Shopping notes.")
{:ok, hits} = Amqhora.Search.query(c, "shopping", 10)

{:error, %Amqhora.Error{code: :name_taken}} = Amqhora.create_folder(c, root, "Docs")
:ok = Amqhora.close(c)
```

Content is a binary, or a source read without holding the content in
memory: `{:stream, enumerable}` (binaries or iodata of any size),
`{:file, path}` or `{:io, device}`. `create_file` with `content:` makes the
file and its first version in one transaction; without it, the file has no
content yet. Without `media_type:`, a version gets the media type of the
file's current one (`application/octet-stream` for the first).

A write from a source runs its checks before it reads the first piece, then
reads the source in the caller's process and stages it chunk by chunk in a
temporary table of the container's connection, one call of the container per
chunk, so that other calls run meanwhile; then it runs the checks again and
makes the version in one transaction. Sealed content is staged sealed with a
throw-away key. An `Amqhora.Error`, `Amqhora.ContentChangedError` or
`File.Error` of the source becomes the write's error; any other exception of
the source is raised again. Either way nothing is written, and the staged
chunks go, also when the writing process dies.

`Amqhora.stream/3` reads content chunk by chunk, each chunk in its own read
transaction. `Amqhora.read_transaction/2` runs a function in one read
transaction: every call of the container from it sees the same state, other
processes' calls wait until it returns, and a write from it raises
`ArgumentError`.

```elixir
{:ok, _} = Amqhora.write(c, readme, {:file, "notes.md"})
{:ok, stream} = Amqhora.stream(c, readme) # a lazy Stream of binaries
{:ok, {node, versions}} =
  Amqhora.read_transaction(c, fn -> {Amqhora.node!(c, readme), Amqhora.versions!(c, readme)} end)
```

## API

Every function takes a container and returns `{:ok, value}`, `:ok` or
`{:error, exception}`; each also has a `!` form (`Amqhora.read!/2`,
`Amqhora.Trash.delete!/2`, …) that returns the value and raises the
exception (`Amqhora.CallbackError` for a write whose `:transaction` callback
returned `{:error, reason}`). Unknown options raise `ArgumentError`. IDs are 16-byte binaries (`Amqhora.ID`, which also
parses and prints the text form); names are UTF-8 binaries, compared as
bytes. The tree, content and versions are in `Amqhora`: `create`, `open`,
`close`, `info`, `node`, `root`, `children`, `all_children`, `node_at`,
`path_of`, `role`, `create_folder`, `create_file`, `rename`, `move`,
`move_as`, `copy`, `set_writable`, `set_deletable`, `write`, `read`,
`read_version`, `read_range`, `stream`, `version`, `versions`, `set_head`,
`revert`, `set_keep_copies`, `read_transaction`, `merge` and
`open_app_connection`. The groups of the API are modules of their own:

| Module | What it does |
|---|---|
| `Amqhora.Trash` | Soft delete, restore, purge and empty, of nodes and of single versions |
| `Amqhora.Properties`, `Amqhora.NodeProperties` | Key-value text on the container and on single nodes |
| `Amqhora.Extensions` | The register of the app's tables (`extension_tables`) |
| `Amqhora.Encryption` | Passwords and keys, unlock and lock, sealing (also single values of the app's tables), rekeying |
| `Amqhora.Signatures` | Ed25519 signatures of versions and of the container |
| `Amqhora.Previews` | Preview images of nodes and of the container |
| `Amqhora.Search` | The full-text index `cache_search` |
| `Amqhora.Exchange` | Export to and import from ZIP, SQLite Archive and folders |
| `Amqhora.Maintenance` | `check`, `repair`, `compact`, `collect_garbage`, `clean_copy` |
| `Amqhora.Testing` | Fixed clock, IDs, random bytes and Argon2id cost; the canonical dump |

`Amqhora.read_only?/1` and `Amqhora.closed?/1` tell how a container stands.
The format's constants are functions: `Amqhora.application_id/0`,
`format_version/0`, `schema_version/0`, `package_version/0`,
`default_chunk_size/0`, `max_chunk_size/0`, `default_keep_copies/0`,
`Amqhora.Encryption.default_argon2_memory_kib/0` and
`default_argon2_passes/0`, `Amqhora.Previews.min_px/0` and `max_px/0`,
`Amqhora.Search.default_limit/0` and `max_limit/0`, and the recommended
property keys `Amqhora.Properties.well_known_keys/0`.

`Amqhora.merge/2` merges another copy of the same container into one and
returns the conflicts it fixed (SPECIFICATION 6).

`sealing:` of `write` and `create_file` is `:like_current` by default: a
new version is sealed like the file's current one, so a write over sealed
content needs the key (`:locked` otherwise) and stores it plain only with
`sealing: :plain`. `Amqhora.Exchange.import_from/5` imports a folder, ZIP
file or SQLite Archive in one transaction, all of it or nothing; a file
whose name is taken fails with `:name_taken`, unless `update_existing:
true` lets the entry give that file a new version, exactly as `write`
does. It returns the number of files created or updated.

An open container is a process that owns the SQLite connection: every call
runs in it, one at a time, so a container may be shared between processes.
It closes when the process that opened it exits.

## Errors

A broken rule of the format is `{:error, %Amqhora.Error{code: code}}`, with
the code of SPECIFICATION 3.2 as a snake_case atom (`:name_taken`);
`Amqhora.Error.code_string/1` gives the spelling every language shares
(`"NAME_TAKEN"`). A failed operation changes nothing. Errors that are not
about the format are `Amqhora.SQLiteError` (a busy or full database),
`File.Error`, `Amqhora.ClosedError`, and for exchange
`Amqhora.DamagedArchiveError`, `Amqhora.UnportableNameError` and
`Amqhora.TooLargeForZipError`; a reader whose content went raises
`Amqhora.ContentChangedError`, and a signature whose container changed
while it was made is `Amqhora.SignedChangedError` (sign again). A misuse
of the API (a value of the wrong type, a refused statement in a write's
callback) raises `ArgumentError`, the form INVALID_ARGUMENT takes in
Elixir.

`Amqhora.open(path, read_only: true)` opens a file for reading only:
SQLite's read-only mode and `query_only`, so every write fails with
`Amqhora.SQLiteError` (`Amqhora.SQLiteError.read_only?/1` is true) before
its own checks, and the file is never written. A streamed write fails so
before it reads its source, an import before it checks its destination or
reads its archive or folder; `compact` and `Amqhora.Search.drop/1` fail
like any other write. `Amqhora.Search.query/3` works: it keeps its index in
a temporary database of its own instead of the file's `cache_search`,
closed with the container.
A container opened read-only passes `open` even with a row that breaks a
CHECK constraint, because SQLite checks them only on a connection that may
write (R10). Every read checks the values it decodes against the schema
instead and gives `:corrupt` for one outside a column's domain, as does a
merge for such a value in the other copy.

## Your own tables and SQL

`Amqhora.open_app_connection(c)` opens the app's own exqlite connection on
the container's file, for its tables `x_<vendor>_<name>` (rule R12), with
foreign keys on, `trusted_schema` off and a busy timeout of 5 s; read-only
if the container is, and then `wal: true` is an `ArgumentError`, as is a
container in memory. `wal: true` puts the file in WAL mode until the last
connection closes. Close it with `Exqlite.Sqlite3.close/1` before the
container. A file operation and the app's SQL are two transactions and
cannot commit together.

Encryption covers files, not the app's rows. `Amqhora.Encryption.seal_value/5`
seals a single value for its place in the app's table, and `open_value/5`
opens it; the password and the data key stay in the library, and a rekey by
any program that uses an Amqhora library seals the value again. The table is
`STRICT` with a primary key, the column a `BLOB`. Seal and store in one write
transaction of the app's connection (`BEGIN IMMEDIATE`), so that no rekey
comes between them:

```elixir
{:ok, body} = Amqhora.Encryption.seal_value(c, "x_acme_notes", "body", [{:blob, id}], "secret")
```

Rows that must commit with a new version go through the `:transaction`
option of `write` and `create_file`:

```elixir
Amqhora.write(c, file, content,
  transaction: fn tx ->
    Amqhora.WriteTx.execute!(tx, "INSERT INTO x_acme_log(version, note) VALUES (?, ?)", [
      {:blob, tx.version},
      "saved"
    ])
  end
)
```

`Amqhora.WriteTx.execute(tx, sql, values)` runs exactly one statement in
the write's transaction and returns `{:ok, rows_changed}` (0 for a query),
or `{:error, %Amqhora.SQLiteError{}}` for a broken constraint. It may read
the ordinary tables of `main` except the search index (`cache_search` and
`cache_search_…`) and write only `x_…` and other `cache_…` tables; no
view, virtual table, table of `temp`, recursive query, PRAGMA, ATTACH,
DETACH, EXPLAIN, VACUUM, schema change, transaction or savepoint; no NUL,
no empty statement first, nothing but white space and comments after the
statement; positional parameters only (`?`, `?NNN`) with exactly as many
values, each `nil`, an integer of 64 bits, a float, a boolean, valid UTF-8
text or `{:blob, binary}`. Anything else raises `ArgumentError` before it
runs, and so does a statement SQLite cannot compile (a syntax error, a
missing table).

A statement that fails, refused or failed in SQLite (a broken constraint,
`RAISE(ABORT)` in a trigger, a full disk), fails the whole write, even if
the callback rescues the exception of `execute!/3` or ignores the
`{:error, _}` of `execute/3`: every further statement raises
`ArgumentError` without running, and the write rolls back and fails with
the error of the first statement that failed (`{:error,
%Amqhora.SQLiteError{}}`, or the `ArgumentError` raised), whatever the
callback returns or raises. SQLite undoes only the failed statement, so a
callback that carried on would otherwise commit the version with part of
its rows. Write a statement whose failure you expect so that it does not
fail: `INSERT … ON CONFLICT DO NOTHING` or `DO UPDATE`. A table the
callback needs is created beforehand on the app's own connection, as the
callback cannot change the schema.

The callback must not call its container: such a call raises
`ArgumentError`, and the write fails with it. The callback returns
`{:error, reason}` to roll the write back (the write then returns
`{:error, reason}`); an exception it raises rolls back and is raised in
the caller. `Amqhora.WriteTx.set_keep_copies/3` runs `set_keep_copies` in
the same transaction. It follows the same rule as a statement: any error
of it, a failed check (`{:error, %Amqhora.Error{code: :not_found}}`)
included, fails the whole write with the first error even if the callback
ignores it, and after an earlier error it is refused.

exqlite's authorizer refuses by kind of action, not by table, so the
library checks the tables of a statement in its program: it compiles the
statement as `EXPLAIN` under the authorizer and reads the root pages of
`OpenRead`, `OpenWrite`, `ReopenIdx` and `Clear` and the opcodes of virtual
tables, whose meaning has not changed since SQLite 3.8 (the tests'
statements give the same tables on SQLite 3.54 and 3.55). `EXPLAIN` lists
the programs of the triggers a statement fires as well, so a trigger the
app added to its own tables is held to the same line (and the next `open`
refuses such a file anyway, R9). Views are found by name among the
statement's tokens.

## Ecto

`Amqhora.Ecto` puts a repo of `ecto_sqlite3` on a container's file, for the
app's tables, its migrations and queries that join them with the core
tables:

```elixir
defmodule MyApp.Repo do
  use Amqhora.Ecto.Repo, otp_app: :my_app
end

{:ok, c} = Amqhora.create("notes.amqhora")
{:ok, _} = MyApp.Repo.start_link(database: "notes.amqhora")
```

`use Amqhora.Ecto.Repo` defines an `Ecto.Repo` whose `init/2` passes the
configuration through `Amqhora.Ecto.repo_config/2`, which overrides what
would break a container:

| Default of Ecto or `ecto_sqlite3` | Why it breaks a container | On a container |
|---|---|---|
| `journal_mode: :wal` | a closed container is one file (R6) | `:delete`; `wal: true` switches and reads on every new connection, so that the container's `close` does not switch back under the pool |
| `auto_vacuum: :none` on every connection | the next `VACUUM` makes it permanent (R5) | `:incremental` |
| table `schema_migrations` | not `x_…`: the next `open` fails (R9, R12) | `migration_source: "x_ecto_schema_migrations"` |
| `:binary_id` and `Ecto.UUID` stored as text | never equal a container's 16-byte IDs | `binary_id_type` and `uuid_type` `:binary` (BLOB columns); keys as `Amqhora.Ecto.ID` |
| `mode: [:readwrite, :create]` | an empty file is not a container | `:readwrite`; `read_only: true` for `:readonly` with `query_only` |

Foreign keys are on (R3), `trusted_schema` off (R4) whatever
`custom_pragmas` say, and the busy timeout 5 s unless `busy_timeout:` sets
another. Another value for `foreign_keys` or `auto_vacuum`, and any
`journal_mode` or `mode` (use `wal:` and `read_only:`), is an
`ArgumentError`, and so are a container in memory and a `migration_source`
that is not a name for an extension table.

`ecto_sqlite3` binds `:binary_id` and `Ecto.UUID` values as TEXT even with
`binary_id_type: :binary`, so a key that is compared with a container's
IDs, such as a foreign key to `nodes(id)`, must be an `Amqhora.Ecto.ID`
(16-byte BLOB, the library's IDs). `use Amqhora.Ecto.Schema` sets it for
the primary key (a new UUIDv7 on insert) and `belongs_to`, and
`Amqhora.Ecto.UnixMillis` (a `DateTime` stored as milliseconds, as the
container stores times) for `timestamps/1`:

```elixir
defmodule MyApp.Repo.Migrations.Notes do
  use Ecto.Migration
  import Amqhora.Ecto.Migration

  def change do
    create table(:x_myapp_notes, primary_key: false) do
      add :id, :binary, primary_key: true
      add :node_id, references(:nodes, type: :binary, on_delete: :delete_all), null: false
      add :text, :text
      timestamps(type: :integer)
    end

    register_table(:x_myapp_notes, "Notes on files: one row per note", owner: "MyApp")
    register_table(:x_ecto_schema_migrations, "Ecto's migrations of MyApp", owner: "MyApp")
  end
end

defmodule MyApp.Note do
  use Amqhora.Ecto.Schema

  schema "x_myapp_notes" do
    belongs_to :node, Amqhora.Ecto.Node
    field :text, :string
    timestamps()
  end
end

MyApp.Repo.insert!(%MyApp.Note{node_id: file, text: "Buy milk"})
```

`register_table/3` registers a table in `extension_tables` from a
migration (and removes the entry when the migration is rolled back). A
foreign key to a core table refers to its primary key and deletes with it
(`on_delete: :delete_all`), so the rows go with their file;
`Amqhora.Maintenance.check/1` reports one that does not, and a table that
is not registered: run it in a test after the migrations.

`Amqhora.Ecto.Node`, `Amqhora.Ecto.Version`, `Amqhora.Ecto.NodeProperty`,
`Amqhora.Ecto.ContainerProperty` and `Amqhora.Ecto.ExtensionTable` are
schemas of the core tables, for reading. The library writes them; a write
through Ecto skips its checks, and only the schema's triggers and CHECK
constraints guard them.

exqlite closes a connection with `sqlite3_close_v2`: a connection of the
pool keeps the file open until the statements of the queries that ran on it
are garbage. Stop the repo, and let those go, before the container's last
`close`, which switches a file in WAL mode back to `DELETE` only when no
other connection has it open.

## Tests

```sh
make elixir-test   # the tests, the conformance tests included
make elixir-lint   # mix format --check-formatted, compile with warnings as errors
```

`test/conformance_test.exs` runs every case of `conformance/*.json`
(`test/support/conformance.ex`); every file must pass in full.
`AMQHORA_RAW_DUMP_DIR` writes each case's raw dump, which
`scripts/conformance-cross.sh` compares with the other libraries'.
`mix test --cover` (and `make coverage`) measures line coverage with Mix's
cover; with `AMQHORA_LCOV` set, `test/support/cover_lcov.ex` also writes an
LCOV report. The
other files in `test/` are unit tests of what the conformance tests cannot
reach: damaged files, every statement of an operation failing in turn
(`test/faults_test.exs`, through a hook of `Amqhora.DB`), read-only open,
streamed writes, the write callback, the app's connection and Ecto.

## Working on this library

Code is split by subject, as in the other libraries: `state.ex`,
`schema.ex` and `container.ex` (open, create, close, R8–R10, the
container's process), `tree.ex`, `content.ex`, `streaming.ex` (reading in
chunks), `stream_write.ex` and `staging.ex` (writing from a source),
`bang.ex` (the `!` functions), `trash.ex`, `copy.ex`, `encryption.ex`,
`keys.ex`, `wrappings.ex`, `kdf_params.ex`, `sealing.ex`, `reseal.ex`,
`crypto.ex` and `native.ex` (the Argon2id NIF), `signatures.ex`,
`properties.ex`, `node_properties.ex`, `extensions.ex`, `search.ex`,
`previews.ex`, `exchange.ex` with `zip.ex`, `merge.ex`, `maintenance.ex`,
`write_tx.ex` (the write callback), `app_connection.ex`, `ecto.ex`,
`db.ex` (the layer over exqlite, which loads the SQLite extension),
`error.ex` and `exchange_errors.ex`, `validation.ex`, `rows.ex` (nodes and
versions from their rows), `domain.ex` (the schema's CHECK constraints,
applied to the rows a read decodes), `id.ex` and `testing.ex` (the
canonical dump); `node.ex`, `version.ex`, `info.ex`, `key_info.ex` and
`problem.ex` hold the structs the API returns. `schema.sql` is a copy of
`schema/amqhora-1.sql` that `make schema-sync` writes: change the
canonical schema, never the copy. Formatting is `mix format`; the code
compiles without warnings.

## Why this library has C code

Two small pieces of C sit in `c_src/`, both for things that neither Erlang
nor exqlite offers. Both are kept on purpose; this is why.

**Argon2id** (`c_src/amqhora_nif.c` and the reference implementation in
`c_src/argon2`) derives the key of a password. Erlang's `:crypto` has no
Argon2id, though the OpenSSL under it has, and Argon2id written in Elixir
would take far too long to open a file. The package `argon2_elixir` would
replace our copy of the same reference code, but it takes the memory cost
only as a power of two (its `m_cost` is the base-2 logarithm of the KiB),
while the format allows any amount from 8 KiB to 1 GiB: Elixir could then
not open a container whose password was set up with, say, 50,000 KiB. It is
a C NIF as well, so it would not spare anyone a compiler. The NIF runs on a
dirty CPU scheduler, so a slow derivation does not block the BEAM.

**A SQLite extension** (`c_src/amqhora_sqlite.c`) that every connection
of the library loads before it reads the file: the container's own, the
read-only ones, the app's connection, an Ecto repo's and those of
archives. It turns on defensive mode and the limits of R10, and lets
SQLite read a double-quoted word that names no column as a string, as the
SQLite of the other libraries does. exqlite has no call for
`sqlite3_db_config` or `sqlite3_limit`, and SQLite has no PRAGMA for any
of the three. The other ways were worse:

- building exqlite from source with extra defines (`EXQLITE_SYSTEM_CFLAGS`)
  needs a compiler too, gives up exqlite's precompiled binary and changes
  the SQLite of the whole app, which a library should not impose;
- doing without loses the limits of R10 (as the Dart library does on the
  SQLite that `package:sqlite3` downloads, which hides `sqlite3_limit`) and
  defensive mode on every connection, and makes a statement with a
  double-quoted string fail in Elixir while it works in the other
  libraries.

The extension can go once exqlite offers `sqlite3_db_config` and
`sqlite3_limit`; the SQLite part is then plain Elixir.

**Rust or Zig** would not help: Rustler needs the Rust toolchain, much
larger than a C compiler, and Zigler would compile the same C. What
removes the compiler for users is shipping precompiled binaries, as
exqlite does with `cc_precompiler`, which works for C as it does for
Rust. 📐 That is planned for the first release on Hex.
