# amqhora (command line)

`amqhora` lists, reads and writes the folders and versioned files of an
[Amqhora](../README.md) container from a shell. It is built on the
[Rust library](../impl/rust/README.md) and is not part of it.

## Install

From the repository root:

```sh
make cli-install                     # into ~/.cargo/bin
make cli-install PREFIX=/usr/local   # into /usr/local/bin
make cli-build                       # only build: cli/target/release/amqhora
make cli-uninstall                   # remove it again (same PREFIX)
```

`make cli-install` runs `cargo install --locked --path cli`, so the versions in
`cli/Cargo.lock` are used.

It needs the Rust toolchain of `rust-toolchain.toml` and a C compiler (SQLite
is compiled in).

## Shell completion

```sh
source <(amqhora completion bash)        # bash, this session (needs bash-completion)
source <(amqhora completion zsh)         # zsh, this session
amqhora completion fish | source         # fish, this session
amqhora completion powershell | Out-String | Invoke-Expression
```

To load it in every new session, write the script to your shell's completion
directory once, e.g. `amqhora completion zsh > "${fpath[1]}/_amqhora"`;
`amqhora completion SHELL --help` gives the place for each shell on Linux and
macOS.

## Usage

```sh
export AMQHORA_FILE=notes.amqhora
amqhora init --document-type application/x-notes
amqhora mkdir -p /Docs/Drafts
amqhora cp -m "First draft" host:draft.md /Docs/readme.md
amqhora cp -m "Second draft" host:draft.md /Docs/readme.md   # a new version
amqhora ls -l /Docs
amqhora cat /Docs/readme.md | less
tar c src | amqhora cp --type application/x-tar host:- /Backups/src.tar
amqhora cp -r /Docs host:docs-copy
amqhora rm -r /Docs/Drafts                                   # to the trash
```

`-f/--file PATH` names the container; give it before the command
(`amqhora -f notes.amqhora ls`), because `rm -f` and `cp -f` have their own `-f`. Without it
the container is `AMQHORA_FILE`; with neither, it is a usage error.
`amqhora --help` and `amqhora COMMAND --help` describe every option.

| Variable | Meaning |
|---|---|
| `AMQHORA_FILE` | The container, if `-f/--file` is not given |
| `AMQHORA_AUTHOR` | The author of the versions `cp` writes, if `--author` is not given; else none |

## Paths

Paths inside the container are `/`-separated from the root, as the library's
`node_at` reads them: a leading `/` is optional, empty parts are skipped, and
`/` or the empty path is the root. A name cannot contain `/`, so nothing is
escaped. Names are bytes: they are never normalised, trimmed or case-folded,
so `é` written as one code point and as two are different names. Nodes in the
trash are not found by path; `ls -a` shows them.

### Locations

`cp` copies between locations, as `scp` does:

- A plain path is in the container.
- `host:PATH` is on the local file system, relative to the current directory.
  `~` is not expanded (the shell does that only at the start of a word), and
  Windows paths such as `host:C:\x` work. `host:-` is stdin as a source and
  stdout as a destination.
- A path argument that starts with `^[A-Za-z][A-Za-z0-9+.-]*:` is a location
  prefix. Only `host:` is known; any other, such as `server:`, is a usage
  error. Later prefixes (other machines over ssh, for example) will use this.
- A container path whose first name looks like a prefix starts with `/`:
  `/host:notes` is the file `host:notes` in the root, and `/a:b` the file
  `a:b`.

The other commands work on container paths only; a `host:` path there is a
usage error. `mv` between `host:` and the container is 📐.

## Commands

