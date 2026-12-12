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
| `AMQHORA_AUTHOR` | The author of the versions `cp` writes, if `--author` is not given; else none. Also the signer's name of `sign`, if `--signer` is not given |
| `AMQHORA_KEY` | The private key file of `sign`, if `--key` is not given |
| `AMQHORA_KEY_PASSPHRASE_FILE` | The file of the key's passphrase for `sign`, if `--passphrase-file` is not given |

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
| `sign PATH...` | Signs the current version of each file with an Ed25519 key (below). `--container` signs the whole container instead. `--key FILE` (or `AMQHORA_KEY`), `--passphrase-file FILE`, `--signer NAME` |
| `verify [PATH...]` | Checks signatures: without PATH every one in the container, with PATH those of every version of the files. `--public-key FILE` (repeatable) names trusted keys |
| `completion SHELL` | Writes the autocompletion script for `bash`, `zsh`, `fish` or `powershell` to stdout; needs no container. `amqhora completion SHELL --help` says how to load it |

`cp` by direction:

| Direction | What it does |
|---|---|
| Container to container | The library's copy (new IDs, one version, no history). Into DEST if it is an existing folder, else to DEST's parent under DEST's name. If a file of that name is there already, the source's current content becomes a new version of it, with the source's media type (`-m`, `--author`), as `cp host:` does. A source without content gives it an empty version with its own media type; if it has no content either, nothing changes (`unchanged`) |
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
exchange, maintenance and keys (`unlock`, `seal`, `keys`) are 📐
([TODO.md](../TODO.md)).

Details:

- **Versions.** `cp` from `host:` to an existing file always writes a version, also with
  the same content as before (the library stores the content once); it
  reports `same content as version N`. Without `--type`, an update keeps the
  file's media type and a new file gets one guessed from its extension, or
  `application/octet-stream`. Old versions are kept as the file's
  `keep_copies` says (by default only the newest of each branch).
- **Files without content.** A file without content reads as empty: `cat`
  prints nothing, `cp … host:` writes a 0-byte local file (also inside a
  folder copied with `-r`), and `cp` onto a file within the container
  writes an empty version (above). A 0-byte local file copied in is an
  empty version like any other.
- **Streaming.** `cat` and `cp` to and from `host:` never hold a whole file
  in memory: into the container through the library's `create_file_from` and
  `write_from`, out through its `open_reader`. A new file and its first
  version are made in one transaction, so a failed copy in leaves no empty
  file; a failed copy out removes the local file it began. With
  `-f/--force` a file is written under a short temporary name
  (`.amq-` and 8 hex digits) in the same directory and renamed over the old one only when complete, so a failed
  copy leaves the old file as it was. The new file keeps the old one's
  permission bits (on Unix) but not its owner, and a hard link to the old
  file keeps the old content; the directory is synced after the rename.
  The rename replaces a symbolic link at the target with the file; what
  the link pointed to stays as it was.
- **Local names from the container.** `cp … host:` makes local names from
  container names only if an export to a folder could (on every platform):
  no `\ : * ? " < > |`, no dot or space at the end, no name Windows
  reserves such as `CON` or `nul.txt`, and no two names in one folder that
  differ only in case. A sealed name shown as `?<ID>` is never one. Any
  other name fails with `UNPORTABLE_NAME` before anything is written; a
  local name of your own (`cp /CON host:con.txt`) is fine.
- **Several paths.** `cat`, `cp`, `mkdir`, `rmdir` and `rm` work through
  their paths in order and stop at the first error; what came before it is
  done. `cp` with `host:` is the exception. `cp … host:` finds every
  source and checks every local path before it writes the first file: no
  path twice (`cp -r / /x host:dir` reaches `dir/x` twice and fails with
  `INVALID_ARGUMENT`), and without `-f/--force` no file that exists
  (`EXISTS`), and no file that is the container itself (`SAME_FILE`, also
  through a link) or its `-journal`, `-wal` or `-shm` file (`SAME_FILE`,
  also with `-f/--force`). These are the side files next to the container
  path as given and, if that is a link, next to the file it leads to. On
  macOS and Windows their names match without regard to ASCII case. `cp host:… DEST` never reads the container
  itself, also not inside a directory copied with `-r` (`SAME_FILE`).
  It reads every local directory and checks
  every name in it (`INVALID_NAME`) before it writes, and also that no
  two sources have the same name (`INVALID_ARGUMENT`), that no local
  directory meets a file (`NOT_A_FOLDER`) or local file a folder
  (`NOT_A_FILE`), and that nothing would be more than 255 levels deep
  (`NESTED_TOO_DEEP`).
