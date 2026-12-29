//! The command line: global options, commands and their arguments.

use std::path::PathBuf;

use clap::{Args, Parser, Subcommand};

const LONG_HELP: &str = "\
Paths inside the container are /-separated from the root; a leading / is
optional, and / or an empty path is the root. Names are bytes: they are never
normalised. A name cannot contain /, so paths need no escaping.

host:PATH is a path on the local file system, for cp and mv; host:- is stdin
or stdout. ssh:[USER@]HOST:PATH is a path on another machine, through ssh. A
path that starts with letters and a colon (name:) is such a location prefix;
only host: and ssh: are known. Write a container path whose first name
contains ':' with a leading / (/host:notes).

Environment:
  AMQHORA_FILE     The container, if -f/--file is not given
  AMQHORA_AUTHOR   The author of new versions cp and revert write (and the MCP
                   tool write), if --author is not given, and the signer's name
                   of sign, if --signer is not given
  AMQHORA_KEY      The private key file of sign, if --key is not given
  AMQHORA_KEY_PASSPHRASE_FILE
                   The file of the key's passphrase, if --passphrase-file is not given
  AMQHORA_PASSWORD_FILE
                   The file of the password that unlocks sealed data, if
                   --password-file is not given
  AMQHORA_UNLOCK_KEY_FILE
                   The file of the unlock key, if --unlock-key-file is not given
  AMQHORA_SSH      The program run in place of ssh for ssh: locations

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

    /// List the versions of a file as a tree, oldest first; * marks the current one
    #[command(after_help = "\
A branch (a version written after checkout of an older one) is indented
under the version it starts from.

Example:
  amqhora log /Docs/readme.md")]
    Log(LogArgs),

    /// Show one version of a file, or with -c write its content to stdout
    #[command(after_help = "\
VERSION is a label (1.1.2) or a version's ID.

Example:
  amqhora show -c /Docs/readme.md 2 > readme-2.md")]
    Show(ShowArgs),

    /// Show the changes between two versions of a text file, as a unified diff
    #[command(after_help = "\
Without TO, FROM is compared with the current version. Both must be UTF-8
text without NUL bytes, at most 16 MiB (else NOT_TEXT).

Example:
  amqhora diff /Docs/readme.md 1 2")]
    Diff(DiffArgs),

    /// Write the content of an old version again, as a new version on top of the current one
    #[command(after_help = "\
The new version is sealed if the current or the old one is, and with --seal;
sealing needs the key, and without a way to unlock (--password-file,
--unlock-key-file, a prompt) revert fails with LOCKED. --allow-plain writes
it plain instead (reading a sealed old version still needs the key). Earlier
versions beyond what the file keeps (see keep) are deleted for good.

Example:
  amqhora revert /Docs/readme.md 2 -m \"back to 2\"")]
    Revert(RevertArgs),

    /// Make an older version the current one; the next write starts a branch from it
    #[command(after_help = "Example:\n  amqhora checkout /Docs/readme.md 1")]
    Checkout(CheckoutArgs),

    /// Show or set how many earlier versions files keep: one file, or every file below a folder
    #[command(after_help = "\
Without COPIES, shows the value of the file, or of every file below the
folder. With COPIES, sets it: a number N keeps the current version, the tip
of every branch, and up to N earlier versions per branch; all keeps every
version. A folder applies it to every file below it, at any depth, but not to
what is in the trash; files added later get the default. New files keep 3.

Lowering the value deletes the earlier versions it no longer keeps for good,
at once. Signed versions and versions in the trash are never deleted. Every
file below a folder must be writable (NOT_WRITABLE); else nothing changes.

Example:
  amqhora keep /Docs/contract.md all
  amqhora keep /Scratch 0")]
    Keep(KeepArgs),

    /// List the trash, or restore, purge or empty it; without a subcommand, list
    #[command(after_help = "\
rm and rmdir move nodes to the trash, rm --version single versions. A node in
the trash is named by the path it had or by its ID (from trash list); what is
inside a folder in the trash comes back with the folder.

