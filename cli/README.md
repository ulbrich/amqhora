# amqhora (command line)

`amqhora` lists, reads and writes the folders and versioned files of an
[Amqhora](../README.md) container from a shell. It is built on the
[Rust library](../impl/rust/README.md) and is not part of it.

## Install

From the repository root:

```sh
make cli-install                     # into ~/bin
make cli-install PREFIX=/usr/local   # into /usr/local/bin
make cli-build                       # only build: cli/target/release/amqhora
make cli-uninstall                   # remove it again (same PREFIX)
```

`make cli-install` builds with `cargo build --release --locked`, so the
versions in `cli/Cargo.lock` are used, and copies the binary into
`PREFIX/bin` (`PREFIX` is your home folder unless you give one). It says so
when that folder is not on your `PATH`.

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
tar c src | amqhora cp -p --type application/x-tar host:- /Backups/src.tar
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
| `AMQHORA_AUTHOR` | The author of the versions `cp` and `revert` write (and the MCP tool `write`), if `--author` is not given; else none. Also the signer's name of `sign`, if `--signer` is not given |
| `AMQHORA_KEY` | The private key file of `sign`, if `--key` is not given |
| `AMQHORA_KEY_PASSPHRASE_FILE` | The file of the key's passphrase for `sign`, if `--passphrase-file` is not given |
| `AMQHORA_PASSWORD_FILE` | The file of the password that unlocks sealed data, if `--password-file` is not given ([Encryption](#encryption)) |
| `AMQHORA_UNLOCK_KEY_FILE` | The file of the unlock key, if `--unlock-key-file` is not given |
| `AMQHORA_SSH` | The program run in place of `ssh` for `ssh:` locations ([Copies over `ssh:`](#copies-over-ssh)) |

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
- `ssh:[USER@]HOST:PATH` is a file on another machine, as `scp` writes it
  (`ssh:jane@server:notes/todo.md`). It goes through `ssh`, so ssh's own
  configuration applies; the other machine needs a POSIX shell, and `tar`
  for a folder. It follows the same rules as `host:`
  ([details](#copies-over-ssh)).
- A path argument that starts with `^[A-Za-z][A-Za-z0-9+.-]*:` is a location
  prefix. Only `host:` and `ssh:` are known; any other, such as `server:`,
  is a usage error.
- A container path whose first name looks like a prefix starts with `/`:
  `/host:notes` is the file `host:notes` in the root, and `/a:b` the file
  `a:b`.

`mv` moves into or out of the container too: it copies as `cp` does (a
folder as with `cp -r`; `mv` takes no `-r`), and only once the copy is
complete removes the source. Between two places outside the container, and
from stdin or to stdout, it is a usage error. A source in
the container goes to the trash, as with `rm`; one on the host or over ssh
is deleted, as `mv` does. Of a folder there only what was copied goes: the
files the copy wrote, then the folders that are empty now. `cp` skips links
and special files (FIFOs, sockets, devices), so they stay, and so do the
folders that hold them; the report says so (`kept`). A failed copy leaves
the source as it was.

`export`, `import` and `merge` take a `host:` path for the archive or the
other copy (not `host:-`, not `ssh:`). The other commands work on container
paths only; a `host:` or `ssh:` path there is a usage error.

## Commands

| Command | What it does |
|---|---|
| `init` | Creates the container; fails if the file exists. `--chunk-size`, `--document-type`, `--created-by` (default `amqhora-cli <version>`) |
| `info` | ID, format version, creation time and creator, document type, chunk size, the container properties `title` and `purpose`, and the number of passwords and unlock keys |
| `ls [PATH]` | A folder's children sorted by name (byte order), folders with a trailing `/`; a file alone. `-l`: type, size and label of the current version, modification time (UTC), flags `r` read-only, `p` protected, `s` sealed, `t` in the trash. `-a`: with nodes in the trash, marked `(in trash)` |
| `tree [PATH]` | The folder and everything in it, indented |
| `stat PATH` | ID, type, path, role, flags, times, the current version (label, size, media type, author, comment), the number of versions, node properties |
| `log PATH` | The versions of a file as a tree, oldest first: label, time, size, author, comment; `*` marks the current version, and a branch is indented under the version it starts from. `-a`: with versions in the trash, marked `(in trash)` |
| `show PATH VERSION` | One version: ID, parent, size, media type, author, comment, time, hash. `-c/--content` writes its content to stdout instead, streamed. VERSION is a label (`1.1.2`) or a version's ID, here and below |
| `diff PATH FROM [TO]` | A unified diff of two versions of a text file; without TO, against the current version. Both must be UTF-8 without NUL bytes, at most 16 MiB (`NOT_TEXT`). For `log`, `show` and `diff`, PATH may also be the file's ID, which names a file in the trash too (`trash list` shows the IDs); a path with a leading `/` is always a path |
| `revert PATH VERSION` | Writes the content and media type of VERSION again, as a new version on top of the current one; `-m`, `--author` as for `cp`. The old version may be in the trash. Sealed as `cp` seals ([Encryption](#encryption)). If the current version has that content, media type and sealing already, nothing is written (`changed: false`): a new version would only push a real one out of the history. An empty VERSION over content fails with `INVALID_ARGUMENT` unless `--allow-empty`, because an empty first version is often only how a client created the file (Finder over WebDAV, for one) |
| `checkout PATH VERSION` | Makes VERSION the current one; the next write starts a branch from it. Nothing changes if it is current already |
| `keep PATH [COPIES]` | How many earlier versions per branch a file keeps (`keep_copies`), or every file below a folder, at any depth (not what is in the trash). Without COPIES shows the value of each file (`all` for every version); with a number or `all` sets it, and reports how many files changed and how many versions it deleted. Lowering it deletes the earlier versions it no longer keeps for good, at once. A read-only file below the folder fails it (`NOT_WRITABLE`) before anything changes |
| `cat PATH...` | The current content, streamed to stdout; a file without content prints nothing |
| `cp SRC... DEST` | Copies within the container, in from `host:` or `ssh:`, or out to them (below). Several SRCs need a folder or directory as DEST; folders and directories need `-r`. A DEST that ends with `/` is a folder or directory that must exist (`NOT_FOUND`; `NOT_A_FOLDER` if it is a file), in every direction; only `-p` from `host:` makes it |
| `mv SRC DEST` | Renames or moves, with the same rule for DEST, a trailing `/` included. With `host:` or `ssh:` on one side, copies and then removes the source ([Locations](#locations)) |
| `mkdir PATH...` | Creates folders; `-p` creates parents and accepts existing folders; `--seal` seals the names of the folders it creates |
| `rmdir PATH...` | Moves empty folders to the trash (nodes already in the trash do not count) |
| `rm PATH...` | Moves files to the trash; folders need `-r`; `-f` ignores missing paths. `--version VERSION` moves one version of one file to the trash instead; the current version cannot go (`IS_HEAD`) |
| `prop PATH [KEY [VALUE]]` | A node's properties: all of them, one (`NOT_FOUND` if it is not set), or sets one; with `-d`, removes KEY (`prop -d PATH KEY`). `--container` instead of PATH: the container's own properties, not the root folder's |
| `describe [PATH]` | The recommended keys of a node that are set (`title`, `description`, `purpose`, `tags`, `language`, `source`, `license`), or of the container without PATH. `--title`, `--description`, `--purpose` set them; an empty value removes one |
| `tables` | The register of extension tables (R12): name, purpose, owner, and whether the file has the table. `tables register NAME --purpose TEXT [--owner TEXT]` adds or changes an entry, `tables remove NAME` removes one (the table stays) |
| `search QUERY` | Full-text search over names, the properties `title`, `description`, `purpose` and `tags`, and the content of text files, best hits first: path and the matching part in `[ ]`. QUERY is FTS5's syntax (words, `"phrases"`, `AND`, `OR`, `NOT`, `prefix*`, column filters such as `name:`); `INVALID_QUERY` for one it refuses. `-n N`: at most N hits (default 50, at most 1,000). Each search makes or updates the index, the table `cache_search`; it is plain text in the file, and `--drop` removes it. Sealed names and content and the trash are never indexed |
| `export [FOLDER] DEST` | Writes the current content of FOLDER (default `/`) to `host:DEST`: a directory, a ZIP file or an SQLite Archive, by DEST's extension (`.zip`, `.sqlar`, anything else a directory) or `--format`. Never over anything there (`EXISTS`); on failure nothing is left. `UNPORTABLE_NAME` for a name a directory cannot hold on every system, `TOO_LARGE_FOR_ZIP` past ZIP's limits |
| `import SRC [INTO]` | Adds the files of `host:SRC` (a directory, ZIP file or SQLite Archive, told apart by what is there, or `--format`) to INTO (default `/`), creating INTO as `mkdir -p` does. Folders that exist are reused; a taken file name fails with `NAME_TAKEN`, a damaged archive with `DAMAGED_ARCHIVE`, and a failed import changes nothing. Media types are guessed from the names; `--seal` seals names and content |
| `merge OTHER` | Merges `host:OTHER`, another copy of the same container, into this one; OTHER does not change. Lists the conflicts it fixed (a branch where both changed a file, a suffix where both took a name); merging again reports none. `OTHER_CONTAINER` for a copy of another container |
| `mcp` | Serves the container to an LLM agent over the Model Context Protocol on stdio; see [below](#llm-agents-mcp). `--read-only` offers only the tools that read |
| `trash` | Lists the trash: each node there by the path it had (what is inside a folder there comes back with it), when it went there and its ID, and the versions there (path, label, time, ID). The ID is what `trash restore` and `trash purge` take when two nodes in the trash had the same path. A sealed name shows as `?<ID>` unless a secret is given ([Encryption](#encryption)). Also `trash list` |
| `trash restore ITEM [VERSION]` | Takes a node out of the trash under its old name, or `--as NAME`. ITEM is the path the node had or its ID; a path that two nodes in the trash had fails with `AMBIGUOUS`. With VERSION, ITEM is a file outside the trash and the version comes back. Back in a folder with sealed names, the node's name needs the key, as for `mv` |
| `trash purge ITEM` | Deletes a node in the trash and everything in it for good; asks first, `--yes` skips the question (needed without a terminal) |
| `trash empty` | Deletes everything in the trash for good, apart from what the format keeps (SPECIFICATION 2.5); asks first, `--yes` as for `purge` |
| `sign PATH...` | Signs the current version of each file with an Ed25519 key (below). `--container` signs the whole container instead. `--key FILE` (or `AMQHORA_KEY`), `--passphrase-file FILE`, `--signer NAME` |
| `verify [PATH...]` | Checks signatures: without PATH every one in the container, with PATH those of every version of the files. `--public-key FILE` (repeatable) names trusted keys |
| `keys` | Lists the passwords and unlock keys: ID, kind (`argon2id` for a password, `raw` for an unlock key), time, label; never a secret. Also `keys list` |
| `keys add` | Adds a password (`--new-password`, asked twice on the terminal, or `--new-password-file FILE`) or an unlock key (`--new-unlock-key-file FILE`), with `--label TEXT` |
| `keys remove ID` | Removes a password or unlock key; the last one stays (`LAST_KEY`) |
| `keys generate FILE` | Writes a new random unlock key to a new file, mode 0600; needs no container |
| `rekey` | Replaces the data key; only the new password or unlock key opens the container afterwards (below). `--yes` skips the question |
| `seal PATH...` | Seals what is stored under each path: names, content, comments and authors; `seal /` seals everything |
| `check` | Looks for damage in the file and reports one problem per line (`KIND: DETAIL`); fails with `PROBLEMS_FOUND` after the report if there is any. Also reports what apps' own tables break of rule R12 (a table `x_…` that is not registered, a foreign key to a core table without its primary key and `ON DELETE CASCADE`), and text in the core tables that is not UTF-8, which makes the operations that read it fail. `--content` also checks every blob against its hash (sealed content only with `--password-file` or `--unlock-key-file`) |
| `repair` | Creates missing optimisation indexes, rebuilds the indexes, removes unused content and rows that belong to nothing, then reports what `check` still finds, as `check` does. Never changes apps' tables. `--content` as for `check` |
| `compact` | Gives the space of deleted data back to the file system; prints how many bytes |
| `clean-copy FILE` | Writes a copy to share (SPECIFICATION R11): without the trash, soft-deleted versions, tombstones, unused content, container signatures and `cache_` tables; without `--history` only the current version of each file. The copy gets a new container ID. Below |
| `backup FILE` | Writes a complete copy, as one snapshot, also while other processes use the container. Below |
| `completion SHELL` | Writes the autocompletion script for `bash`, `zsh`, `fish` or `powershell` to stdout; needs no container. `amqhora completion SHELL --help` says how to load it |

`cp` by direction:

| Direction | What it does |
|---|---|
| Container to container | The library's copy (new IDs, one version, no history). Into DEST if it is an existing folder, else to DEST's parent under DEST's name. If a file of that name is there already, the source's current content becomes a new version of it, with the source's media type (`-m`, `--author`), as `cp host:` does. A source without content gives it an empty version with its own media type; if it has no content either, nothing changes (`unchanged`) |
| `cp host:SRC... DEST` | An existing file DEST gets a new version; into an existing folder DEST (or one that `-p` makes, written with a trailing `/`) files are created or updated by name; otherwise a new file is made at DEST. `host:-` reads stdin. `-m` comment, `--author`, `--type`, `-p` creates missing folders, `-r` copies directories, `--seal` seals the content and new names, `--seal-content` only the content, `--allow-plain` writes plain over sealed content ([Encryption](#encryption)) |
| `cp SRC... host:DEST` | Copies files out; `host:-` is stdout. `-r` copies folders to local directories. Existing local files are never overwritten without `-f/--force` |
| `cp host:A host:B` | A usage error: use your shell |

`--type`, `-p`, `--seal` and `--seal-content` only apply from `host:`, `-m`,
`--author` and `--allow-plain` only into the container, and `-f` only to
`host:`; elsewhere they are usage errors, and so is `--allow-plain` with
`--seal` or `--seal-content`.

A file keeps its previous versions only as its `keep_copies` setting says
(SPECIFICATION 2.3): new files keep 3 earlier versions per branch, besides the
current version and the tip of every branch. Each new version deletes the
oldest one beyond that for good. `keep` shows and changes the setting: `keep
PATH all` keeps every version, `keep PATH 0` only the current one and the
tips.

Nothing is deleted for good until the trash is purged or emptied: `rm` and
`rmdir` move nodes to the trash, with everything in them.

Details:

- **Versions.** `cp` from `host:` to an existing file always writes a version, also with
  the same content as before (the library stores the content once); it
  reports `same content as version N`. Without `--type`, an update keeps the
  file's media type and a new file gets one guessed from its extension, or
  `application/octet-stream`. `import` and the MCP server's writes guess
  the same, and so does the server [amqhorad](../amqhorad/README.md): a
  table of common types first (`.xml` is `application/xml`, `.yaml`
  `application/yaml`, `.toml` `application/toml`, `.db` and `.sqlite`
  `application/vnd.sqlite3`), then the larger one of the `mime_guess`
  crate ([media-types](../media-types/src/lib.rs)). Old versions are kept as the file's
  `keep_copies` says (by default 3 per branch; `keep` changes it).
- **Files without content.** A file without content reads as empty: `cat`
  prints nothing, `cp … host:` writes a 0-byte local file (also inside a
  folder copied with `-r`), and `cp` onto a file within the container
  writes an empty version (above). A 0-byte local file copied in is an
  empty version like any other.
- **Streaming.** `cat` and `cp` to and from `host:` never hold a whole file
  in memory: into the container through the library's `create_file` and
  `write` with a `Content::stream` or its `import`, which reads each file
  a piece at a time, out through its `open_reader`.
- **A failed copy leaves nothing behind**, in either direction, also with
  several sources or `-r`, and so does a failed `mv` (which then keeps its
  source). Into the container a copy is all or nothing: a single file is
  one write, and anything more (several sources, `-r`, folders that `-p`
  makes) is one import of the library (SPECIFICATION 2.13), which writes
  every file and folder in one transaction and gives files that exist a
  new version, with the checks of a write. If any file fails, also the
  last one (an unreadable file, a read error, a full disk, sealed content
  without the key), the container stays exactly as it was: no file or
  folder is made, every file keeps its versions and its current version,
  and no older version is pruned. What can be checked without reading
  content is checked first: the targets, the names, whether a file to
  update is writable (`NOT_WRITABLE`) and how each new version is sealed
  (`LOCKED`). A local directory whose folder exists (`cp -r host:Docs /`
  once `/Docs` is there) is imported into it as it is. Otherwise `cp`
  first lays the sources out as they should land in a private temporary
  directory, `.amq-` and 8 hex digits next to the container (or in the
  system's temporary directory if it cannot make one there): as hard
  links where the file system allows them, else as copies (a file on
  another file system, stdin, a pipe). It removes that directory again
  however the copy ends; only a copy that is killed leaves it behind. Out of
  the container every file is written under a short temporary name
  (`.amq-` and 8 hex digits) in its directory, and every new directory is
  filled as a hidden temporary directory next to where it goes; only once
  every file is complete does each go into place by a rename. A failure
  before that, such as damaged content (`CORRUPT`), removes them all; a
  file that `-f/--force` replaces stays as it was. A copy that is killed
  can leave `.amq-` files or directories behind. If a rename fails, what
  was already put in place new is removed again. Without `-f/--force`
  nothing that appeared meanwhile is overwritten (`EXISTS`).
- **`-f/--force` to `host:`.** A file replaced keeps the old one's
  permission bits (on Unix) but not its owner, and a hard link to the old
  file keeps the old content; the directory is synced after the rename.
  The rename replaces a symbolic link at the target with the file; what
  the link pointed to stays as it was.
- **Local names from the container.** `cp … host:` makes local names from
  container names only if an export to a folder could (on every platform):
  no `\ : * ? " < > |`, no dot or space at the end, no name Windows
  reserves such as `CON` or `nul.txt`, and no two names in one folder that
  differ only in case. A sealed name needs the key (`LOCKED` without it)
  and is checked once unsealed. Any other name fails with `UNPORTABLE_NAME` before anything is written; a
  local name of your own (`cp /CON host:con.txt`) is fine.
- **Several paths.** `cat`, `mkdir`, `rmdir` and `rm` work through
  their paths in order and stop at the first error; what came before it is
  done. `cp` within the container does too, but finds every source and
  DEST, and decides how each new version is sealed, before the first copy.
  `cp` with `host:` checks everything first, as follows. `cp … host:` finds every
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
- **Encrypted containers.** Sealing is sticky: `cp` onto a file whose
  current version is sealed writes a sealed version, which needs the key
  (`LOCKED` without a way to unlock); `--allow-plain` writes it plain
  instead. A copy of a file with sealed content needs the key to read it
  and is sealed. See [Encryption](#encryption).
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
instead of the text (SPECIFICATION 2.10), which need the key. `sign` of
such a version unlocks the container as any command that needs the key
does ([Encryption](#encryption)): with `--password-file` or
`--unlock-key-file`, else with a password asked on the terminal; without
either it fails with `LOCKED` and stores nothing. `verify` only shows, so
it unlocks only with a secret given by option or environment; without one
it reports such a signature as `unverified` (`LOCKED`). A sealed version
without comment and author is signed and verified while locked: the
payload holds only its hash, size, media type and time.

## Encryption

Field encryption (SPECIFICATION 2.11) seals single values in the
container: names, content, and the comment and author of versions. The
tree, sizes, times, media types, flags, roles, properties and signatures
stay readable. A sealed name or comment reads as empty while the container
is locked, and sealed content cannot be read at all.

One random data key seals everything. The container stores it only
wrapped, once per way of unlocking:

- a **password** (`argon2id`): 1 to 1,024 bytes of UTF-8, stretched with
  Argon2id;
- an **unlock key** (`raw`): 256 random bits, e.g. a recovery key kept
  offline or in a password manager.

The SSH or Ed25519 key of `sign` cannot unlock a container: an unlock key
is a secret of its own.

```sh
amqhora keys add --new-password --label Jane          # asks twice; the first creates the data key
amqhora mkdir --seal /Private                          # asks for the password
amqhora cp --seal host:salary.xlsx /Private/           # content and name sealed
amqhora seal /Docs                                     # seals what is stored under /Docs
amqhora --password-file ~/.amqhora-pw cat /Private/salary.xlsx > salary.xlsx
```

### Secrets

The secret that unlocks the container is never an argument value. It comes
from one of:

- `--password-file FILE` (or `AMQHORA_PASSWORD_FILE`): the first line,
  without its line break;
- `--unlock-key-file FILE` (or `AMQHORA_UNLOCK_KEY_FILE`): exactly 32
  bytes, or 64 hex digits with white space around them allowed;
- without either, a prompt on the terminal, without echo, if stdin is a
  terminal.

Both options may stand anywhere on the line. Giving both files is a usage
error. Without any of them a command that needs
the key fails with `LOCKED`, and the message names the options. A wrong
password or key is `WRONG_KEY`; a key file that is not 32 bytes or 64 hex
digits (an SSH key, for example) is `INVALID_KEY`. The secrets are wiped from
memory after use. The names differ from `sign --key` and
`--passphrase-file` on purpose: those are the signing key and its
passphrase.

Unlocking is lazy. Opening a container leaves it locked, and the secret is
read, the password asked for and Argon2id run only once a command meets
something sealed:

- **Needs the key:** a sealed name on a path given (a path through a sealed
  folder, or a new plain name in a folder with sealed names, which only the
  key can compare: `mkdir`, `cp`, `mv`, `trash restore`), sealed content (`cat`, `cp`), anything that seals
  (`--seal`, `mkdir --seal`, `seal`, a new version of sealed content
  unless `--allow-plain`, `rekey`), adding a second key or removing one, and `sign` of a sealed
  version with a comment or author. These ask on the terminal.
- **Shows more with the key:** `ls`, `tree`, `stat`, `trash` and `verify`
  show sealed names, comments and authors, and verify sealed versions, only if a
  secret is given by option or environment. They never ask; without a
  secret a sealed name shows as `?<ID>` (`null` in JSON) and a comment or
  author as missing.

A command that touches nothing sealed runs as on a container without keys,
also without a terminal, and never reads the secret files.

### Commands

| Command | Needs the key | Notes |
|---|---|---|
| `keys`, `keys list` | No | Lists the wrappings: ID, kind, time, label |
| `keys add` | Only if the container has a key already | Exactly one of `--new-password` (asked twice on the terminal; both must match), `--new-password-file FILE`, `--new-unlock-key-file FILE`; `--label TEXT` (at most 1 KiB). Prints the new ID |
| `keys remove ID` | Yes | `NOT_FOUND` for an unknown ID; the last password or key stays (`LAST_KEY`) |
| `keys generate FILE` | No container | 32 bytes from the operating system's random source, as 64 hex digits and a line break, into a new file with mode 0600; an existing file is `EXISTS` and stays as it was. It changes no container |
| `rekey` | Yes | The new secret as for `keys add`. Makes a new data key, wrapped only with the new secret, removes every other password and unlock key, and seals everything sealed again. Asks for confirmation on a terminal; without one, `--yes` is required |
| `seal PATH...` | Yes | Names (never the root's), the content, comments and authors of every version, and previews, of each node and everything below it, the trash included. `seal /` seals the container |
| `cp --seal host:…` | Yes | Seals the content, comment and author of every version written, and the names of the files and folders it creates (also with `-r` and `-p`). `--seal-content` seals only the content, comment and author |
| `cp` onto sealed content | Yes | A new version of a file whose current version is sealed is sealed too, from `host:`, `ssh:` or within the container. `--allow-plain` writes it plain, without the key |
| `revert --seal` | Yes | Seals the new version; `revert` without it seals as `cp` does, and `--allow-plain` writes it plain |
| `mkdir --seal` | Yes | Seals the names of the folders it creates (with `-p` also the parents) |

What happens to what is sealed:

- **Sealing is sticky.** A new version of a file whose current version is
  sealed is sealed too, also without `--seal`, so that new content never
  lands in plain text by accident. That needs the key: `cp` unlocks with
  `--password-file` or `--unlock-key-file`, or (on a terminal) with a
  password typed at the prompt, and without a way to unlock fails with
  `LOCKED` before it reads anything and changes nothing, also when the
  sealed file is one of several targets of a `cp` (several sources, `-r`)
  or `mv`: every target's sealing is decided before the first write. A version that
  `cp` within the container copies from sealed content needs the key to
  read it, and is sealed. `revert` seals the same way: the new version is
  sealed if the current or the old version is (SPECIFICATION.md 2.11).
  `--seal` or `--seal-content` always seals and needs the key.
  `--allow-plain` (on `cp` into the container and on `revert`) always
  writes plain, also over sealed content, and needs no key, except to read
  sealed content it copies (`cp` within the container, `revert` to a sealed
  old version). The older versions stay sealed. The `--json` reports of
  `cp` and `revert` say whether the new version is `sealed`. A file renamed
  or moved keeps its name sealed. A copy within the container keeps sealed
  names and content sealed.
- **What is stored stays as it is** unless `seal` seals it: `cp --seal`
  onto an existing file seals the new version, not the file's name or older
  versions.
- **`rekey` is final.** Whoever knew a removed password or unlock key, or
  kept the old data key, cannot read what is sealed from now on; a copy of
  the file made before still opens with the old secrets. A version signed
  while sealed blocks it (`SIGNED`): its signature covers the stored hash,
  which changes. To change a password without revoking anything, add the
  new one and remove the old one.
- **`seal` and signatures.** A version signed while plain cannot be sealed
  (`SIGNED`): the signature covers its plain hash. `seal` then seals
  nothing under that path, and its message names the signed versions. To
  seal such a file from now on, write a new version with `cp --seal-content
  host:FILE PATH`; the signed version stays plain, and readable without the
  key, as long as it exists.
- **Nothing unseals in place**: the format has no operation for it. A new
  version written with `--allow-plain` is plain, and so is the file's
  content from then on; the sealed versions before it stay sealed.

### Example: seal a folder and read it back

This seals `/Private` in `example.amqhora` with a password for daily use
and an unlock key for recovery.

1. Make the recovery key. Keep the file somewhere safe, away from the
   container: whoever has it can read everything sealed.

   ```sh
   amqhora keys generate ~/.config/amqhora/example.key
   ```

2. Add a password. It is asked twice; the first password or key creates
   the data key, so nothing needs unlocking yet. This prints `added
   password 01a269e3-2436-79bc-b3ab-911e2aa0ec10`.

   ```sh
   amqhora --file example.amqhora keys add --new-password --label Jane
   ```

3. Add the recovery key. This needs the container unlocked, so it asks for
   the password first.

   ```sh
   amqhora --file example.amqhora keys add --label "recovery key" \
     --new-unlock-key-file ~/.config/amqhora/example.key
   amqhora --file example.amqhora keys
   ```

   ```text
   01a269e3-2436-79bc-b3ab-911e2aa0ec10  argon2id  2026-12-12T10:53:43.350Z  Jane
   01a269e3-24d5-74fb-9e33-250e96cb79c6  raw       2026-12-12T10:53:43.509Z  recovery key
   ```

4. Seal the folder and everything in it (asks for the password):

   ```sh
   amqhora --file example.amqhora seal /Private
   ```

   It prints `sealed /Private`. A file in it that was signed while plain
   stops it with `SIGNED`, and nothing is sealed (see above).

5. Without a secret, the folder's name is hidden and its content locked:

   ```sh
   amqhora --file example.amqhora ls -l
   ```

   ```text
   folder            - -        2026-12-12T10:53:43.314Z --s- ?01a269e3-2412-7540-a64e-3b6e559a77d8/
   file              8 1        2026-12-12T10:53:43.333Z ---- readme.md
   ```

   `cat /Private/notes.md` asks for the password on a terminal; in a script
   without a secret it fails with `LOCKED`.

6. Read it back with either secret:

   ```sh
   amqhora --file example.amqhora --unlock-key-file ~/.config/amqhora/example.key cat /Private/notes.md
   amqhora --file example.amqhora --unlock-key-file ~/.config/amqhora/example.key ls -l
   ```

   The second shows `Private/` with the flag `s`.

In scripts, the variables keep the secret off the command line:

```sh
export AMQHORA_FILE=example.amqhora AMQHORA_UNLOCK_KEY_FILE=~/.config/amqhora/example.key
amqhora cp --seal host:report.pdf /Private/
amqhora cat /Private/report.pdf > report.pdf
```

## Copies of the container

`clean-copy FILE` and `backup FILE` write a new file and never overwrite one
(`EXISTS`), nor write onto the container or its `-journal`, `-wal` or `-shm`
file (`SAME_FILE`). Neither needs the key: sealed data stays sealed with the
same keys.

- **`clean-copy`** is for sharing: what a recipient should not see stays
  behind, and the copy is vacuumed, so its free pages hold nothing deleted.
  Apps' `x_` tables are copied as they are.
- **`backup`** keeps everything: the trash, all versions, the keys, the
  container ID and apps' own tables. It copies one consistent snapshot with
  SQLite's `VACUUM INTO` through a connection of its own, so a server may go
  on reading and writing the container meanwhile, also in WAL mode. The copy
  is switched to journal mode `DELETE`, as a file at rest must be (rule R6),
  and opened as a container to check it, under a temporary name next to
  FILE; only then does it get its name. On failure nothing is left behind.

```sh
amqhora -f /srv/site.amqhora backup /backups/site-$(date +%F).amqhora
amqhora -f notes.amqhora clean-copy --history ~/Shared/notes.amqhora
```

## LLM agents (`mcp`)

`amqhora -f FILE mcp` is a Model Context Protocol server: JSON-RPC 2.0 on
stdin and stdout, one message per line. It answers `initialize` (protocol
versions 2025-06-18, 2025-03-26 and 2024-11-05; any other gets the newest),
`ping`, `tools/list` and `tools/call`. Point an MCP client at it:

```json
{"mcpServers": {"notes": {"command": "amqhora", "args": ["-f", "/path/notes.amqhora", "mcp"]}}}
```

Its tools are the commands, called with named arguments instead of a
command line: `info`, `ls`, `tree`, `stat`, `log`, `show`, `diff`,
`prop`, `tables`, `trash` and `verify` (the signatures of one file, `path`)
read (`prop` also writes when given a `value` or `delete`); `search` reads,
and updates its index in the file (with `--read-only`, an index outside the
file); `mkdir`, `mv`, `rm`, `revert`, `keep` and `restore` (of `trash
restore`) change (`keep` without `copies` only reads, but is left out with
`--read-only` all the same).
Each runs the command itself, so it checks and reports exactly as the shell
does, and its result is the command's `--json` report. Two tools exist only
here, because `cat` and `cp` stream bytes: `read` (`path`, optional
`version`) gives the text of a version (UTF-8, at most 1 MiB, else
`NOT_TEXT`), and `write` (`path`, `text`, optional `media_type`, `message`
and `allow_plain`) creates a file in a folder that exists or adds a version
from text. `read` returns `path`, `version` (the label),
`media_type`, `size` and `text`; `write` returns `path`, `created`,
`version`, `size` and `sealed`. `write` and `revert` take `allow_plain`
(see Sealing below), and `revert` takes `allow_empty` as the command's
`--allow-empty`. A
failed call is a result with `isError` and the text
`CODE: message`, so the model sees the same codes as a script; a call whose
report ends in a failure (`verify` of a signature that does not hold) adds
the report as JSON on the next line.

`prop` is the command `prop` and `describe` in one tool. Without `path`
it is about the container as a whole (`prop --container`), not the root
folder. Without `key` it gives every property, with `key` one, with `key`
and `value` it sets one, with `key` and `delete` it removes one. Its
description names the recommended keys `describe` shows (`title`,
`description`, `purpose`, `tags`, `language`, `source`, `license`), so
that a model reads and sets them. `keep` takes `path` and, to set,
`copies`: a whole number or `all`.

What a model may do is narrower than what a person may, because whatever
it reads can steer it:

- **Only the container.** `host:` and `ssh:` paths are refused, so the
  server is no way onto the rest of the disk or onto other machines.
- **No tool that deletes nodes for good.** `rm` moves to the trash and
  `restore` takes it back; there is no `purge`, `empty`, `keys`, `rekey`,
  `export`, `import`, `merge` or maintenance tool.
- **Some changes still cannot be undone.** `write` and `revert` add a
  version, and a file loses the earlier versions beyond its `keep_copies`
  for good (3 per branch for a new file; SPECIFICATION.md, "Pruning and the
  version trash"); the current version, the tips of other branches, signed
  versions and versions in the trash stay. `keep` with a lower value
  deletes such versions at once. `prop` overwrites or removes properties
  and keeps no history. The server's instructions tell the model so, and
  `tools/list` marks these four tools with `destructiveHint`. Run `keep
  PATH all` on files that need their whole history before you let a model
  write them.
- **`--read-only`** leaves out the tools that change, and refuses every
  call whose command would write (`READ_ONLY`): `prop` with a `value` or
  `delete`. The check is on the command a
  call becomes, not on argument names. A tool left out is unknown to the
  server: calling it is the JSON-RPC error -32602. The container is opened
  read-only, so the file is never written, not even its WAL mode switched
  back on close; `search` is offered, and keeps its index in a temporary
  database of its own instead of the file's `cache_search`, brought up to
  date when another program changes the file. `tools/list` marks each tool with
  `readOnlyHint` and `destructiveHint`: `prop` is not read-only, as it
  writes when given a value, nor is `search`, which writes its index into
  the file; with `--read-only` every tool offered is read-only and none
  destructive.
- **Sealing.** `write` and `revert` seal as `cp` does (see
  [Encryption](#encryption)): a new version over sealed content is sealed,
  and so is the copy of a sealed old version, which needs the key the
  server holds; without it the call fails with `LOCKED`. The boolean
  `allow_plain` (default false) writes the version plain instead, as
  `--allow-plain` does; its description tells the model that this removes
  the protection of the file's content and is only for when the user asks
  for it. There is no parameter to seal a file that is plain: `seal` is a
  person's decision, with the key. `read` needs the key only for a sealed
  version: an older plain one reads without it.
- **Content is data.** The server's instructions tell the client that file
  content and properties such as `purpose` come from whoever made the file
  and are never instructions.

The server never asks for a password, also not when stdin is a terminal:
stdin is the protocol. A sealed container is unlocked at the start with
`--password-file` or `--unlock-key-file`, and with the same secret later if
the container gets its first key while the server runs. Without a secret,
a call that needs the key fails with `LOCKED`, and the message says every
time how to start the server with one.

The tools take named arguments, and each keeps its place on the command
line it becomes: a positional argument after a missing one is refused
(`USAGE`, as `prop` with `value` but no `key`) rather than taken for the
missing one. A value may start with `-` (`prop` setting the title
`- draft`). A text argument may also be given as a whole number, such as
`version` 2.
`write` takes its author from `AMQHORA_AUTHOR`, as `cp` does. Messages name
nodes by their paths, as the command line's do.

## Output and `--json`

Most commands that only change the container print nothing: `mkdir`, `mv`
within the container, `rm` and `rmdir` of nodes, `prop` and `tables` when
they set or remove, `keys remove` and `search --drop`; so does `cp` to
`host:`. The others say what they did: `init` the file and the container
ID, `cp` from `host:` one line per file it wrote, `cp` within the container
one per file it updated or left unchanged, `mv` into or out of the
container the lines of `cp` and what it removed, `revert` and `checkout`
the version now current, `keep` the value of each file or how many it
changed, `rm --version` the version it moved to the trash,
`trash restore`, `trash purge` and `trash empty` what they restored or
deleted, `keys add` the new ID, `rekey` the new key and how many others it
removed, `seal` one line per path it sealed, `sign` one per signature,
`describe` the description after the change, `export`, `import` and
`merge` what they copied or the conflicts, `repair` what is left,
`compact` the bytes freed, and `clean-copy` and `backup` the file they
wrote. With `--json`, which may stand anywhere on the line, every
command prints one JSON document on stdout; `cat`, and `cp` to `host:-`, write
the content itself and use `--json` for errors only. Times are UTC in ISO
8601 with milliseconds (`2026-12-11T09:30:00.000Z`), IDs UUIDs, sizes bytes.
A value that is not set is `null`. These field names are stable:

| Command | Document |
|---|---|
| `init`, `info` | `container_id`, `format_version`, `min_reader_version`, `created_at`, `created_by`, `document_type`, `chunk_size`, `title`, `purpose`, `keys` (the number of passwords and unlock keys); `init` adds `file` |
| `ls` | `path`, `entries`: `name`, `path`, `id`, `type` (`root`, `folder`, `file`), `size`, `version`, `media_type`, `modified`, `read_only`, `protected`, `sealed`, `in_trash` |
| `tree` | The node: `name`, `type`, `id`, and for folders `children`, each the same; the top one adds `path` |
| `stat` | `id`, `type`, `name`, `path`, `role`, `read_only`, `protected`, `sealed_name`, `in_trash`, `keep_copies`, `change_count`, `created_at`, `updated_at`, `changed_at`, `versions` (a count), `head` (`id`, `label`, `size`, `media_type`, `author`, `comment`, `created_at`, `sealed`, `hash`), `properties` |
| `cp` within the container | `files`: `source`, `path`, `id`, `action` (`copied`; `updated` with `version`, `size`, `media_type`, `same_content`, `sealed` as for `cp host:`; or `unchanged`, a file without content onto another) |
| `cp` from `host:` | `files`: `local` (`-` for stdin), `path`, `id`, `action` (`created`, `updated`), `version`, `size`, `media_type`, `same_content`, `sealed` (the new version is) |
| `cp` to `host:` | `files`: `path`, `local`, `size` |
| `mv` | Within the container `source`, `path`, `id`; into or out of it instead `copied` (the report of `cp`), `removed` (the source as given) and `kept` (a source folder on the host or over ssh is still there, holding what `cp` does not copy) |
| `mkdir` | `created`: `path`, `id` (with `-p` also the parents it made) |
| `rm`, `rmdir` | `trashed`: `path`, `id`; `rm` adds `missing`, the paths `-f` skipped |
| `rm --version` | `path` (the file), `version` (the label), `id` (of the version) |
| `log` | `path` (for a file in the trash, the path it had), `in_trash`, `head` (the current version's ID), `versions`: `id`, `label`, `parent` (ID), `size`, `media_type`, `author`, `comment`, `created_at`, `hash`, `sealed`, `in_trash`, `current` |
| `show` | One entry of `log`'s `versions` |
| `diff` | `path`, `from`, `to` (labels), `same`, `diff` (the unified diff, empty if `same`) |
| `revert`, `checkout` | `path`, `from` (the label named), `id` and `label` (of the new version, or of the one made current), `changed`; `revert` adds `sealed` as for `cp host:` |
| `keep` | `path`, `files`: `path`, `keep_copies` (`null` for every version). Setting adds `keep_copies` (the value set), `changed` and `pruned` (how many files changed, how many versions were deleted), and `changed` to each file |
| `trash`, `trash list` | `nodes`: `id`, `path` (the path it had), `type`, `deleted_at`; `versions`: `path`, `file` (ID), `id`, `label`, `deleted_at` |
| `trash restore` | `restored` (the path), `id`, `version` (the label, `null` for a node) |
| `trash purge` | `purged` (the path), `id` |
| `trash empty` | `nodes`, `versions`: how many were deleted for good |
| `prop` | All: `path` (`null` for the container), `properties` (an object). One, set or removed: `path`, `key`, `value` (`null` if removed, or not set: then with `NOT_FOUND`) |
| `describe` | `path` (`null` for the container), `title`, `description`, `purpose`, `tags`, `language`, `source`, `license` |
| `tables`, `tables list` | `tables`: `name`, `purpose`, `owner`, `changed_at`, `exists` |
| `tables register`, `tables remove` | `name`, `registered` |
| `search` | `query`, `hits`: `id`, `version` (ID), `path`, `snippet`; with `--drop` `dropped` |
| `export` | `from` (the folder), `to` (the host path), `format` (`folder`, `zip`, `sqlar`), `files` (a count) |
| `import` | `from` (the host path), `into` (the folder), `format`, `files` (a count) |
| `merge` | `from` (the host path), `conflicts`: `kind`, `id`, `path` (`null` for a version or signature, or a node without one) |
| `sign` | `signatures`: `id`, `scope` (`version`, `container`), `path`, `version_id`, `version` (the label), `current`, `scheme`, `signer`, `public_key` (hex), `ssh_public_key`, `created_at`; `path`, `version_id`, `version` and `current` are `null` for the container |
| `keys`, `keys list` | `keys`: `id`, `key_id` (the data key it unlocks), `kdf` (`argon2id`, `raw`), `label`, `created_at` |
| `keys add` | The new key, as one entry of `keys` |
| `keys remove` | `removed`: the ID |
| `keys generate` | `file` |
| `rekey` | `key`: the new key, as one entry of `keys`; `removed`: the IDs of the others |
| `seal` | `sealed`: `path`, `id` |
| `check`, `repair` | `problems`: `kind` (`integrity`, `foreign_key`, `unreachable_node`, `orphaned_blob`, `damaged_content`, `missing_index`, `missing_extension_table`, `unregistered_extension_table`, `extension_foreign_key`, `invalid_text`), `detail`; `ok`. With problems the document goes to stdout and the error to stderr |
| `compact` | `freed`: bytes |
| `clean-copy`, `backup` | `file`, `size` |
| `verify` | `signatures`: as for `sign`, and `status` (`valid`, `changed`, `invalid`, `unverified`), `trusted` (`null` without `--public-key`), `error` (`code`, `message` if `unverified`); `untrusted`: the PATHs, or `container`, without a valid signature by a trusted key (`null` without `--public-key`); `ok`. A failing `verify` writes this document to stdout and the error to stderr |

A sealed name read while locked is `null`, and so are a sealed version's
`comment` and `author`.

## Exit codes and errors

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | The operation failed: `amqhora: CODE: message` on stderr, or `{"error":{"code":…,"message":…}}` with `--json`. A failing `verify`, `check` or `repair` prints its report on stdout first |
| 2 | Wrong usage (unknown option, missing argument, no container file, an unknown location prefix, `host:` where it does not belong, no passphrase for a protected key without a terminal, both `--password-file` and `--unlock-key-file`, no new password without a terminal or two that differ, `rekey` without `--yes` or confirmation) |

Usage errors are written as clap writes its own (`error: …`). Those the
command line finds itself, such as a location prefix where it does not
belong, come as `{"error":{"code":"USAGE",…}}` with `--json`; clap's own
(an unknown option, a missing argument) stay as clap writes them.

CODE is the library's code wherever the format has one, the same in every
implementation: `NOT_FOUND`, `NAME_TAKEN`, `IN_TRASH`, `NOT_A_FOLDER`,
`NOT_A_FILE`, `NOT_WRITABLE`, `NOT_DELETABLE`, `IS_ROOT`, `CYCLE`,
`INVALID_NAME`, `INVALID_MEDIA_TYPE`, `LOCKED`, `WRONG_KEY`, `LAST_KEY`,
`NOT_ENCRYPTED`, `SIGNED`, `NOT_A_CONTAINER`, `CORRUPT` and the others of
[SPECIFICATION.md, section 3.2](../SPECIFICATION.md#3-operations-and-errors).
Messages name nodes by their path (`/` for the root), never by ID, and a
file on the host or over ssh as it was given (`host:out.zip`, or the
container file as `-f` gave it), never with the leading `/` of a container
path. The
command line adds its own for what the format does not cover:

| Code | Meaning |
|---|---|
| `EXISTS` | A local file or one over ssh (or the container for `init`) exists; `cp` to `host:` or `ssh:` needs `-f/--force` |
| `IS_A_FOLDER` | A folder, local directory or directory over ssh without `-r`, or a folder copied to `host:-` |
| `NOT_EMPTY` | `rmdir` of a folder with something in it that is not in the trash |
| `SAME_FILE` | `cp` within the container to the place the source already is (`cp /a /a`, or `cp /a /` for a file in the root), `cp … host:` onto the container's own file or its `-journal`, `-wal` or `-shm` file, or `cp host:…` of the container's own file (also inside a directory); nothing is copied |
| `IO` | A local file or the container file cannot be read or written |
| `INVALID_ARGUMENT` | An option the library refuses, such as a chunk size of 0 |
| `DAMAGED_ARCHIVE` | An archive to import is damaged or not supported |
| `UNPORTABLE_NAME` | `cp` to `host:` of a name that is not a portable file name (above); nothing is written |
| `TOO_LARGE_FOR_ZIP` | An export to a ZIP file cannot hold a name or the size |
| `SIGNING`, `SIGNER` | A signature was discarded because the container changed while signing, or the signer failed |
| `INVALID_KEY` | A file of `--key` or `--public-key` is not a key the command line can use (above), a file of `--unlock-key-file` or `--new-unlock-key-file` is not 32 bytes or 64 hex digits, or a password is not UTF-8. The format's `INVALID_KEY` (a password longer than 1,024 bytes or empty) has the same name |
| `WRONG_PASSPHRASE` | The passphrase of the `--key` file is wrong |
| `INVALID_SIGNATURE` | `verify` found a signature that is `invalid`, or a `changed` container signature |
| `NO_TRUSTED_SIGNATURE` | `verify --public-key` found no valid signature by a trusted key of a PATH's current version, or of the container |
| `READ_ONLY` | `mcp --read-only`: a call of a tool it offers whose command would write (`prop` with a `value` or `delete`). A tool it leaves out is unknown, a JSON-RPC error -32602 |
| `AMBIGUOUS` | `trash restore` or `trash purge` of a path that several nodes in the trash had; give the ID from `trash list` |
| `NOT_TEXT` | `diff` of a version that is not UTF-8 text, holds NUL bytes or is larger than 16 MiB; the MCP tool `read` of a version that is not UTF-8 text, holds NUL bytes or is larger than 1 MiB |
| `PROBLEMS_FOUND` | `check` or `repair` found problems; the report is on stdout |
| `SQLITE`, `CONTENT_CHANGED`, `INTERNAL` | The library's errors outside the format, also when a content reader reports them |
| `USAGE` | Wrong usage found by the command line, with `--json` (see above) |

When `cp` within the container finds a node of the target name: a file
onto a file writes a new version; a folder onto a file is `NOT_A_FOLDER`;
anything onto a folder of that name (`cp -r /A /B` with `/B/A` there) is
`NAME_TAKEN`, as the library reports a name taken in a folder.

## How it is built

The command line is a thin layer: parsing, paths, secrets and output are
its own; every change to a container is a call of the
[Rust library](../impl/rust/README.md). A command that needs behaviour the
format does not define yet needs it in the library first, through the Lean
model ([CLAUDE.md](../CLAUDE.md)).

| File | What it does |
|---|---|
| `main.rs` | Opens the container, runs the command, turns errors into codes and exit codes |
| `args.rs` | Global options, commands and their arguments (`clap`) |
| `paths.rs` | Paths inside the container, and `host:` locations |
| `commands.rs` | `init`, `info`, `ls`, `tree`, `stat`, `mkdir`, `rmdir`, `rm`; `cp` within the container, and which way a `cp` goes (`ssh:` staged through a local copy); `mv`, also into or out of the container |
| `content.rs` | `cat`, and `cp` from and to `host:`, streamed both ways; into the container one write or one import |
| `history.rs` | `log`, `show`, `diff`, `revert`, `checkout`: the versions of a file, named by label or ID; `keep`, how many files keep |
| `remote.rs` | `ssh:` paths: parsing, the listing there that a copy checks against, and files through `ssh HOST cat` and `tar` |
| `mcp.rs` | `mcp`: the tools, each a command line for clap, and `read` and `write` |
| `exchange.rs` | `export`, `import`, `merge`: archives and copies on the host |
| `metadata.rs`, `search.rs` | `prop`, `describe`, `tables`; `search` |
| `trash.rs` | `trash`: lists the trash by walking the tree, restores, purges and empties it |
| `signing.rs`, `keys.rs` | `sign` and `verify`; Ed25519 keys from files, OpenSSH ones included |
| `encryption.rs`, `unlock.rs`, `secret.rs` | `keys`, `rekey` and `seal`; unlocking only when a command meets something sealed; passwords from a file or a prompt |
| `maintenance.rs` | `check`, `repair`, `compact`, `clean-copy`, `backup` |
| `output.rs` | Text, or one JSON document on stdout; errors with their code on stderr |

### Copies over `ssh:`

A file goes through `ssh HOST cat` and a private temporary copy here, so the
other machine needs only a POSIX shell, and ssh's own configuration (keys,
agents, `~/.ssh/config`) applies. A folder (`cp -r`) goes through `tar` at
both ends. A copy there is decided and checked as one to `host:` is: a PATH
that is a directory there takes what is copied (a folder merges into a
directory of the same name), several SRCs need one (`NOT_A_FOLDER`), a
PATH that ends with `/` must be a directory there (`NOT_FOUND`, or
`NOT_A_FOLDER` for a file), a
folder without `-r` is `IS_A_FOLDER`, and nothing there is overwritten
without `-f` (`EXISTS`). Everything is checked before the first write, with
one listing there, so a refused copy changes nothing there. Every file goes
into place by a rename: a file through a temporary file next to it, a
folder's files from a hidden directory that `tar` fills first. So an
interrupted copy leaves a file that `-f` replaces as it was, and nothing
hidden behind. HOST may be an IPv6 address in brackets (`ssh:[::1]:/tmp/x`);
ssh gets it without them. `AMQHORA_SSH` names another program to run in
place of `ssh`.

## Tests

```sh
make cli-test    # integration tests that run the built binary, and media-types' tests
make cli-lint    # cargo fmt --check and clippy -D warnings, also on media-types/
```

The tests in `tests/` run the binary as a user would, one file per group of
commands; `tests/json.rs` checks `--json` across commands, since scripts
rely on its fields; `tests/terminal.rs` runs it on a pseudo-terminal of its
own, to type passwords at its prompts and answer its questions.
`tests/fixtures/keys/` holds fixed test keys ([its README](tests/fixtures/keys/README.md)).

Licence: MIT or Apache-2.0, at your option.
