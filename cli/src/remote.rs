//! `ssh:[USER@]HOST:PATH`: files on another machine, through the `ssh`
//! program.
//!
//! The file goes through `cat` on the other machine, and through a staged
//! copy in a temporary directory here, so that `cp` from and to `ssh:`
//! is `cp` from and to `host:` with one step more. That needs nothing on
//! the other machine but a POSIX shell, and ssh's own configuration
//! (`~/.ssh/config`, agents, jump hosts) applies as it does for `scp`.
//! A folder goes through `tar` at both ends (`cp -r`), so the other
//! machine needs `tar` too.
//!
//! `AMQHORA_SSH` names another program to run instead of `ssh` (the tests
//! use a script that runs the command here). The host is never one that
//! starts with `-`, so it cannot pass ssh an option.

use std::ffi::OsString;
use std::fs;
use std::io;
use std::path::Path;
use std::process::{Command, Stdio};

use crate::output::{ErrorCode, Failure};

/// A file on another machine.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Remote {
    /// `[USER@]HOST`, as ssh takes it.
    pub host: String,
    /// The path there, as the remote shell reads it (relative to the home
    /// directory unless it starts with `/`).
    pub path: String,
}

impl Remote {
    /// Parses what follows `ssh:`: `[USER@]HOST:PATH`, or `[USER@][IPv6]:PATH`.
    pub fn parse(rest: &str) -> Result<Remote, Failure> {
        let split = match rest.find('[') {
            Some(open) if rest[..open].bytes().all(|b| b != b':') => {
                let close = rest[open..].find(']').map(|i| open + i + 1);
                close.and_then(|i| rest[i..].strip_prefix(':').map(|path| (&rest[..i], path)))
            }
            _ => rest.split_once(':'),
        };
        let usage = |why: &str| Failure::usage(format!("ssh:{rest}: {why}; write ssh:[USER@]HOST:PATH"));
        let Some((host, path)) = split else { return Err(usage("no path")) };
        if host.is_empty() {
            return Err(usage("no host"));
        }
        if host.starts_with('-') {
            return Err(usage("a host does not start with '-'"));
        }
        if path.is_empty() {
            return Err(usage("no path"));
        }
        Ok(Remote { host: host.to_string(), path: path.to_string() })
    }

    /// How it is written on the command line.
    pub fn shown(&self) -> String {
        format!("ssh:{}:{}", self.host, self.path)
    }

    /// The last name of the path; `None` for a directory (`…/`).
    pub fn name(&self) -> Option<&str> {
        (!self.path.ends_with('/')).then(|| self.path.rsplit('/').next()).flatten().filter(|n| !n.is_empty())
    }

    /// The last name of the path, also of a directory written with `/`.
    pub fn base(&self) -> Option<&str> {
        self.path.trim_end_matches('/').rsplit('/').next().filter(|n| !n.is_empty())
    }

    /// The file `name` in this directory.
    pub fn join(&self, name: &str) -> Remote {
        let dir = self.path.trim_end_matches('/');
        Remote { host: self.host.clone(), path: format!("{dir}/{name}") }
    }

    /// Copies the file here to `to`.
    pub fn fetch(&self, to: &Path) -> Result<(), Failure> {
        let out = fs::File::create(to).map_err(Failure::from)?;
        self.run(&format!("cat -- {}", quote(&self.path)), Stdio::null(), Stdio::from(out))
    }

    /// Copies `from` to the file there; never over a file unless `force`.
    pub fn send(&self, from: &Path, force: bool) -> Result<(), Failure> {
        let input = fs::File::open(from).map_err(Failure::from)?;
        let p = quote(&self.path);
        let command =
            if force { format!("cat > {p}") } else { format!("if [ -e {p} ]; then exit 17; fi; set -C; cat > {p}") };
        self.run(&command, Stdio::from(input), Stdio::null())
    }

    /// Whether the path there is a directory.
    pub fn is_dir(&self) -> Result<bool, Failure> {
        // `test -d` exits 1 for anything else, a missing path included
        let out = self.ssh(&format!("test -d {}", quote(&self.path))).stdin(Stdio::null()).output();
        let out = out.map_err(|e| self.not_started(e))?;
        match out.status.code() {
            Some(0) => Ok(true),
            Some(1) => Ok(false),
            _ => Err(self.failed(&out.status, &out.stderr)),
        }
    }