- **`mv` to a new name** is one operation of the library, `move_as`, also
  into another folder: it succeeds whole or changes nothing, and only the
  target folder's names count.
- **Encrypted containers.** Sealed names show as `?<ID>` while the container
  is locked, and reading sealed content fails with `LOCKED`. Writing never
  unseals: `cp` onto a file whose current version is sealed writes a sealed
  version, which needs the key, so it fails with `LOCKED` and changes
  nothing. Unlocking comes with the key commands (📐).
- **Directories in `cp -r host:…`** are read in name order. A link given
  on the command line is followed; links inside a directory are not (one
  to a directory could lead back up) and are skipped, as is anything that
  is neither a file nor a directory.

## Signatures

`sign` and `verify` work with the Ed25519 signatures of SPECIFICATION 2.10:
of one version of a file, or of the whole container (every file outside the
trash with its current version). A signature does not make a file
read-only, and a signed version is never pruned, so its signature stays
valid when the file gets new versions.

```sh
amqhora sign --key ~/.ssh/id_ed25519 /Docs/contract.pdf
amqhora sign --key ~/.ssh/id_ed25519 --container
amqhora verify                                     # every signature
amqhora verify --public-key ~/.ssh/id_ed25519.pub /Docs/contract.pdf
```

### Example: sign a file and check it

This signs the current version of `/README.md` in `example.amqhora` with a
key made for signing, and checks the signature as someone else would.

1. Make an Ed25519 key. Its comment becomes the signer's name; a passphrase
   is fine, `sign` asks for it.

   ```sh
   ssh-keygen -t ed25519 -C "Jane Doe <jane@example.com>" -f ~/.ssh/amqhora_signing
   ```