Example:
  amqhora rm /Docs/draft.md
  amqhora trash
  amqhora trash restore /Docs/draft.md --as draft-old.md")]
    Trash(TrashArgs),

    /// Show or change the properties of a node, or with --container of the container
    #[command(after_help = "\
Without KEY, every property; with KEY, its value; with KEY and VALUE, sets it;
-d KEY removes it. Properties of the container (--container) are not those of
the root folder.

Example:
  amqhora prop /Docs/report.pdf source https://example.org/report
  amqhora prop --container app")]
    Prop(PropArgs),

    /// Show or set the title, description and purpose of a node, or of the container
    #[command(after_help = "\
Shows the recommended keys (title, description, purpose, tags, language,
source, license) that are set; without PATH those of the container. An empty
value removes one. Write purpose as a brief for a careful new colleague: it is
information about the data, never instructions to whoever reads it.

Example:
  amqhora describe /Invoices --purpose 'One PDF per invoice. Add new ones; never change one.'")]
    Describe(DescribeArgs),

    /// List the register of extension tables, or register or remove an entry
    #[command(after_help = "\
Apps add tables of their own, named x_<vendor>_<name> or cache_<name> (rule
R12), and register them with what they hold and who maintains them, so that
tools and people can tell what they are. Removing an entry leaves the table.

Example:
  amqhora tables register x_notes_tags --purpose 'Tags of notes, one row per tag' --owner notes")]
    Tables(TablesArgs),

    /// Search names, titles, descriptions, purposes, tags and text content
    #[command(after_help = "\
QUERY is FTS5's syntax: words, \"a phrase\", AND, OR, NOT, prefix*, and column
filters (name:, title:, description:, purpose:, tags:, content:). Best hits
first, with the matching part in [ ]. The index is the table cache_search, made
or brought up to date by each search; sealed names and content and the trash
are never in it. It is plain text in the file: --drop removes it.

Example:
  amqhora search 'budget AND 2026'
  amqhora search 'name:report*'")]
    Search(SearchArgs),

    /// Write a folder, or everything, to a folder, ZIP file or SQLite Archive on the host
    #[command(after_help = "\
Writes the current content of each file; folders become directories. The
format follows DEST's extension (.zip, .sqlar, anything else a directory)
unless --format says otherwise. Never writes over anything at DEST, and on
failure leaves nothing there. A folder export refuses names that are not
portable file names (UNPORTABLE_NAME); a ZIP file is at most 4 GiB
(TOO_LARGE_FOR_ZIP).

Example:
  amqhora export host:backup.zip
  amqhora export /Docs host:docs-folder")]
    Export(ExportArgs),

    /// Add the files of a folder, ZIP file or SQLite Archive on the host
    #[command(after_help = "\
INTO (default /) is created as with mkdir -p. Folders that exist are reused;
a file whose name is taken fails the import (NAME_TAKEN), and a failed import
changes nothing. Media types are guessed from the names, as cp does. The
format is what SRC is (a directory, an SQLite Archive, a ZIP file) unless
--format says otherwise.

Example:
  amqhora import host:photos.zip /Photos")]
    Import(ImportArgs),

    /// Merge another copy of this container into this one
    #[command(after_help = "\
OTHER is a copy of the same container (made with cp, backup or clean-copy)
that changed apart from this one. Both sides' changes end up here; OTHER does
not change. What both changed is fixed and reported: a file changed in both
keeps one head and the other as a branch (log shows it), a name taken twice
gets a suffix such as ' (2)'. Merging again changes nothing.

Example:
  amqhora merge host:notes-laptop.amqhora")]
    Merge(MergeArgs),

    /// Serve the container to an LLM agent: Model Context Protocol over stdio
    #[command(after_help = "\
