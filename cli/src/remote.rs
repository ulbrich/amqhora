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
//! A copy there decides and checks as one to `host:` does, before the first
//! write: one listing there ([`Remote::probe`]) says whether DEST is a
//! directory to copy into and what is at every path the copy would write.
//! Files go into place by a rename (a folder's from a hidden directory that
//! `tar` fills first), so a file that `-f` replaces stays whole until the new
//! content is complete. `mv` of a folder removes there only what was copied.
//!
//! `AMQHORA_SSH` names another program to run instead of `ssh` (the tests
//! use a script that runs the command here). The host is never one that
//! starts with `-`, so it cannot pass ssh an option; an IPv6 address goes
//! to ssh without its brackets. Paths that start with `-` follow `--`.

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

    /// The destination ssh takes: the host without the brackets of an
    /// IPv6 address (`jane@[fe80::1]` is `jane@fe80::1`), which ssh would
    /// try to resolve as a name.
    pub fn destination(&self) -> String {
        match (self.host.find('['), self.host.ends_with(']')) {
            (Some(open), true) => format!("{}{}", &self.host[..open], &self.host[open + 1..self.host.len() - 1]),
            _ => self.host.clone(),
        }
    }

    /// How it is written on the command line.
    pub fn shown(&self) -> String {
        format!("ssh:{}:{}", self.host, self.path)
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

    /// The same machine, at `path`.
    pub fn at(&self, path: String) -> Remote {
        Remote { host: self.host.clone(), path }
    }

    /// Copies the file there to `to` here. A directory there is
    /// `IS_A_FOLDER`: it needs `-r`, as on the host.
    pub fn fetch(&self, to: &Path) -> Result<(), Failure> {
        let out = fs::File::create(to).map_err(Failure::from)?;
        let p = quote(&self.path);
        self.run(
            &format!("if [ -d {p} ]; then exit {IS_A_DIRECTORY}; fi; exec cat -- {p}"),
            Stdio::null(),
            Stdio::from(out),
        )
    }

    /// What is there now, in one call: whether the path is a directory (a
    /// link to one counts, as `host:` follows it), then the kind of each of
    /// `into` if it is, else of each of `onto`. A kind is what
    /// `symlink_metadata` tells on the host: a link, a directory, something
    /// else, or nothing.
    pub fn probe(&self, into: &[String], onto: &[String]) -> Result<(bool, Vec<Kind>), Failure> {
        let mut script = String::from(
            "t() { if [ -L \"$1\" ]; then echo l; elif [ -d \"$1\" ]; then echo d; elif [ -e \"$1\" ]; then echo f; \
             else echo n; fi; }\n",
        );
        script.push_str(&format!("if [ -d {} ]; then\necho into\n", quote(&self.path)));
        for p in into {
            script.push_str(&format!("t {}\n", quote(p)));
        }
        script.push_str("else\necho onto\n");
        for p in onto {
            script.push_str(&format!("t {}\n", quote(p)));
        }
        script.push_str("fi\n");
        let out = self.script(&script)?;
        let mut lines = out.lines();
        let is_dir = match lines.next() {
            Some("into") => true,
            Some("onto") => false,
            _ => return Err(self.garbled()),
        };
        let kinds = lines
            .map(|l| match l {
                "l" => Some(Kind::Link),
                "d" => Some(Kind::Dir),
                "f" => Some(Kind::Other),
                "n" => Some(Kind::Nothing),
                _ => None,
            })
            .collect::<Option<Vec<_>>>()
            .filter(|k| k.len() == if is_dir { into.len() } else { onto.len() })
            .ok_or_else(|| self.garbled())?;
        Ok((is_dir, kinds))
    }

    fn garbled(&self) -> Failure {
        Failure::new(ErrorCode::Io, format!("{}: the other side gave an answer that is not a listing", self.shown()))
    }

    /// Copies `from` to the file there; never over a file unless `force`.
    /// With `force` the content goes to a temporary file next to the path
    /// first, which a rename puts in its place once it is complete (all
    /// its bytes arrived): an interrupted copy leaves what was there as it
    /// was, and a link there is replaced itself, as `cp -f` to `host:` does.
    /// A directory there is never replaced (`EXISTS`).
    pub fn send(&self, from: &Path, force: bool) -> Result<(), Failure> {
        let input = fs::File::open(from).map_err(Failure::from)?;
        let size = input.metadata().map_err(Failure::from)?.len();
        let p = quote(&self.path);
        let command = if force {
            let t = quote(&self.temporary()?);
            // noclobber: the temporary file is a new one, never one that was
            // there; mv onto a directory, or a link to one, would put the
            // file into it: a link goes first, a directory stays
            format!(
                "set -C; t={t}; : > \"$t\" || exit 1; \
                 if cat >> \"$t\" && n=$(wc -c < \"$t\") && [ $n -eq {size} ]; then \
                 if [ -d {p} ] && ! [ -L {p} ]; then rm -f -- \"$t\"; exit 17; fi; \
                 if [ -L {p} ] && [ -d {p} ]; then rm -f -- {p}; fi; \
                 mv -f -- \"$t\" {p} && exit 0; fi; \
                 rm -f -- \"$t\"; echo 'the copy failed; the file is as it was' >&2; exit 1"
            )
        } else {
            format!("if [ -e {p} ] || [ -L {p} ]; then exit 17; fi; set -C; cat > {p}")
        };
        self.run(&command, Stdio::from(input), Stdio::null())
    }

    /// A new name next to the path, for [`send`](Self::send) with `force`:
    /// hidden, and random so that two copies do not meet.
    fn temporary(&self) -> Result<String, Failure> {
        let suffix = random_hex()?;
        let (dir, name) = match self.path.rsplit_once('/') {
            Some((dir, name)) => (format!("{dir}/"), name),
            None => (String::new(), self.path.as_str()),
        };
        Ok(format!("{dir}.{name}.amqhora-{suffix}"))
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
        // read while tar here runs: a full pipe would stop tar there
        let said = drain(there.stderr.take());
        let here = Command::new("tar").arg("-xf").arg("-").arg("-C").arg(to).stdin(archive).output();
        let status = there.wait().map_err(Failure::from)?;
        let said = said.join().unwrap_or_default();
        if !status.success() {
            return Err(self.failed(&status, &said));
        }
        let here = here.map_err(|e| Failure::from(io::Error::new(e.kind(), format!("tar: {e}"))))?;
        if !here.status.success() {
            let said = String::from_utf8_lossy(&here.stderr).trim().to_string();
            return Err(Failure::new(ErrorCode::Io, format!("{}: tar here: {said}", self.shown())));
        }
        Ok(())
    }

    /// Copies the directory `from` to the directory there, which is made
    /// if it is not there; a directory of the same name there takes what is
    /// in it, as on the host. `tar` there fills a new hidden directory
    /// inside it first; then every directory is made that is missing, and
    /// every file goes to its place by a rename, over a file there only with
    /// `force`. That directory goes again at the end, also on failure, and
    /// so does the directory there if this call made it and failed.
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
        // read while ssh runs: a full pipe would stop tar here
        let said = drain(here.stderr.take());
        let target = quote(&unoptioned(&self.path));
        let staging = quote(&format!(".amqhora-{}", random_hex()?));
        let force = u8::from(force);
        // the paths of the staging directory are read line by line: names
        // have no line breaks (valid_name)
        let command = format!(
            "T={target}; S=\"$T\"/{staging}; made=0; ok=0
if [ -L \"$T\" ] || {{ [ -e \"$T\" ] && ! [ -d \"$T\" ]; }}; then exit 17; fi
if ! [ -d \"$T\" ]; then mkdir -- \"$T\" || exit 1; made=1; fi
mkdir -- \"$S\" || exit 1
trap 'rm -rf -- \"$S\"; if [ $ok = 0 ] && [ $made = 1 ]; then rmdir -- \"$T\" 2>/dev/null; fi' EXIT
trap 'exit 1' HUP INT TERM
tar -C \"$S\" -xf - || exit 1
find \"$S\" -type d | while IFS= read -r p; do
  [ \"$p\" = \"$S\" ] && continue
  t=\"$T/${{p#\"$S\"/}}\"
  if [ -L \"$t\" ] || {{ [ -e \"$t\" ] && ! [ -d \"$t\" ]; }}; then exit 17; fi
  [ -d \"$t\" ] || mkdir -- \"$t\" || exit 1
done
s=$?; [ $s = 0 ] || exit $s
find \"$S\" ! -type d | while IFS= read -r p; do
  t=\"$T/${{p#\"$S\"/}}\"
  if [ -d \"$t\" ] && ! [ -L \"$t\" ]; then exit 17; fi
  if [ {force} = 0 ] && {{ [ -e \"$t\" ] || [ -L \"$t\" ]; }}; then exit 17; fi
  if [ -L \"$t\" ] && [ -d \"$t\" ]; then rm -f -- \"$t\" || exit 1; fi
  mv -f -- \"$p\" \"$t\" || exit 1
done
s=$?; [ $s = 0 ] || exit $s
ok=1
"
        );
        let sent = self.run(&command, archive, Stdio::null());
        let status = here.wait().map_err(Failure::from)?;
        let said = said.join().unwrap_or_default();
        sent?;
        if !status.success() {
            let said = String::from_utf8_lossy(&said).trim().to_string();
            return Err(Failure::new(ErrorCode::Io, format!("{}: tar here: {said}", self.shown())));
        }
        Ok(())
    }

    /// Deletes the file there.
    pub fn remove(&self) -> Result<(), Failure> {
        self.run(&format!("rm -- {}", quote(&self.path)), Stdio::null(), Stdio::null())
    }

    /// Deletes what a copy took from the directory there: the `files`
    /// (paths relative to it), then every directory in it that is empty
    /// now, deepest first, and the directory itself if it is empty too.
    /// What was not copied (links, special files) stays, and so do the
    /// directories that hold it. Returns whether the directory is kept.
    pub fn remove_copied(&self, files: &[String]) -> Result<bool, Failure> {
        // find takes a path that starts with '-' as an option
        let p = unoptioned(self.path.trim_end_matches('/'));
        let mut script = String::new();
        for f in files {
            script.push_str(&format!("rm -f -- {}\n", quote(&format!("{p}/{f}"))));
        }
        let q = quote(&p);
        // rmdir fails for a directory that still holds something: it stays
        script.push_str(&format!(
            "find {q} -depth -type d -exec rmdir {{}} \\; 2>/dev/null\nif [ -e {q} ]; then exit 3; fi\nexit 0\n"
        ));
        let mut ssh = self.ssh("sh -s");
        let mut child = ssh
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| self.not_started(e))?;
        let said = drain(child.stderr.take());
        let written = child.stdin.take().map(|mut i| io::Write::write_all(&mut i, script.as_bytes()));
        let status = child.wait().map_err(Failure::from)?;
        let said = said.join().unwrap_or_default();
        match status.code() {
            Some(0) => Ok(false),
            Some(3) => Ok(true),
            _ => {
                written.transpose().map_err(Failure::from)?;
                Err(self.failed(&status, &said))
            }
        }
    }

    /// Runs the shell script `script` there (`sh -s`, the script on its
    /// stdin, so that its length is not bounded by a command line); its
    /// stdout.
    fn script(&self, script: &str) -> Result<String, Failure> {
        let mut child = self
            .ssh("sh -s")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| self.not_started(e))?;
        let said = drain(child.stderr.take());
        let out = drain(child.stdout.take());
        let written = child.stdin.take().map(|mut i| io::Write::write_all(&mut i, script.as_bytes()));
        let status = child.wait().map_err(Failure::from)?;
        let (said, out) = (said.join().unwrap_or_default(), out.join().unwrap_or_default());
        if !status.success() {
            return Err(self.failed(&status, &said));
        }
        written.transpose().map_err(Failure::from)?;
        Ok(String::from_utf8_lossy(&out).into_owned())
    }

    /// The ssh command that runs `command` there.
    fn ssh(&self, command: &str) -> Command {
        let program = std::env::var_os("AMQHORA_SSH").unwrap_or_else(|| OsString::from("ssh"));
        let mut ssh = Command::new(program);
        ssh.arg(self.destination()).arg(command);
        ssh
    }

    fn not_started(&self, e: io::Error) -> Failure {
        let program = std::env::var_os("AMQHORA_SSH").unwrap_or_else(|| OsString::from("ssh"));
        Failure::from(io::Error::new(e.kind(), format!("{}: {e}", program.to_string_lossy())))
    }

    /// Why a command there failed. Exits 17 and [`IS_A_DIRECTORY`] are the
    /// commands' own: something is where a copy would go (which the probe
    /// found missing a moment before), or a directory to read as a file.
    fn failed(&self, status: &std::process::ExitStatus, stderr: &[u8]) -> Failure {
        let said = String::from_utf8_lossy(stderr).trim().to_string();
        match status.code() {
            Some(17) => Failure::new(ErrorCode::Exists, format!("{}: something is there already", self.shown())),
            Some(IS_A_DIRECTORY) => {
                Failure::new(ErrorCode::IsAFolder, format!("{}: is a directory; use -r", self.shown()))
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

/// The exit code of [`Remote::fetch`] for a directory.
const IS_A_DIRECTORY: i32 = 21;

/// What is at a path there, as [`Remote::probe`] tells it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// A symbolic link, followed or not.
    Link,
    /// A directory (not a link to one).
    Dir,
    /// A file or anything else.
    Other,
    /// Nothing.
    Nothing,
}

/// 16 random hex digits, for names no other copy picks.
fn random_hex() -> Result<String, Failure> {
    let mut random = [0u8; 8];
    getrandom::fill(&mut random).map_err(|e| Failure::new(ErrorCode::Io, e.to_string()))?;
    Ok(random.iter().map(|b| format!("{b:02x}")).collect())
}

/// `path`, with `./` in front if it starts with `-`, so that no command
/// takes it as an option (`find` has no `--`).
fn unoptioned(path: &str) -> String {
    if path.starts_with('-') { format!("./{path}") } else { path.to_string() }
}

/// Reads `pipe` to its end on a thread of its own, so that the process
/// writing it never waits for a full pipe.
fn drain<R: io::Read + Send + 'static>(pipe: Option<R>) -> std::thread::JoinHandle<Vec<u8>> {
    std::thread::spawn(move || {
        let mut all = Vec::new();
        if let Some(mut p) = pipe {
            let _ = p.read_to_end(&mut all);
        }
        all
    })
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
        let to = |s: &str| Remote::parse(s).unwrap().destination();
        assert_eq!(
            (to("[::1]:/x"), to("jane@[fe80::1]:x"), to("jane@server:x")),
            ("::1".into(), "jane@fe80::1".into(), "jane@server".into())
        );
        assert!(r("server").is_err());
        assert!(r(":/x").is_err());
        assert!(r("server:").is_err());
        assert!(r("-oProxyCommand=x:/y").is_err());
    }

    #[test]
    fn names() {
        let at = |p: &str| Remote { host: "h".into(), path: p.into() };
        assert_eq!(at("/a/b.txt").base(), Some("b.txt"));
        assert_eq!(at("/a/").base(), Some("a"));
        assert_eq!(at("/a/").join("c").path, "/a/c");
        assert_eq!(quote("it's"), "'it'\\''s'");
    }
}
