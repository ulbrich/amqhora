//! Runs the built `amqhora` binary against temporary containers.

#![allow(dead_code)]

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

/// A temporary directory with a container path in it (not created).
pub struct Env {
    pub dir: tempfile::TempDir,
    pub file: PathBuf,
}

impl Env {
    pub fn new() -> Env {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("test.amqhora");
        Env { dir, file }
    }

    /// A new environment with an initialised container.
    pub fn init() -> Env {
        let e = Env::new();
        e.ok(&["init"]);
        e
    }

    pub fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    /// The command with `-f` set to the container and a clean environment.
    pub fn cmd(&self, args: &[&str]) -> Command {
        let mut c = bare(&[]);
        c.arg("-f").arg(&self.file).args(args);
        c
    }

    /// The command run in the temporary directory, with `-f` the
    /// container's name there: paths relative, as a person types them.
    pub fn cmd_here(&self, args: &[&str]) -> Command {
        let mut c = bare(&[]);
        c.current_dir(self.dir.path()).arg("-f").arg(self.file.file_name().unwrap()).args(args);
        c
    }

    /// [`Env::fails`] of [`Env::cmd_here`]; returns stderr.
    pub fn fails_here(&self, args: &[&str], code: &str) -> String {
        assert_fails(&self.cmd_here(args).output().unwrap(), code, args)
    }

    pub fn run(&self, args: &[&str]) -> Output {
        self.cmd(args).output().unwrap()
    }

    pub fn run_in(&self, args: &[&str], stdin: &[u8]) -> Output {
        run_with_stdin(self.cmd(args), stdin)
    }

    /// Runs and expects success; returns stdout as text.
    pub fn ok(&self, args: &[&str]) -> String {
        let out = self.run(args);
        assert_ok(&out, args);
        String::from_utf8(out.stdout).unwrap()
    }

    /// Runs with `--json` and expects success; returns the parsed document.
    pub fn json(&self, args: &[&str]) -> serde_json::Value {
        let mut a = vec!["--json"];
        a.extend_from_slice(args);
        let out = self.ok(&a);
        serde_json::from_str(&out).unwrap_or_else(|e| panic!("not JSON ({e}): {out}"))
    }

    /// Runs and expects exit code 1 with `amqhora: CODE: …` on stderr;
    /// returns stderr.
    pub fn fails(&self, args: &[&str], code: &str) -> String {
        let out = self.run(args);
        assert_fails(&out, code, args)
    }

    /// Writes a local file in the temporary directory.
    pub fn local(&self, name: &str, content: &[u8]) -> PathBuf {
        let p = self.path(name);
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(&p, content).unwrap();
        p
    }

    pub fn container(&self) -> amqhora::Container {
        amqhora::Container::open(&self.file, amqhora::OpenOptions::new()).unwrap()
    }
}

impl Default for Env {
    fn default() -> Self {
        Env::new()
    }
}

/// The binary with no container file in its environment.
pub fn bare(args: &[&str]) -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_amqhora"));
    for var in [
        "AMQHORA_FILE",
        "AMQHORA_AUTHOR",
        "AMQHORA_KEY",
        "AMQHORA_KEY_PASSPHRASE_FILE",
        "AMQHORA_PASSWORD_FILE",
        "AMQHORA_UNLOCK_KEY_FILE",
    ] {
        c.env_remove(var);
    }
    c.args(args);
    c
}

pub fn run_with_stdin(mut c: Command, stdin: &[u8]) -> Output {
    let mut child = c.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    let mut input = child.stdin.take().unwrap();
    let data = stdin.to_vec();
    let writer = std::thread::spawn(move || {
        let _ = input.write_all(&data);
    });
    let out = child.wait_with_output().unwrap();
    writer.join().unwrap();
    out
}

pub fn assert_ok(out: &Output, args: &[&str]) {
    assert!(
        out.status.success(),
        "{args:?} failed with {:?}: {}",
        out.status.code(),
        String::from_utf8_lossy(&out.stderr)
    );
}

pub fn assert_fails(out: &Output, code: &str, args: &[&str]) -> String {
    let err = String::from_utf8_lossy(&out.stderr).into_owned();
    assert_eq!(out.status.code(), Some(1), "{args:?}: {err}");
    assert!(err.starts_with(&format!("amqhora: {code}: ")), "{args:?}: expected {code}, got {err}");
    assert!(out.stdout.is_empty(), "{args:?} wrote to stdout on failure");
    err
}

/// A local path as `cp` addresses it: `host:PATH`.
pub fn host(p: impl AsRef<Path>) -> String {
    format!("host:{}", p.as_ref().display())
}
