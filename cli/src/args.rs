//! The command line: global options, commands and their arguments.

use std::path::PathBuf;

use clap::{Args, Parser, Subcommand};

const LONG_HELP: &str = "\
Paths inside the container are /-separated from the root; a leading / is
optional, and / or an empty path is the root. Names are bytes: they are never
normalised. A name cannot contain /, so paths need no escaping.

host:PATH is a path on the local file system, for cp; host:- is stdin or
stdout. A path that starts with letters and a colon (name:) is such a location
prefix; only host: is known. Write a container path whose first name contains
':' with a leading / (/host:notes).

Environment:
  AMQHORA_FILE     The container, if -f/--file is not given
  AMQHORA_AUTHOR   The author of new versions cp writes, if --author is not given,
                   and the signer's name of sign, if --signer is not given
  AMQHORA_KEY      The private key file of sign, if --key is not given
  AMQHORA_KEY_PASSPHRASE_FILE
                   The file of the key's passphrase, if --passphrase-file is not given
  AMQHORA_PASSWORD_FILE
                   The file of the password that unlocks sealed data, if
                   --password-file is not given
  AMQHORA_UNLOCK_KEY_FILE
                   The file of the unlock key, if --unlock-key-file is not given

Sealed data: a command that needs the key asks for the password on the
terminal unless --password-file or --unlock-key-file gives the secret; without
a terminal it fails with LOCKED. Commands that only show names unlock only
with a secret given, and never ask.