    /// Copies the directory there to `to`, which must not exist: `tar`
    /// there writes it, `tar` here reads it.
    pub fn fetch_dir(&self, to: &Path) -> Result<(), Failure> {
        fs::create_dir(to).map_err(Failure::from)?;
        let mut there = self
            .ssh(&format!("tar -C {} -cf - .", quote(&self.path)))
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| self.not_started(e))?;
        let archive = there.stdout.take().map(Stdio::from).unwrap_or_else(Stdio::null);
        let here = Command::new("tar").arg("-xf").arg("-").arg("-C").arg(to).stdin(archive).output();
        let there = there.wait_with_output().map_err(Failure::from)?;
        if !there.status.success() {
            return Err(self.failed(&there.status, &there.stderr));
        }
        let here = here.map_err(|e| Failure::from(io::Error::new(e.kind(), format!("tar: {e}"))))?;
        if !here.status.success() {
            let said = String::from_utf8_lossy(&here.stderr).trim().to_string();
            return Err(Failure::new(ErrorCode::Io, format!("{}: tar here: {said}", self.shown())));
        }
        Ok(())
    }

    /// Copies the directory `from` to a new directory there; with `force`
    /// into one that is there, replacing files of the same name.
    pub fn send_dir(&self, from: &Path, force: bool) -> Result<(), Failure> {
        let mut here = Command::new("tar")
            .arg("-C")
            .arg(from)
            .args(["-cf", "-", "."])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| Failure::from(io::Error::new(e.kind(), format!("tar: {e}"))))?;
        let archive = here.stdout.take().map(Stdio::from).unwrap_or_else(Stdio::null);
        let p = quote(&self.path);
        let command = if force {
            format!("mkdir -p {p} && tar -C {p} -xf -")
        } else {
            format!("if [ -e {p} ]; then exit 17; fi; mkdir {p} && tar -C {p} -xf -")
        };
        let sent = self.run(&command, archive, Stdio::null());
        let here = here.wait_with_output().map_err(Failure::from)?;
        sent?;
        if !here.status.success() {
            let said = String::from_utf8_lossy(&here.stderr).trim().to_string();
            return Err(Failure::new(ErrorCode::Io, format!("{}: tar here: {said}", self.shown())));
        }
        Ok(())
    }

    /// Deletes the file there, or with `all` the directory and everything in it.
    pub fn remove(&self, all: bool) -> Result<(), Failure> {
        let flags = if all { "-r " } else { "" };
        self.run(&format!("rm {flags}-- {}", quote(&self.path)), Stdio::null(), Stdio::null())
    }

    /// The ssh command that runs `command` there.
    fn ssh(&self, command: &str) -> Command {
        let program = std::env::var_os("AMQHORA_SSH").unwrap_or_else(|| OsString::from("ssh"));
        let mut ssh = Command::new(program);
        ssh.arg(&self.host).arg(command);
        ssh
    }

    fn not_started(&self, e: io::Error) -> Failure {
        let program = std::env::var_os("AMQHORA_SSH").unwrap_or_else(|| OsString::from("ssh"));
        Failure::from(io::Error::new(e.kind(), format!("{}: {e}", program.to_string_lossy())))
    }

    /// Why a command there failed. Exit 17 is the commands' own: something
    /// is where a copy would go.
    fn failed(&self, status: &std::process::ExitStatus, stderr: &[u8]) -> Failure {
        let said = String::from_utf8_lossy(stderr).trim().to_string();
        match status.code() {
            Some(17) => {
                Failure::new(ErrorCode::Exists, format!("{}: something is there already; -f replaces it", self.shown()))
            }
            _ if said.is_empty() => Failure::new(ErrorCode::Io, format!("{}: ssh failed: {status}", self.shown())),
            _ => Failure::new(ErrorCode::Io, format!("{}: {said}", self.shown())),
        }
    }

    fn run(&self, command: &str, stdin: Stdio, stdout: Stdio) -> Result<(), Failure> {
        let out = self.ssh(command).stdin(stdin).stdout(stdout).stderr(Stdio::piped()).output();
        let out = out.map_err(|e| self.not_started(e))?;
        if out.status.success() { Ok(()) } else { Err(self.failed(&out.status, &out.stderr)) }
    }
}

/// `s` for a POSIX shell, as one word.
fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

#[cfg(test)]
mod tests {
    use super::{Remote, quote};

    #[test]
    fn parse() {
        let r = |s: &str| Remote::parse(s).map(|r| (r.host, r.path)).map_err(|f| f.message);
        assert_eq!(r("jane@server:/x"), Ok(("jane@server".into(), "/x".into())));
        assert_eq!(r("server:a:b"), Ok(("server".into(), "a:b".into())));
        assert_eq!(r("[::1]:/x"), Ok(("[::1]".into(), "/x".into())));
        assert_eq!(r("jane@[fe80::1]:x"), Ok(("jane@[fe80::1]".into(), "x".into())));
        assert!(r("server").is_err());
        assert!(r(":/x").is_err());
        assert!(r("server:").is_err());
        assert!(r("-oProxyCommand=x:/y").is_err());
    }

    #[test]
    fn names() {
        let at = |p: &str| Remote { host: "h".into(), path: p.into() };
        assert_eq!(at("/a/b.txt").name(), Some("b.txt"));
        assert_eq!(at("b.txt").name(), Some("b.txt"));
        assert_eq!(at("/a/").name(), None);
        assert_eq!(at("/a/").join("c").path, "/a/c");
        assert_eq!(quote("it's"), "'it'\\''s'");
    }
}
