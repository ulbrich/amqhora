//! `amqhora`: the command line of Amqhora containers, on top of the Rust
//! library. See `cli/README.md`.

mod args;
mod commands;
mod content;
mod encryption;
mod exchange;
mod history;
mod keys;
mod maintenance;
mod mcp;
mod metadata;
mod output;
mod paths;
mod remote;
mod search;
mod secret;
mod signing;
mod trash;
mod unlock;

use std::path::PathBuf;
use std::process::ExitCode;

use clap::{CommandFactory, Parser};

use args::{Cli, Cmd};
use output::{Failure, Report};

fn main() -> ExitCode {
    let cli = Cli::parse();
    if let Cmd::Completion(a) = &cli.command {
        return completion(a.shell);
    }
    let result = match &cli.command {
        Cmd::Keys(args::KeysArgs { command: Some(args::KeysCmd::Generate(a)) }) => encryption::generate(a),
        _ => execute(cli.file, cli.password_file, cli.unlock_key_file, cli.command),
    };
    match result {
        Ok(Report::Done { text, json }) => {
            output::print(cli.json, &text, &json);
            ExitCode::SUCCESS
        }
        Ok(Report::Streamed) => ExitCode::SUCCESS,
        Ok(Report::Failed { text, json, failure }) => {
            output::print(cli.json, &text, &json);
            failure.print(cli.json);
            ExitCode::from(failure.code.exit_code())
        }
        Err(f) => {
            f.print(cli.json);
            ExitCode::from(f.code.exit_code())
        }
    }
}

/// Runs a command on the container `file`: the usage checks first, then
/// the container is opened (created by `init`), then the command runs. The
/// secret files are read only if the command needs the data key.
fn execute(
    file: Option<PathBuf>,
    password_file: Option<PathBuf>,
    unlock_key_file: Option<PathBuf>,
    command: Cmd,
) -> Result<Report, Failure> {
    let Some(file) = file else {
        return Err(Failure::usage(
            "no container file: give -f/--file PATH or set the environment variable AMQHORA_FILE",
        ));
    };
    unlock::init(password_file, unlock_key_file, &file)?;
    let locations = check_locations(&command)?;
    match command {
        Cmd::Init(a) => commands::init(&file, a),
        command => match amqhora::Container::open(&file, open_options(&command)) {
            Err(e) => Err(Failure::from(e).at(&file.display().to_string())),
            Ok(c) => match run(&c, &file, command, locations) {
                Ok(Report::Failed { text, json, failure }) => {
                    Ok(Report::Failed { text, json, failure: failure.with_paths(&c) })
                }
                result => result.map_err(|f| f.with_paths(&c)),
            },
        },
    }
}

/// How `command` opens the container: `mcp --read-only` opens it read-only,
/// so that the file is never written, not even by a tool that slipped
/// through the check of the command it runs.
fn open_options(command: &Cmd) -> amqhora::OpenOptions {
    let options = amqhora::OpenOptions::new();
    match command {
        Cmd::Mcp(a) if a.read_only => options.read_only(true),
        _ => options,
    }
}

/// Writes the completion script for a shell to stdout. Needs no container.
fn completion(shell: args::CompletionShell) -> ExitCode {
    use args::CompletionShell as S;
    use clap_complete::Shell;
    let shell = match shell {
        S::Bash => Shell::Bash,
        S::Fish => Shell::Fish,
        S::Powershell => Shell::PowerShell,
        S::Zsh => Shell::Zsh,
    };
    let mut script = Vec::new();
    clap_complete::generate(shell, &mut Cli::command(), "amqhora", &mut script);
    use std::io::Write;
    match std::io::stdout().lock().write_all(&script) {
        // a reader that stops early (`| head`) is not an error
        Err(e) if e.kind() != std::io::ErrorKind::BrokenPipe => {
            eprintln!("amqhora: IO: {e}");
            ExitCode::from(1)
        }
        _ => ExitCode::SUCCESS,
    }
}

