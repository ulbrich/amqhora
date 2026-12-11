//! `amqhora`: the command line of Amqhora containers, on top of the Rust
//! library. See `cli/README.md`.

mod args;
mod commands;
mod content;
mod output;
mod paths;

use std::process::ExitCode;

use clap::{CommandFactory, Parser};

use args::{Cli, Cmd};
use output::{Failure, Report};

fn main() -> ExitCode {
    let cli = Cli::parse();
    if let Cmd::Completion(a) = &cli.command {
        return completion(a.shell);
    }
    let Some(file) = cli.file.clone() else {
        Cli::command()
            .error(
                clap::error::ErrorKind::MissingRequiredArgument,
                "no container file: give -f/--file PATH or set the environment variable AMQHORA_FILE",
            )
            .exit();
    };
    check_locations(&cli.command);
    let result = match cli.command {
        Cmd::Init(a) => commands::init(&file, a),
        command => match amqhora::Container::open(&file, amqhora::OpenOptions::new()) {
            Err(e) => Err(Failure::from(e).at(&file.display().to_string())),
            Ok(c) => run(&c, command).map_err(|f| f.with_paths(&c)),
        },
    };
    match result {
        Ok(Report::Done { text, json }) => {
            output::print(cli.json, &text, &json);
            ExitCode::SUCCESS
        }
        Ok(Report::Streamed) => ExitCode::SUCCESS,
        Err(f) => {
            f.print(cli.json);
            ExitCode::from(1)
        }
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
fn check_locations(command: &Cmd) {
    use paths::{Location, in_container, locate};
    let only = |name: &str, args: &[&String]| {
        for a in args {
            in_container(name, a);
        }
    };
    match command {
        Cmd::Init(_) | Cmd::Info | Cmd::Completion(_) => {}
        Cmd::Ls(a) => only("ls", &[&a.path]),
        Cmd::Tree(a) => only("tree", &[&a.path]),
        Cmd::Stat(a) => only("stat", &[&a.path]),
        Cmd::Cat(a) => only("cat", &a.paths.iter().collect::<Vec<_>>()),
        Cmd::Mkdir(a) => only("mkdir", &a.paths.iter().collect::<Vec<_>>()),
        Cmd::Rmdir(a) => only("rmdir", &a.paths.iter().collect::<Vec<_>>()),
        Cmd::Rm(a) => only("rm", &a.paths.iter().collect::<Vec<_>>()),
        Cmd::Mv(a) => {
            if [&a.src, &a.dest].iter().any(|p| matches!(locate(p), Location::Host(_))) {
                output::usage("mv between host: and the container is not yet supported; use cp, then rm");
            }
        }
        Cmd::Cp(a) => {
            for p in &a.args {
                locate(p);
            }
        }
    }
}

fn run(c: &amqhora::Container, command: Cmd) -> Result<Report, Failure> {
    match command {
        Cmd::Init(_) | Cmd::Completion(_) => unreachable!("handled before opening"),
        Cmd::Info => commands::info(c),
        Cmd::Ls(a) => commands::ls(c, a),
        Cmd::Tree(a) => commands::tree(c, a),
        Cmd::Stat(a) => commands::stat(c, a),
        Cmd::Cat(a) => content::cat(c, a),
        Cmd::Cp(a) => commands::cp(c, a),
        Cmd::Mv(a) => commands::mv(c, a),
        Cmd::Mkdir(a) => commands::mkdir(c, a),
        Cmd::Rmdir(a) => commands::rmdir(c, a),
        Cmd::Rm(a) => commands::rm(c, a),
    }
}