Exit codes:
  0  success
  1  an operation failed: `amqhora: CODE: message` on stderr, or
     {\"error\":{\"code\":…,\"message\":…}} with --json
  2  wrong usage

Example:
  export AMQHORA_FILE=notes.amqhora
  amqhora init && amqhora cp -p host:report.pdf /Docs/ && amqhora ls -l /Docs";

/// Lists, reads and writes the folders and versioned files of an Amqhora
/// container.
#[derive(Parser, Debug)]
#[command(name = "amqhora", version, after_long_help = LONG_HELP)]
pub struct Cli {
    /// The container file; give it before the command
    #[arg(short = 'f', long = "file", value_name = "PATH", env = "AMQHORA_FILE")]
    pub file: Option<PathBuf>,

    /// Print one JSON document on stdout; errors as JSON on stderr
    #[arg(long, global = true)]
    pub json: bool,

    /// The file whose first line is the password that unlocks sealed data [default: ask on the terminal]
    #[arg(long, global = true, value_name = "FILE", env = "AMQHORA_PASSWORD_FILE")]
    pub password_file: Option<PathBuf>,

    /// The file of the 256-bit unlock key: 32 bytes, or 64 hex digits (not an SSH key)
    #[arg(long, global = true, value_name = "FILE", env = "AMQHORA_UNLOCK_KEY_FILE")]
    pub unlock_key_file: Option<PathBuf>,

    #[command(subcommand)]
    pub command: Cmd,
}

#[derive(Subcommand, Debug)]
pub enum Cmd {
    /// Create a new container at the file; fails if the file exists
    #[command(after_help = "Example:\n  amqhora -f notes.amqhora init --document-type application/x-notes")]
    Init(InitArgs),

    /// Show the container's metadata, title and purpose
    #[command(after_help = "Example:\n  amqhora -f notes.amqhora info")]
    Info,

    /// List a folder, sorted by name; folders end in /
    #[command(after_help = "Example:\n  amqhora ls -l /Docs")]
    Ls(LsArgs),

    /// Show a folder and everything in it as an indented tree
    #[command(after_help = "Example:\n  amqhora tree /Docs")]
    Tree(TreeArgs),

    /// Show everything about one file or folder
    #[command(after_help = "Example:\n  amqhora stat /Docs/readme.md")]
    Stat(StatArgs),

    /// Write the current content of files to stdout, streamed
    #[command(after_help = "Example:\n  amqhora cat /Docs/readme.md | less")]
    Cat(CatArgs),

    /// Copy files and folders within the container, in from the host, or out to it
    #[command(after_help = "\
Locations: a plain path is in the container; host:PATH is on the local file
system (relative to the current directory; host:- is stdin or stdout). A
container path whose first name contains ':' must start with '/' (/host:notes).

Within the container: the library's copy (new IDs, one version, no history);
onto an existing file, the source's content becomes a new version of it.
From host: DEST an existing file gets a new version; into an existing folder DEST
(or one written with a trailing /) files are created or updated by name;
otherwise a new file is made at DEST.
To host: never overwrites a local file without -f/--force; -f replaces a
symbolic link at the target with the file. Never onto the container itself
or its -journal, -wal or -shm file, nor from it (SAME_FILE).
DEST must be a folder or directory if there are several SRCs. Folders and
directories need -r.

--seal (from host: only) seals the content, comment and author of every version
written and the names of new files and folders; --seal-content seals only the
content, comment and author. A new version of a file whose content is sealed
is always sealed. Sealing needs the container unlocked.

Example:
  amqhora cp -m \"Second draft\" host:draft.md /Docs/readme.md
  tar c src | amqhora cp --type application/x-tar host:- /Backups/src.tar
  amqhora cp -r /Docs host:docs-copy
  amqhora cp -r /Docs /Archive/Docs-2026
  amqhora --password-file pw.txt cp --seal host:salary.xlsx /Private/")]
    Cp(CpArgs),

    /// Rename or move a file or folder
    #[command(after_help = "\
If DEST is an existing folder, SRC moves into it under its own name;
otherwise it moves into DEST's parent under DEST's name.

Example:
  amqhora mv /Docs/draft.md /Archive/")]
    Mv(MvArgs),

    /// Create folders
    #[command(after_help = "Example:\n  amqhora mkdir -p /Projects/2026/Q4\n  amqhora mkdir --seal /Private")]
    Mkdir(MkdirArgs),

    /// Move empty folders to the trash
    #[command(after_help = "\
A folder counts as empty if everything in it is in the trash already.
Nothing is deleted for good; trash commands are planned.

Example:
  amqhora rmdir /Old")]
    Rmdir(RmdirArgs),

    /// Move files (with -r also folders) to the trash
    #[command(after_help = "\
Nothing is deleted for good: rm moves nodes to the trash, from where they can be
restored. Trash commands (list, restore, purge, empty) are planned.

Example:
  amqhora rm -r /Docs/old")]
    Rm(RmArgs),

    /// Sign the current version of files, or the whole container, with an Ed25519 key
    #[command(after_help = "\
The key file is an OpenSSH private key of type ssh-ed25519 (ssh-keygen -t
ed25519), a file of the 32-byte Ed25519 seed, or the seed as 64 hex digits.
The passphrase of a protected OpenSSH key is the first line of
--passphrase-file, else typed at a prompt on the terminal. Neither the key nor
the passphrase ever comes from the command line itself.

The signer's name is --signer, else AMQHORA_AUTHOR, else the OpenSSH key's
comment; --signer '' signs without a name. A signature does not make a file
read-only, and a signed version is never pruned.

Example:
  amqhora sign --key ~/.ssh/id_ed25519 /Docs/contract.pdf
  amqhora sign --key ~/.ssh/id_ed25519 --container")]
    Sign(SignArgs),

    /// Check signatures: every one in the container, or those of files
    #[command(after_help = "\
Without PATH, every signature in the container; with PATH, the signatures of
every version of those files. Each is valid, changed (a container signature
whose files changed since), invalid, or unverified (the library could not
check it, e.g. LOCKED).

--public-key FILE names trusted keys: OpenSSH public key lines
(ssh-ed25519 AAAA…, as in authorized_keys) or 64 hex digits per line.

Fails (exit code 1) if a signature is not valid (INVALID_SIGNATURE, or the
library's code), or, with --public-key, if the current version of a PATH,
or the container without PATH, has no valid signature by a trusted key
(NO_TRUSTED_SIGNATURE). The report is printed first.

Example:
  amqhora verify --public-key ~/.ssh/id_ed25519.pub /Docs/contract.pdf")]
    Verify(VerifyArgs),

    /// List, add and remove the passwords and unlock keys of sealed data
    #[command(after_help = "\
Without a subcommand, lists them, as keys list does. A password or a 256-bit
unlock key unwraps the data key that seals names and content. An SSH or
signing key cannot unlock: an unlock key is a secret of its own.

The first password or key creates the data key; adding another needs the
container unlocked (--password-file, --unlock-key-file, or the prompt).

Example:
  amqhora keys add --new-password --label 'Jane'
  amqhora keys generate recovery.key
  amqhora keys add --new-unlock-key-file recovery.key --label 'recovery key'
  amqhora keys")]
    Keys(KeysArgs),

    /// Replace the data key; every other password and unlock key stops working
    #[command(after_help = "\
Makes a new data key, wrapped only with the new password or unlock key, removes
every other password and key, and seals everything sealed again with the new
key. Whoever knew a removed password or key, or had the old data key, cannot
read what is sealed from now on (but keeps any copy of the file made before).
A signed sealed version blocks it (SIGNED).

Asks for confirmation on a terminal; without one, --yes is required.

Example:
  amqhora rekey --new-password-file new-password.txt --label 'after audit'")]
    Rekey(RekeyArgs),

    /// Seal what is stored under paths: names, content, comments, authors
    #[command(after_help = "\
Seals the names (never the root's), the content, comments and authors of every
version, and the previews of each node and everything below it, also in the
trash. Sealing / seals the whole container. Needs the container unlocked; a
version signed while plain blocks it (SIGNED).

Example:
  amqhora seal /Private")]
    Seal(SealArgs),

    /// Look for damage in the container file; fails if it finds any
    #[command(after_help = "\
Reports one problem per line, as KIND: DETAIL, and fails with PROBLEMS_FOUND
(exit code 1) after the report if there is any. Besides damage of the file
it reports what apps' own tables break of rule R12: a table x_... that is not
registered, and a foreign key to a core table that does not use its primary
key and ON DELETE CASCADE. Run it in a test after an app's migrations.

--content also reads every blob and checks its hash, which reads the whole
file. Sealed content is checked only with --password-file or
--unlock-key-file; without them only its chunk sizes are.

Example:
  amqhora check --content")]
    Check(CheckArgs),

    /// Fix what can be fixed without losing anything; reports what is left
    #[command(after_help = "\
Creates missing optimisation indexes, rebuilds the indexes, and removes
content no version uses and rows that belong to nothing. Then reports what
check still finds, and fails with PROBLEMS_FOUND if anything is left:
damaged content and broken nodes or versions need a backup. It never changes
apps' own tables.

Example:
  amqhora repair")]
    Repair(CheckArgs),

    /// Give the space of deleted data back to the file system
    #[command(after_help = "Example:\n  amqhora compact")]
    Compact,

    /// Write a copy to share: without the trash, old versions and derived tables
    #[command(after_help = "\
Leaves out the trash, soft-deleted versions, tombstones, unused content,
container signatures and every cache_ table such as the search index, and,
without --history, every version but the current one of each file. The copy
gets a new container ID. Sealed data stays sealed with the same keys. Apps'
x_ tables are copied as they are.

FILE must not exist (EXISTS) and must not be the container or its -journal,
-wal or -shm file (SAME_FILE).

Example:
  amqhora clean-copy --history ~/Shared/notes.amqhora")]
    CleanCopy(CleanCopyArgs),

    /// Write a complete copy of the container to a new file, also while others use it
    #[command(after_help = "\
Copies everything, the trash, history, keys and apps' own tables included, as
one consistent snapshot (VACUUM INTO): other processes may go on reading and
writing the container meanwhile. The copy is in journal mode DELETE, as a
file at rest must be (R6), and is opened as a container to check it before
it gets its name; on failure nothing is left behind.

FILE must not exist (EXISTS) and must not be the container or its -journal,
-wal or -shm file (SAME_FILE).

Example:
  amqhora backup /backups/notes-2026-12-13.amqhora")]
    Backup(BackupArgs),

    /// Generate the autocompletion script for amqhora for the specified shell
    #[command(
        long_about = "Generate the autocompletion script for amqhora for the specified shell.\n\
                      See each sub-command's help for details on how to use the generated script.",
        arg_required_else_help = true
    )]
    Completion(CompletionArgs),
}

#[derive(Args, Debug)]
pub struct KeysArgs {
    #[command(subcommand)]
    pub command: Option<KeysCmd>,
}

#[derive(Subcommand, Debug)]
pub enum KeysCmd {
    /// List the passwords and unlock keys: ID, kind, time and label, no secrets
    List,
    /// Add a password or unlock key
    #[command(after_help = "\
The first one creates the data key and needs no unlocking; any later one needs
the container unlocked with an existing password or key.

Example:
  amqhora keys add --new-password --label Jane
  amqhora --password-file pw.txt keys add --new-unlock-key-file recovery.key --label 'recovery key'")]
    Add(KeyAddArgs),
    /// Remove a password or unlock key by its ID; the last one stays
    #[command(after_help = "Example:\n  amqhora keys remove 019b0c2e-5d1a-7f00-8000-000000000001")]
    Remove(KeyRemoveArgs),
    /// Write a new random unlock key to a file (mode 0600); never overwrites
    #[command(after_help = "\
Writes 32 random bytes from the operating system as 64 hex digits. The file is
the secret: keep it safe. It does not change any container; add it with
keys add --new-unlock-key-file FILE.

Example:
  amqhora keys generate ~/.config/amqhora/notes.key")]
    Generate(KeyGenerateArgs),
}

/// The new secret of `keys add` and `rekey`: exactly one.
#[derive(Args, Debug)]
#[group(required = true, multiple = false)]
pub struct NewSecret {
    /// Ask for a new password on the terminal, twice
    #[arg(long)]
    pub new_password: bool,
    /// The file whose first line is the new password
    #[arg(long, value_name = "FILE")]
    pub new_password_file: Option<PathBuf>,
    /// The file of a new 256-bit unlock key: 32 bytes, or 64 hex digits
    #[arg(long, value_name = "FILE")]
    pub new_unlock_key_file: Option<PathBuf>,
}

#[derive(Args, Debug)]
pub struct KeyAddArgs {
    #[command(flatten)]
    pub secret: NewSecret,
    /// What it is, e.g. 'recovery key' (at most 1 KiB)
    #[arg(long, value_name = "TEXT", default_value = "")]
    pub label: String,
}

#[derive(Args, Debug)]
pub struct KeyRemoveArgs {
    /// The ID of the password or key, as keys lists it
    pub id: String,
}

#[derive(Args, Debug)]
pub struct KeyGenerateArgs {
    /// The new file; it must not exist
    pub file: PathBuf,
}

#[derive(Args, Debug)]
pub struct RekeyArgs {
    #[command(flatten)]
    pub secret: NewSecret,
    /// What the new password or key is (at most 1 KiB)
    #[arg(long, value_name = "TEXT", default_value = "")]
    pub label: String,
    /// Do not ask for confirmation
    #[arg(long)]
    pub yes: bool,
}

#[derive(Args, Debug)]
pub struct SealArgs {
    /// The files and folders to seal, with everything in them
    #[arg(required = true)]
    pub paths: Vec<String>,
}

#[derive(Args, Debug)]
pub struct CompletionArgs {
    #[command(subcommand)]
    pub shell: CompletionShell,
}

/// The shells `completion` writes a script for.
#[derive(Subcommand, Debug, Clone, Copy)]
pub enum CompletionShell {
    /// Generate the autocompletion script for bash
    #[command(long_about = BASH_HELP)]
    Bash,
    /// Generate the autocompletion script for fish
    #[command(long_about = FISH_HELP)]
    Fish,
    /// Generate the autocompletion script for powershell
    #[command(long_about = POWERSHELL_HELP)]
    Powershell,
    /// Generate the autocompletion script for zsh
    #[command(long_about = ZSH_HELP)]
    Zsh,
}

const BASH_HELP: &str = "\
Generate the autocompletion script for the bash shell.

This script depends on the 'bash-completion' package.
If it is not installed already, you can install it via your OS's package manager.

To load completions in your current shell session:

    source <(amqhora completion bash)

To load completions for every new session, execute once:

  Linux:
    amqhora completion bash > /etc/bash_completion.d/amqhora

  macOS:
    amqhora completion bash > $(brew --prefix)/etc/bash_completion.d/amqhora

You will need to start a new shell for this setup to take effect.";

const ZSH_HELP: &str = "\
Generate the autocompletion script for the zsh shell.

If shell completion is not already enabled in your environment you will need
to enable it. You can execute the following once:

    echo \"autoload -U compinit; compinit\" >> ~/.zshrc

To load completions in your current shell session:

    source <(amqhora completion zsh)

To load completions for every new session, execute once:

  Linux:
    amqhora completion zsh > \"${fpath[1]}/_amqhora\"

  macOS:
    amqhora completion zsh > $(brew --prefix)/share/zsh/site-functions/_amqhora

You will need to start a new shell for this setup to take effect.";

const FISH_HELP: &str = "\
Generate the autocompletion script for the fish shell.

To load completions in your current shell session:

    amqhora completion fish | source

To load completions for every new session, execute once:

    amqhora completion fish > ~/.config/fish/completions/amqhora.fish

You will need to start a new shell for this setup to take effect.";

const POWERSHELL_HELP: &str = "\
Generate the autocompletion script for powershell.

To load completions in your current shell session:

    amqhora completion powershell | Out-String | Invoke-Expression

To load completions for every new session, add the output of the above command
to your powershell profile.";

#[derive(Args, Debug)]
pub struct InitArgs {
    /// Bytes per stored chunk of content (default 4 MiB)
    #[arg(long, value_name = "BYTES")]
    pub chunk_size: Option<u64>,
    /// The media type of the app's documents, e.g. application/x-notes
    #[arg(long, value_name = "MEDIA_TYPE")]
    pub document_type: Option<String>,
    /// The creator written to the container [default: amqhora-cli <version>]
    #[arg(long, value_name = "TEXT")]
    pub created_by: Option<String>,
}

#[derive(Args, Debug)]
pub struct LsArgs {
    /// The folder or file to list [default: the root]
    #[arg(default_value = "")]
    pub path: String,
    /// Long format: type, size, version, modification time (UTC) and flags
    #[arg(short = 'l')]
    pub long: bool,
    /// Include nodes in the trash, marked
    #[arg(short = 'a')]
    pub all: bool,
}

#[derive(Args, Debug)]
pub struct TreeArgs {
    /// The folder to show [default: the root]
    #[arg(default_value = "")]
    pub path: String,
}

#[derive(Args, Debug)]
pub struct StatArgs {
    /// The file or folder
    pub path: String,
}

#[derive(Args, Debug)]
pub struct CatArgs {
    /// The files to write out, in order
    #[arg(required = true)]
    pub paths: Vec<String>,
}

#[derive(Args, Debug)]
pub struct CpArgs {
    /// What to copy, then where to; host:PATH is on the local file system
    #[arg(required = true, num_args = 2.., value_name = "SRC... DEST")]
    pub args: Vec<String>,
    /// Copy folders and directories with everything in them
    #[arg(short = 'r')]
    pub recursive: bool,
    /// To host: overwrite existing local files
    #[arg(short = 'f', long)]
    pub force: bool,
    /// The comment of new versions (copies into the container)
    #[arg(short = 'm', long = "message", value_name = "TEXT")]
    pub message: Option<String>,
    /// The author of new versions (copies into the container)
    #[arg(long, value_name = "TEXT", env = "AMQHORA_AUTHOR")]
    pub author: Option<String>,
    /// From host: the media type [default: the file's current one, else guessed from the extension]
    #[arg(long = "type", value_name = "MEDIA_TYPE")]
    pub media_type: Option<String>,
    /// From host: create missing parent folders
    #[arg(short = 'p')]
    pub parents: bool,
    /// From host: seal the content, comment and author, and the names of new files and folders
    #[arg(long)]
    pub seal: bool,
    /// From host: seal the content, comment and author only; new names stay plain
    #[arg(long, conflicts_with = "seal")]
    pub seal_content: bool,
}

#[derive(Args, Debug)]
pub struct MvArgs {
    /// What to move or rename
    pub src: String,
    /// Where to, or the new name
    pub dest: String,
}

#[derive(Args, Debug)]
pub struct MkdirArgs {
    /// The folders to create
    #[arg(required = true)]
    pub paths: Vec<String>,
    /// Create missing parents; no error if the folder exists
    #[arg(short = 'p')]
    pub parents: bool,
    /// Seal the names of the folders created
    #[arg(long)]
    pub seal: bool,
}

#[derive(Args, Debug)]
pub struct RmdirArgs {
    /// The empty folders
    #[arg(required = true)]
    pub paths: Vec<String>,
}

#[derive(Args, Debug)]
pub struct RmArgs {
    /// The files (with -r also folders)
    #[arg(required = true)]
    pub paths: Vec<String>,
    /// Also folders, with everything in them
    #[arg(short = 'r')]
    pub recursive: bool,
    /// Ignore paths that do not exist
    #[arg(short = 'f')]
    pub force: bool,
}

#[derive(Args, Debug)]
pub struct SignArgs {
    /// The files whose current version to sign
    #[arg(required_unless_present = "container", conflicts_with = "container")]
    pub paths: Vec<String>,
    /// Sign the whole container instead: every file outside the trash with its current version
    #[arg(long)]
    pub container: bool,
    /// The private key file: OpenSSH (ssh-ed25519), or the 32-byte seed raw or in hex
    #[arg(long, value_name = "FILE", env = "AMQHORA_KEY")]
    pub key: PathBuf,
    /// The file whose first line is the passphrase of the key [default: ask on the terminal]
    #[arg(long, value_name = "FILE", env = "AMQHORA_KEY_PASSPHRASE_FILE")]
    pub passphrase_file: Option<PathBuf>,
    /// The signer's name [default: AMQHORA_AUTHOR, else the OpenSSH key's comment]
    #[arg(long, value_name = "NAME")]
    pub signer: Option<String>,
}

#[derive(Args, Debug)]
pub struct VerifyArgs {
    /// The files whose signatures to check, of every version [default: every signature]
    pub paths: Vec<String>,
    /// A file of trusted public keys (OpenSSH lines or hex); may be given more than once
    #[arg(long = "public-key", value_name = "FILE")]
    pub public_keys: Vec<PathBuf>,
}

#[derive(Args, Debug)]
pub struct CheckArgs {
    /// Also read every blob and check its hash; reads the whole file
    #[arg(long)]
    pub content: bool,
}

#[derive(Args, Debug)]
pub struct CleanCopyArgs {
    /// The new file
    pub file: PathBuf,
    /// Keep every version that is not in the trash, not only the current one
    #[arg(long)]
    pub history: bool,
}

#[derive(Args, Debug)]
pub struct BackupArgs {
    /// The new file
    pub file: PathBuf,
}