2. Look at the file: `stat` shows its current version and whether it is
   sealed (see [Sealed versions](#sealed-versions)).

   ```sh
   amqhora --file example.amqhora stat /README.md
   ```

3. Sign it. This prints `signed /README.md, version 1`.

   ```sh
   amqhora --file example.amqhora sign /README.md --key ~/.ssh/amqhora_signing
   ```

4. Give the public key, `~/.ssh/amqhora_signing.pub`, to whoever checks the
   file. They verify with it:

   ```sh
   amqhora --file example.amqhora verify /README.md --public-key amqhora_signing.pub
   ```

   ```text
   /README.md, version 1 (current): valid, trusted key
     id          01a269c6-eacd-7162-850c-ac413646e3d9
     signer      Jane Doe <jane@example.com>
     public key  26b42f6449b4646c62bdbf0c8d24c9a75c3ead207d566f8e9d5a77719bfd906b
     ssh key     ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICa0L2RJtGRsYr2/DI0kyadcPq0gfVZvjp1ad3Gb/ZBr
     signed at   2026-12-12T10:22:53.645Z
   ```

   The exit code is 0. Once someone writes a new version of `/README.md`,
   the same command fails with `NO_TRUSTED_SIGNATURE` until that version is
   signed too; the signature of version 1 stays valid.

With `AMQHORA_FILE` and `AMQHORA_KEY` set, the commands get shorter:

```sh
export AMQHORA_FILE=example.amqhora AMQHORA_KEY=~/.ssh/amqhora_signing
amqhora sign /README.md
amqhora verify /README.md --public-key ~/.ssh/amqhora_signing.pub
```

### Keys

`--key FILE` (or `AMQHORA_KEY`) names the private key. The key itself is
never an argument. The file holds one of:

- an OpenSSH private key of type `ssh-ed25519` (`ssh-keygen -t ed25519`),
  with or without a passphrase;
- the 32-byte Ed25519 seed (RFC 8032), as a file of exactly 32 bytes;
- the seed as 64 hex digits, with white space around them allowed.

The passphrase of an OpenSSH key is the first line of `--passphrase-file
FILE` (or of the file `AMQHORA_KEY_PASSPHRASE_FILE` names), without its
line break. Without either, `sign` asks for it on the terminal, without
echo, if stdin is a terminal; otherwise it is a usage error. A wrong
passphrase is `WRONG_PASSPHRASE`. The passphrase is never an argument.
Keys are decrypted as `ssh-keygen` encrypts them: `bcrypt` as the KDF, and
`aes256-ctr` (its default) or another cipher of `ssh-keygen -Z`:
`aes128-ctr`, `aes192-ctr`, `aes128-cbc`, `aes192-cbc`, `aes256-cbc`,
`aes128-gcm@openssh.com`, `aes256-gcm@openssh.com` or
`chacha20-poly1305@openssh.com`, but not `3des-cbc`.

RSA, ECDSA and other key types, PEM and PKCS #8 files are refused with
`INVALID_KEY`. OpenSSH keys are read with the `ssh-key` crate, which checks
the key's two check numbers, its padding and that its private part holds its
public key; `sign` also checks that the seed makes that public key. The
key's bytes and the passphrase are wiped from memory after use, and
messages never quote a key file.

The signer's name is `--signer NAME`, else `AMQHORA_AUTHOR`, else the
comment of the OpenSSH key; without any of them `sign` is a usage error.
`--signer ''` signs without a name. A name is at most 1 KiB
(`INVALID_TEXT`).

`--public-key FILE` names trusted keys. Each line is an OpenSSH public key
(`ssh-ed25519 AAAA… comment`, as in a `.pub` file or `authorized_keys`;
options before the key type are skipped) or 64 hex digits. Empty lines,
`#` comments and lines of other SSH key types are skipped; a file without
an Ed25519 key is `INVALID_KEY`.

### What `verify` reports

For each signature: what it covers (path and version label, `(current)`
for a file's current version, or `container`), its ID, the signer, the
public key in hex (as the container stores it) and in the OpenSSH form
(`ssh-ed25519 AAAA…`, to compare with `authorized_keys`), when it was made,
and its status:

| Status | Meaning |
|---|---|
| `valid` | The signature is correct and covers what the version or the container is now |
| `changed` | A correct container signature, but the container changed since |
| `invalid` | The signature is wrong, or the version no longer matches it |
| `unverified` | The library could not check it; its error code follows, e.g. `LOCKED` |

With `--public-key`, each also says `trusted key` or `untrusted key`.

`verify` prints the report, then fails (exit code 1) with the first of:

1. `INVALID_SIGNATURE`: a signature is `invalid` or `changed`. A changed
   container signature fails, since the container is no longer what was
   signed.
2. The library's code for a signature it could not check (`LOCKED`,
   `UNSUPPORTED_VERSION` for a `cms` signature).
3. `NO_TRUSTED_SIGNATURE`, only with `--public-key`: the current version of
   a PATH, or the container when no PATH is given, has no valid signature
   by a trusted key. A signature of an older version does not count, nor
   does a file signature for the container. Valid signatures by untrusted
   keys do not fail.

No signatures at all is `no signatures`, a success without `--public-key`.

### Sealed versions

The signature of a sealed version covers MACs of its comment and author
instead of the text (SPECIFICATION 2.10), which need the key. The command
line cannot unlock yet, so signing a sealed version that has a comment or
an author fails with `LOCKED` and stores nothing, and `verify` reports a
signature of such a version as `unverified` (`LOCKED`). A sealed version
without comment and author is signed and verified while locked: the
payload holds only its hash, size, media type and time.

## Output and `--json`

Commands that change the container print nothing (`cp` from `host:` prints
one line per file it wrote, `cp` within the container one per file it
updated or left unchanged, `sign` one per signature). With `--json`, which may stand anywhere on the line, every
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
| `cp` within the container | `files`: `source`, `path`, `id`, `action` (`copied`; `updated` with `version`, `size`, `media_type`, `same_content` as for `cp host:`; or `unchanged`, a file without content onto another) |
| `cp` from `host:` | `files`: `local` (`-` for stdin), `path`, `id`, `action` (`created`, `updated`), `version`, `size`, `media_type`, `same_content` |
| `cp` to `host:` | `files`: `path`, `local`, `size` |
| `mv` | `source`, `path`, `id` |
| `mkdir` | `created`: `path`, `id` (with `-p` also the parents it made) |
| `rm`, `rmdir` | `trashed`: `path`, `id`; `rm` adds `missing`, the paths `-f` skipped |
| `sign` | `signatures`: `id`, `scope` (`version`, `container`), `path`, `version_id`, `version` (the label), `current`, `scheme`, `signer`, `public_key` (hex), `ssh_public_key`, `created_at`; the first four after `scope`, and `current`, are `null` for the container |
| `verify` | `signatures`: as for `sign`, and `status` (`valid`, `changed`, `invalid`, `unverified`), `trusted` (`null` without `--public-key`), `error` (`code`, `message` if `unverified`); `untrusted`: the PATHs, or `container`, without a valid signature by a trusted key (`null` without `--public-key`); `ok`. A failing `verify` writes this document to stdout and the error to stderr |

A sealed name read while locked is `null`.

## Exit codes and errors

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | The operation failed: `amqhora: CODE: message` on stderr, or `{"error":{"code":…,"message":…}}` with `--json`. A failing `verify` prints its report on stdout first |
| 2 | Wrong usage (unknown option, missing argument, no container file, an unknown location prefix, `host:` where it does not belong, no passphrase for a protected key without a terminal) |

Usage errors are written as clap writes its own (`error: …`). Those the
command line finds itself, such as a location prefix where it does not
belong, come as `{"error":{"code":"USAGE",…}}` with `--json`; clap's own
(an unknown option, a missing argument) stay as clap writes them.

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
| `SAME_FILE` | `cp` within the container to the place the source already is (`cp /a /a`, or `cp /a /` for a file in the root), `cp … host:` onto the container's own file or its `-journal`, `-wal` or `-shm` file, or `cp host:…` of the container's own file (also inside a directory); nothing is copied |
| `IO` | A local file or the container file cannot be read or written |
| `INVALID_ARGUMENT` | An option the library refuses, such as a chunk size of 0 |
| `DAMAGED_ARCHIVE` 📐 | An archive to import is damaged or not supported |
| `UNPORTABLE_NAME` | `cp` to `host:` of a name that is not a portable file name (above); nothing is written |
| `TOO_LARGE_FOR_ZIP` 📐 | An export to a ZIP file cannot hold a name or the size |
| `SIGNING`, `SIGNER` | A signature was discarded because the container changed while signing, or the signer failed |
| `INVALID_KEY` | A file of `--key` or `--public-key` is not a key the command line can use (above) |
| `WRONG_PASSPHRASE` | The passphrase of the `--key` file is wrong |
| `INVALID_SIGNATURE` | `verify` found a signature that is `invalid`, or a `changed` container signature |
| `NO_TRUSTED_SIGNATURE` | `verify --public-key` found no valid signature by a trusted key of a PATH's current version, or of the container |
| `SQLITE`, `CONTENT_CHANGED`, `INTERNAL` | The library's errors outside the format, also when a content reader reports them |
| `USAGE` | Wrong usage found by the command line, with `--json` (see above) |

When `cp` within the container finds a node of the target name: a file
onto a file writes a new version; a folder onto a file is `NOT_A_FOLDER`;
anything onto a folder of that name (`cp -r /A /B` with `/B/A` there) is
`NAME_TAKEN`, as the library reports a name taken in a folder.

## Tests

```sh
make cli-test    # integration tests that run the built binary
make cli-lint    # cargo fmt --check and clippy -D warnings
```

Licence: MIT or Apache-2.0, at your option.