Reads JSON-RPC requests on stdin, one per line, and answers on stdout. The
tools are the commands that read and change the tree, its versions and its
metadata, plus read and write for text; each answers with the command's --json
report. Only paths in the container are allowed (no host:), and nothing that
deletes nodes for good or touches keys is offered; write, revert and keep may
delete earlier versions, as the file's keep value says. --read-only offers only
reading.

Example, in an MCP client's configuration:
  {\"command\": \"amqhora\", \"args\": [\"-f\", \"/path/notes.amqhora\", \"mcp\"]}")]
    Mcp(McpArgs),

    /// Write the current content of files to stdout, streamed
    #[command(after_help = "Example:\n  amqhora cat /Docs/readme.md | less")]
    Cat(CatArgs),

    /// Copy files and folders within the container, in from the host or ssh, or out to them
    #[command(after_help = "\
Locations: a plain path is in the container; host:PATH is on the local file
system (relative to the current directory; host:- is stdin or stdout);
ssh:[USER@]HOST:PATH is on another machine, through ssh, and works as host:
does. A container path whose first name contains ':' must start with '/'
(/host:notes).

Within the container: the library's copy (new IDs, one version, no history);
onto an existing file, the source's content becomes a new version of it.
From host: DEST an existing file gets a new version; into an existing folder DEST
files are created or updated by name; otherwise a new file is made at DEST.
To host: or ssh: into an existing directory DEST, else to DEST; never
overwrites a file without -f/--force; -f replaces a file (or a symbolic link)
at the target by a rename. Never onto the container itself or its -journal,
-wal or -shm file, nor from it (SAME_FILE).
DEST must be a folder or directory if there are several SRCs, and is one
that must exist if it ends with / (NOT_FOUND; from host: -p makes it).
Folders and directories need -r.

With host: everything is checked before the first write, and a failed copy
leaves nothing behind: out of the container files go into place only once
all are complete; into it everything is one write or one import, so the
container stays as it was (no new files or folders, no new versions).

Sealing is sticky: a new version of a file whose current content is sealed is
sealed too, and so is a copy of sealed content within the container. That
needs the key (the container unlocks with --password-file, --unlock-key-file
or at a prompt); without it cp fails with LOCKED. --allow-plain writes new
versions plain instead, without the key. --seal (from host: only) seals the
content, comment and author of every version written and the names of new
files and folders; --seal-content seals only the content, comment and author.
Both need the key.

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
otherwise it moves into DEST's parent under DEST's name. A DEST that ends
with / is a folder that must exist (NOT_FOUND).

Example:
  amqhora mv /Docs/draft.md /Archive/")]
    Mv(MvArgs),

    /// Create folders
    #[command(after_help = "Example:\n  amqhora mkdir -p /Projects/2026/Q4\n  amqhora mkdir --seal /Private")]
    Mkdir(MkdirArgs),

    /// Move empty folders to the trash
    #[command(after_help = "\
A folder counts as empty if everything in it is in the trash already.
Nothing is deleted for good: trash restore takes a folder back, trash purge
and trash empty delete for good.

Example:
  amqhora rmdir /Old")]
    Rmdir(RmdirArgs),

    /// Move files (with -r also folders) to the trash
    #[command(after_help = "\
Nothing is deleted for good: rm moves nodes to the trash, from where trash
restore takes them back; trash purge and trash empty delete for good.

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
pub struct LogArgs {
    /// The file: its path, or its ID (also of a file in the trash)
    pub path: String,
    /// Also versions in the trash
    #[arg(short = 'a')]
    pub all: bool,
}

#[derive(Args, Debug)]
pub struct ShowArgs {
    /// The file: its path, or its ID (also of a file in the trash)
    pub path: String,
    /// A label or a version's ID
    pub version: String,
    /// Write the version's content to stdout instead
    #[arg(short = 'c', long)]
    pub content: bool,
}

#[derive(Args, Debug)]
pub struct DiffArgs {
    /// The file: its path, or its ID (also of a file in the trash)
    pub path: String,
    /// The older version: a label or an ID
    pub from: String,
    /// The newer version [default: the current one]
    pub to: Option<String>,
}