| Command | What it does |
|---|---|
| `init` | Creates the container; fails if the file exists. `--chunk-size`, `--document-type`, `--created-by` (default `amqhora-cli <version>`) |
| `info` | ID, format version, creation time and creator, document type, chunk size, and the container properties `title` and `purpose` |
| `ls [PATH]` | A folder's children sorted by name (byte order), folders with a trailing `/`; a file alone. `-l`: type, size and label of the current version, modification time (UTC), flags `r` read-only, `p` protected, `s` sealed, `t` in the trash. `-a`: with nodes in the trash, marked `(in trash)` |
| `tree [PATH]` | The folder and everything in it, indented |
| `stat PATH` | ID, type, path, role, flags, times, the current version (label, size, media type, author, comment), the number of versions, node properties |
| `cat PATH...` | The current content, streamed to stdout; a file without content prints nothing |
| `cp SRC... DEST` | Copies within the container, in from `host:` or out to `host:` (below). Several SRCs need a folder or directory as DEST; folders and directories need `-r` |
| `mv SRC DEST` | Renames or moves, with the same rule for DEST |
| `mkdir PATH...` | Creates folders; `-p` creates parents and accepts existing folders |
| `rmdir PATH...` | Moves empty folders to the trash (nodes already in the trash do not count) |
| `rm PATH...` | Moves files to the trash; folders need `-r`; `-f` ignores missing paths |
| `completion SHELL` | Writes the autocompletion script for `bash`, `zsh`, `fish` or `powershell` to stdout; needs no container. `amqhora completion SHELL --help` says how to load it |

`cp` by direction:

| Direction | What it does |
|---|---|
| Container to container | The library's copy (new IDs, one version, no history). Into DEST if it is an existing folder, else to DEST's parent under DEST's name. If a file of that name is there already, the source's current content becomes a new version of it, with the source's media type (`-m`, `--author`), as `cp host:` does |
| `cp host:SRC... DEST` | An existing file DEST gets a new version; into an existing folder DEST (or one written with a trailing `/`) files are created or updated by name; otherwise a new file is made at DEST. `host:-` reads stdin. `-m` comment, `--author`, `--type`, `-p` creates missing folders, `-r` copies directories |
| `cp SRC... host:DEST` | Copies files out; `host:-` is stdout. `-r` copies folders to local directories. Existing local files are never overwritten without `-f/--force` |
| `cp host:A host:B` | A usage error: use your shell |

`--type` and `-p` only apply from `host:`, `-m` and `--author` only into the
container, and `-f` only to `host:`; elsewhere they are usage errors.

A file keeps its previous versions only as its `keep_copies` setting says; new
files keep none (SPECIFICATION 2.3), so writing a new version over a file
replaces its content unless the file keeps copies.

Nothing is deleted for good: `rm` and `rmdir` move nodes to the trash, with
everything in them. Commands for the trash, history, properties, search,
exchange, maintenance and keys are 📐 ([TODO.md](../TODO.md)).

Details:

- **Versions.** `cp` from `host:` to an existing file always writes a version, also with
  the same content as before (the library stores the content once); it
  reports `same content as version N`. Without `--type`, an update keeps the
  file's media type and a new file gets one guessed from its extension, or
  `application/octet-stream`. Old versions are kept as the file's
  `keep_copies` says (by default only the newest of each branch).
- **Streaming.** `cat` and `cp` to and from `host:` never hold a whole file
  in memory: into the container through the library's `create_file_from` and
  `write_from`, out through its `open_reader`. A new file and its first
  version are made in one transaction, so a failed copy in leaves no empty
  file; a failed copy out removes the local file it began.
- **Several paths.** `cat`, `cp`, `mkdir`, `rmdir` and `rm` work through
  their paths in order and stop at the first error; what came before it is
  done.
- **`mv` to a new name** is one operation of the library, `move_as`, also
  into another folder: it succeeds whole or changes nothing, and only the
  target folder's names count.
- **Encrypted containers.** Sealed names show as `?<ID>` while the container
  is locked, and reading sealed content fails with `LOCKED`. Unlocking comes
  with the key commands.
- **Directories in `cp -r host:…`** are read in name order; links are followed, and
  anything that is neither a file nor a directory is skipped.

## Output and `--json`

