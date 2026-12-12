//! `amqhora completion SHELL`: shell completion scripts.

mod common;

use std::process::Command;

/// The binary with no container file at all: completion must not need one.
fn amqhora(args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_amqhora")).env_remove("AMQHORA_FILE").args(args).output().unwrap()
}

fn script(shell: &str) -> String {
    let out = amqhora(&["completion", shell]);
    assert!(out.status.success(), "{shell}: {}", String::from_utf8_lossy(&out.stderr));
    assert!(out.stderr.is_empty(), "{shell}: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout).unwrap()
}

#[test]
fn every_shell_gets_a_script_that_knows_the_commands() {
    for shell in ["bash", "zsh", "fish", "powershell"] {
        let s = script(shell);
        for word in [
            "amqhora",
            "ls",
            "cp",
            "mkdir",
            "rmdir",
            "sign",
            "verify",
            "public-key",
            "passphrase-file",
            "keys",
            "generate",
            "rekey",
            "seal",
            "seal-content",
            "password-file",
            "unlock-key-file",
            "new-password-file",
            "new-unlock-key-file",
            "completion",
            "json",
            "file",
        ] {
            assert!(s.contains(word), "{shell} script lacks {word}");
        }
    }
}

#[test]
fn scripts_name_their_shell() {
    assert!(script("bash").contains("complete "));
    assert!(script("zsh").starts_with("#compdef amqhora"));
    assert!(script("fish").contains("complete -c amqhora"));
    assert!(script("powershell").contains("Register-ArgumentCompleter"));
}

#[test]
fn completion_lists_the_shells_like_cobra() {
    let out = amqhora(&["completion", "--help"]);
    assert!(out.status.success());
    let help = String::from_utf8(out.stdout).unwrap();
    assert!(help.contains("Generate the autocompletion script for amqhora for the specified shell"));
    for (shell, line) in [
        ("bash", "Generate the autocompletion script for bash"),
        ("fish", "Generate the autocompletion script for fish"),
        ("powershell", "Generate the autocompletion script for powershell"),
        ("zsh", "Generate the autocompletion script for zsh"),
    ] {
        assert!(help.contains(shell) && help.contains(line), "help lacks {shell}: {help}");
    }
}

#[test]
fn completion_without_a_shell_prints_its_help() {
    let out = amqhora(&["completion"]);
    let text = String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
    assert!(text.contains("Generate the autocompletion script for bash"), "{text}");
}

#[test]
fn each_shell_explains_how_to_load_its_script() {
    for (shell, how) in [
        ("bash", "source <(amqhora completion bash)"),
        ("zsh", "source <(amqhora completion zsh)"),
        ("fish", "amqhora completion fish | source"),
        ("powershell", "amqhora completion powershell | Out-String | Invoke-Expression"),
    ] {
        let out = amqhora(&["completion", shell, "--help"]);
        assert!(out.status.success());
        let help = String::from_utf8(out.stdout).unwrap();
        assert!(help.contains(how), "{shell} help lacks {how}: {help}");
        assert!(help.contains("every new session"), "{shell}: {help}");
    }
}

#[test]
fn an_unknown_shell_is_a_usage_error() {
    assert_eq!(amqhora(&["completion", "tcsh"]).status.code(), Some(2));
}

#[test]
fn json_does_not_change_the_script() {
    let out = amqhora(&["--json", "completion", "bash"]);
    assert!(out.status.success());
    assert_eq!(String::from_utf8(out.stdout).unwrap(), script("bash"));
}

#[test]
fn a_closed_pipe_is_not_a_panic() {
    use std::io::Read;
    use std::process::Stdio;
    let mut child = Command::new(env!("CARGO_BIN_EXE_amqhora"))
        .args(["completion", "zsh"])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    drop(child.stdout.take()); // the reader goes away before the script is written
    let mut err = String::new();
    child.stderr.take().unwrap().read_to_string(&mut err).unwrap();
    child.wait().unwrap();
    assert!(!err.contains("panicked"), "{err}");
}
