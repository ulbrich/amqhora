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

Example:
  amqhora cp -m \"Second draft\" host:draft.md /Docs/readme.md
  tar c src | amqhora cp --type application/x-tar host:- /Backups/src.tar
  amqhora cp -r /Docs host:docs-copy
  amqhora cp -r /Docs /Archive/Docs-2026")]
    Cp(CpArgs),

    /// Rename or move a file or folder
    #[command(after_help = "\
If DEST is an existing folder, SRC moves into it under its own name;
otherwise it moves into DEST's parent under DEST's name.

Example:
  amqhora mv /Docs/draft.md /Archive/")]
    Mv(MvArgs),

    /// Create folders
    #[command(after_help = "Example:\n  amqhora mkdir -p /Projects/2026/Q4")]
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

    /// Generate the autocompletion script for amqhora for the specified shell
    #[command(
        long_about = "Generate the autocompletion script for amqhora for the specified shell.\n\
                      See each sub-command's help for details on how to use the generated script.",
        arg_required_else_help = true
    )]
    Completion(CompletionArgs),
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