Commands that change the container print nothing (`cp` from `host:` prints
one line per file it wrote). With `--json`, which may stand anywhere on the line, every
command prints one JSON document on stdout; `cat`, and `cp` to `host:-`, write
the content itself and use `--json` for errors only. Times are UTC in ISO
8601 with milliseconds (`2026-12-11T09:30:00.000Z`), IDs UUIDs, sizes bytes.
A value that is not set is `null`. These field names are stable:

| Command | Document |
|---|---|
| `init`, `info` | `container_id`, `format_version`, `min_reader_version`, `created_at`, `created_by`, `document_type`, `chunk_size`, `title`, `purpose`; `init` adds `file` |
| `ls` | `path`, `entries`: `name`, `path`, `id`, `type` (`root`, `folder`, `file`), `size`, `version`, `media_type`, `modified`, `read_only`, `protected`, `sealed`, `in_trash` |
| `tree` | The node: `name`, `type`, `id`, and for folders `children`, each the same; the top one adds `path` |
| `stat` | `id`, `type`, `name`, `path`, `role`, `read_only`, `protected`, `sealed_name`, `in_trash`, `keep_copies`, `change_count`, `created_at`, `updated_at`, `changed_at`, `versions` (a count), `head` (`id`, `label`, `size`, `media_type`, `author`, `comment`, `created_at`, `sealed`, `hash`), `properties` |
| `cp` within the container | `files`: `source`, `path`, `id`, `action` (`copied`, or `updated` with `version`, `size`, `media_type`, `same_content` as for `cp host:`) |
| `cp` from `host:` | `files`: `local` (`-` for stdin), `path`, `id`, `action` (`created`, `updated`), `version`, `size`, `media_type`, `same_content` |
| `cp` to `host:` | `files`: `path`, `local`, `size` |
| `mv` | `source`, `path`, `id` |
| `mkdir` | `created`: `path`, `id` (with `-p` also the parents it made) |
| `rm`, `rmdir` | `trashed`: `path`, `id`; `rm` adds `missing`, the paths `-f` skipped |

A sealed name read while locked is `null`.

## Exit codes and errors

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | The operation failed: `amqhora: CODE: message` on stderr, or `{"error":{"code":…,"message":…}}` with `--json` |
| 2 | Wrong usage (unknown option, missing argument, no container file, an unknown location prefix, `host:` where it does not belong) |

CODE is the library's code wherever the format has one, the same in every
implementation: `NOT_FOUND`, `NAME_TAKEN`, `IN_TRASH`, `NOT_A_FOLDER`,
`NOT_A_FILE`, `NOT_WRITABLE`, `NOT_DELETABLE`, `IS_ROOT`, `CYCLE`,
`INVALID_NAME`, `INVALID_MEDIA_TYPE`, `LOCKED`, `NOT_A_CONTAINER`,
`CORRUPT` and the others of
[SPECIFICATION.md, section 3.2](../SPECIFICATION.md#3-operations-and-errors).
Messages name nodes by their path (`/` for the root), never by ID. The
command line adds its own for what the format does not cover:

| Code | Meaning |
|---|---|
| `EXISTS` | A local file (or the container for `init`) exists; `cp` to `host:` needs `-f/--force` |
| `IS_A_FOLDER` | A folder or local directory without `-r`, or a folder copied to `host:-` |
| `NOT_EMPTY` | `rmdir` of a folder with something in it that is not in the trash |
| `SAME_FILE` | `cp` within the container to the place the source already is (`cp /a /a`, or `cp /a /` for a file in the root); nothing is copied |
| `IO` | A local file or the container file cannot be read or written |
| `INVALID_ARGUMENT` | An option the library refuses, such as a chunk size of 0 |
| `SQLITE`, `CONTENT_CHANGED`, `INTERNAL` | The library's errors outside the format |

## Tests

```sh
make cli-test    # integration tests that run the built binary
make cli-lint    # cargo fmt --check and clippy -D warnings
```

Licence: MIT or Apache-2.0, at your option.