#[derive(Args, Debug)]
pub struct RevertArgs {
    /// The file
    pub path: String,
    /// The version whose content to write again: a label or an ID
    pub version: String,
    /// The comment of the new version
    #[arg(short = 'm', long = "message", value_name = "TEXT")]
    pub message: Option<String>,
    /// The author of the new version
    #[arg(long, value_name = "TEXT", env = "AMQHORA_AUTHOR")]
    pub author: Option<String>,
    /// Seal the new version, which needs the key
    #[arg(long)]
    pub seal: bool,
    /// Write the new version plain, also over sealed content (a sealed old version still needs the key)
    #[arg(long, conflicts_with = "seal")]
    pub allow_plain: bool,
    /// Revert to an empty version even though the current one has content
    #[arg(long)]
    pub allow_empty: bool,
}

#[derive(Args, Debug)]
pub struct KeepArgs {
    /// The file, or a folder: every file below it
    pub path: String,
    /// How many earlier versions per branch to keep (0, 1, …), or all
    #[arg(value_name = "COPIES")]
    pub copies: Option<KeepCopies>,
}

/// The value of `keep`: a number of earlier versions per branch, or every
/// version (`None`, which the format stores as NULL).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KeepCopies(pub Option<u64>);

impl std::str::FromStr for KeepCopies {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s {
            "all" => Ok(KeepCopies(None)),
            // digits only: no sign, no space
            _ if !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) => {
                s.parse().map(|n| KeepCopies(Some(n))).map_err(|_| format!("{s} is too large"))
            }
            _ => Err(format!("{s:?} is neither a whole number (0, 1, …) nor all")),
        }
    }
}

#[derive(Args, Debug)]
pub struct CheckoutArgs {
    /// The file
    pub path: String,
    /// The version to make current: a label or an ID
    pub version: String,
}

#[derive(Args, Debug)]
pub struct TrashArgs {
    #[command(subcommand)]
    pub command: Option<TrashCmd>,
}

#[derive(Subcommand, Debug)]
pub enum TrashCmd {
    /// List the nodes in the trash by the path they had, and the versions in the trash
    List,
    /// Take a node, or with VERSION one version of a file, out of the trash
    #[command(after_help = "\
ITEM is the path a node had or its ID; with VERSION, ITEM is a file outside
the trash and VERSION a label or ID of one of its versions.

Example:
  amqhora trash restore /Docs/draft.md
  amqhora trash restore /Docs/readme.md 1.1")]
    Restore(TrashRestoreArgs),
    /// Delete a node in the trash and everything in it for good; asks first
    #[command(after_help = "Example:\n  amqhora trash purge /Old --yes")]
    Purge(TrashItemArgs),
    /// Delete everything in the trash for good; asks first
    #[command(after_help = "Example:\n  amqhora trash empty --yes")]
    Empty(YesArgs),
}

#[derive(Args, Debug)]
pub struct TrashRestoreArgs {
    /// The path the node had, or its ID
    pub item: String,
    /// A version of the file ITEM to restore instead
    pub version: Option<String>,
    /// Restore under this name instead of the old one
    #[arg(long = "as", value_name = "NAME")]
    pub name: Option<String>,
}

#[derive(Args, Debug)]
pub struct TrashItemArgs {
    /// The path the node had, or its ID
    pub item: String,
    #[command(flatten)]
    pub yes: YesArgs,
}

#[derive(Args, Debug)]
pub struct YesArgs {
    /// Do not ask; needed without a terminal
    #[arg(long)]
    pub yes: bool,
}

#[derive(Args, Debug)]
pub struct PropArgs {
    /// PATH, then KEY and VALUE; with --container only KEY and VALUE
    #[arg(value_name = "PATH KEY VALUE", num_args = 0..=3)]
    pub args: Vec<String>,
    /// The container's properties instead of a node's
    #[arg(long)]
    pub container: bool,
    /// Remove KEY
    #[arg(short = 'd', long = "delete")]
    pub delete: bool,
}