/// Usage errors for location prefixes, before the container is opened:
/// unknown prefixes anywhere, `host:` where only container paths go.
/// Returns the locations of `cp`'s arguments, each read once here.
fn check_locations(command: &Cmd) -> Result<Vec<paths::Location>, Failure> {
    use paths::{in_container, locate};
    let only = |name: &str, args: &[&String]| args.iter().try_for_each(|a| in_container(name, a));
    match command {
        Cmd::Init(_)
        | Cmd::Info
        | Cmd::Completion(_)
        | Cmd::Keys(_)
        | Cmd::Rekey(_)
        | Cmd::Check(_)
        | Cmd::Repair(_)
        | Cmd::Compact
        | Cmd::CleanCopy(_)
        | Cmd::Backup(_) => {}
        Cmd::Seal(a) => only("seal", &a.paths.iter().collect::<Vec<_>>())?,
        Cmd::Ls(a) => only("ls", &[&a.path])?,
        Cmd::Tree(a) => only("tree", &[&a.path])?,
        Cmd::Stat(a) => only("stat", &[&a.path])?,
        Cmd::Log(a) => only("log", &[&a.path])?,
        Cmd::Show(a) => only("show", &[&a.path])?,
        Cmd::Diff(a) => only("diff", &[&a.path])?,
        Cmd::Revert(a) => only("revert", &[&a.path])?,
        Cmd::Checkout(a) => only("checkout", &[&a.path])?,
        Cmd::Keep(a) => only("keep", &[&a.path])?,
        Cmd::Tables(_) | Cmd::Search(_) | Cmd::Mcp(_) => {}
        Cmd::Export(a) => {
            exchange::host_path("export", a.args.last().map_or("", String::as_str))?;
            if a.args.len() == 2 {
                only("export", &[&a.args[0]])?
            }
        }
        Cmd::Import(a) => {
            exchange::host_path("import", &a.src)?;
            only("import", &[&a.into])?
        }
        Cmd::Merge(a) => {
            exchange::host_path("merge", &a.other)?;
        }
        Cmd::Prop(a) => {
            if !a.container
                && let Some(p) = a.args.first()
            {
                only("prop", &[p])?
            }
        }
        Cmd::Describe(a) => {
            if let Some(p) = &a.path {
                only("describe", &[p])?
            }
        }
        Cmd::Trash(a) => match &a.command {
            Some(args::TrashCmd::Restore(r)) => only("trash restore", &[&r.item])?,
            Some(args::TrashCmd::Purge(p)) => only("trash purge", &[&p.item])?,
            _ => {}
        },
        Cmd::Cat(a) => only("cat", &a.paths.iter().collect::<Vec<_>>())?,
        Cmd::Mkdir(a) => only("mkdir", &a.paths.iter().collect::<Vec<_>>())?,
        Cmd::Rmdir(a) => only("rmdir", &a.paths.iter().collect::<Vec<_>>())?,
        Cmd::Rm(a) => only("rm", &a.paths.iter().collect::<Vec<_>>())?,
        Cmd::Sign(a) => only("sign", &a.paths.iter().collect::<Vec<_>>())?,
        Cmd::Verify(a) => only("verify", &a.paths.iter().collect::<Vec<_>>())?,
        Cmd::Mv(a) => {
            // mv itself decides which pairs of locations it moves between
            locate(&a.src)?;
            locate(&a.dest)?;
        }
        Cmd::Cp(a) => return a.args.iter().map(|p| locate(p)).collect(),
    }
    Ok(Vec::new())
}

/// Runs `command` on the container `c`, opened from `file`.
fn run(
    c: &amqhora::Container,
    file: &std::path::Path,
    command: Cmd,
    locations: Vec<paths::Location>,
) -> Result<Report, Failure> {
    match command {
        Cmd::Init(_) | Cmd::Completion(_) => unreachable!("handled before opening"),
        Cmd::Info => commands::info(c),
        Cmd::Ls(a) => commands::ls(c, a),
        Cmd::Tree(a) => commands::tree(c, a),
        Cmd::Stat(a) => commands::stat(c, a),
        Cmd::Log(a) => history::log(c, a),
        Cmd::Show(a) => history::show(c, a),
        Cmd::Diff(a) => history::diff(c, a),
        Cmd::Revert(a) => history::revert(c, a),
        Cmd::Checkout(a) => history::checkout(c, a),
        Cmd::Keep(a) => history::keep(c, a),
        Cmd::Trash(a) => trash::trash(c, a),
        Cmd::Prop(a) => metadata::prop(c, a),
        Cmd::Describe(a) => metadata::describe(c, a),
        Cmd::Tables(a) => metadata::tables(c, a),
        Cmd::Search(a) => search::search(c, a),
        Cmd::Export(a) => exchange::export(c, a),
        Cmd::Import(a) => exchange::import(c, a),
        Cmd::Merge(a) => exchange::merge(c, a),
        Cmd::Mcp(a) => mcp::serve(c, file, a),
        Cmd::Cat(a) => content::cat(c, a),
        Cmd::Cp(a) => commands::cp(c, file, a, locations),
        Cmd::Mv(a) => commands::mv(c, file, a),
        Cmd::Mkdir(a) => commands::mkdir(c, a),
        Cmd::Rmdir(a) => commands::rmdir(c, a),
        Cmd::Rm(a) => commands::rm(c, a),
        Cmd::Sign(a) => signing::sign(c, a),
        Cmd::Verify(a) => signing::verify(c, a),
        Cmd::Keys(a) => encryption::keys(c, a),
        Cmd::Rekey(a) => encryption::rekey(c, a),
        Cmd::Seal(a) => encryption::seal(c, a),
        Cmd::Check(a) => maintenance::check(c, a),
        Cmd::Repair(a) => maintenance::repair(c, a),
        Cmd::Compact => maintenance::compact(c),
        Cmd::CleanCopy(a) => maintenance::clean_copy(c, file, a),
        Cmd::Backup(a) => maintenance::backup(c, file, a),
    }
}