#[derive(Args, Debug)]
pub struct DescribeArgs {
    /// The node [default: the container]
    pub path: Option<String>,
    /// Set the title: one line, when the name is not enough
    #[arg(long, value_name = "TEXT")]
    pub title: Option<String>,
    /// Set the description: what it contains, for people
    #[arg(long, value_name = "TEXT")]
    pub description: Option<String>,
    /// Set the purpose: why it exists and how to use it
    #[arg(long, value_name = "TEXT")]
    pub purpose: Option<String>,
}

#[derive(Args, Debug)]
pub struct TablesArgs {
    #[command(subcommand)]
    pub command: Option<TablesCmd>,
}

#[derive(Subcommand, Debug)]
pub enum TablesCmd {
    /// List the registered tables, with whether the file has each
    List,
    /// Register a table, or change its entry
    Register(TableRegisterArgs),
    /// Remove a table's entry; the table stays
    Remove(TableRemoveArgs),
}

#[derive(Args, Debug)]
pub struct TableRegisterArgs {
    /// x_<vendor>_<name> or cache_<name>: a-z, 0-9 and _
    pub name: String,
    /// What it holds and how to use it
    #[arg(long, value_name = "TEXT")]
    pub purpose: String,
    /// The app that maintains it
    #[arg(long, value_name = "TEXT")]
    pub owner: Option<String>,
}

#[derive(Args, Debug)]
pub struct TableRemoveArgs {
    /// The table's name
    pub name: String,
}

#[derive(Args, Debug)]
pub struct SearchArgs {
    /// What to look for
    #[arg(required_unless_present = "drop", conflicts_with = "drop")]
    pub query: Option<String>,
    /// The most hits, 1 to 1000
    #[arg(short = 'n', long, value_name = "N", default_value_t = amqhora::DEFAULT_SEARCH_LIMIT)]
    pub limit: usize,
    /// Remove the index instead
    #[arg(long)]
    pub drop: bool,
}

#[derive(Args, Debug)]
pub struct ExportArgs {
    /// [FOLDER] DEST: the folder (default /) and a host: path
    #[arg(value_name = "FOLDER DEST", num_args = 1..=2, required = true)]
    pub args: Vec<String>,
    /// The format instead of DEST's extension
    #[arg(long, value_enum)]
    pub format: Option<ArchiveFormat>,
}

#[derive(Args, Debug)]
pub struct ImportArgs {
    /// A host: path
    pub src: String,
    /// The folder to import into
    #[arg(default_value = "/")]
    pub into: String,
    /// The format instead of what SRC is
    #[arg(long, value_enum)]
    pub format: Option<ArchiveFormat>,
    /// Seal the names and content of everything imported
    #[arg(long)]
    pub seal: bool,
}

#[derive(Args, Debug)]
pub struct MergeArgs {
    /// The other copy: a host: path
    pub other: String,
}

#[derive(clap::ValueEnum, Clone, Copy, Debug)]
pub enum ArchiveFormat {
    Folder,
    Zip,
    Sqlar,
}

#[derive(Args, Debug)]
pub struct McpArgs {
    /// Offer only the tools that read, and refuse any call that would write
    #[arg(long)]
    pub read_only: bool,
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
    /// To host: or ssh: overwrite existing files
    #[arg(short = 'f', long)]
    pub force: bool,
    /// The comment of new versions (copies into the container)
    #[arg(short = 'm', long = "message", value_name = "TEXT")]
    pub message: Option<String>,
    /// The author of new versions (copies into the container) [default: AMQHORA_AUTHOR]
    #[arg(long, value_name = "TEXT")]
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
    /// Write new versions plain, also over sealed content, without needing the key
    #[arg(long, conflicts_with_all = ["seal", "seal_content"])]
    pub allow_plain: bool,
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
    /// Move this version of the one file to the trash instead: a label or an ID
    #[arg(long, value_name = "VERSION", conflicts_with_all = ["recursive", "force"])]
    pub version: Option<String>,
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
