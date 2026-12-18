//! What the command line asks on a terminal: passwords typed at a prompt,
//! and questions answered with y or n. Each command runs on a
//! pseudo-terminal of its own, which is its stdin and its controlling
//! terminal (`/dev/tty`, where the prompts go).

#![cfg(unix)]

mod common;

use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::process::CommandExt;
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

use common::*;

/// Runs `cmd` on a new terminal. For each prompt and answer in turn, it
/// waits until the terminal shows the prompt (an empty one: not at all),
/// then types the answer and Enter. Fails, and ends the command, if a
/// prompt does not come or the command does not end within 30 seconds:
/// a test never hangs.
fn on_terminal(mut cmd: Command, answers: &[(&str, &str)]) -> Output {
    // the controlling side here, the terminal for the command; read without
    // blocking, so that every wait has its deadline (poll does not work on
    // terminals on macOS)
    let (master, terminal) = unsafe {
        let m = libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY);
        assert!(m >= 0 && libc::grantpt(m) == 0 && libc::unlockpt(m) == 0);
        assert!(libc::fcntl(m, libc::F_SETFL, libc::fcntl(m, libc::F_GETFL) | libc::O_NONBLOCK) == 0);
        let name = std::ffi::CStr::from_ptr(libc::ptsname(m)).to_owned();
        let s = libc::open(name.as_ptr(), libc::O_RDWR | libc::O_NOCTTY);
        assert!(s >= 0);
        (File::from_raw_fd(m), OwnedFd::from_raw_fd(s))
    };
    cmd.stdin(Stdio::from(terminal)).stdout(Stdio::piped()).stderr(Stdio::piped());
    // a session of its own, whose controlling terminal is its stdin
    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() < 0 || libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = cmd.spawn().unwrap();
    drop(cmd);
    let mut t = Terminal { master, shown: Vec::new(), child: &mut child };
    let mut from = 0;
    for (prompt, answer) in answers {
        if !prompt.is_empty() {
            from = t.wait_for(from, prompt);
            // a password prompt turns echo off after it shows: typing
            // before that would race with it
            t.wait_until(|t| !t.echoes(), Duration::from_secs(5), "");
        }
        (&t.master).write_all(format!("{answer}\n").as_bytes()).unwrap();
    }
    // keep reading what it shows, so that it never blocks writing to it
    t.wait_until(|t| matches!(t.child.try_wait(), Ok(Some(_))), Duration::from_secs(30), "the command to end");
    drop(t);
    child.wait_with_output().unwrap()
}

/// The terminal's controlling side, what it has shown, and the command
/// on it.
struct Terminal<'a> {
    master: File,
    shown: Vec<u8>,
    child: &'a mut std::process::Child,
}

impl Terminal<'_> {
    /// Reads what the terminal shows until `text` appears after `from`;
    /// returns where it ends.
    fn wait_for(&mut self, from: usize, text: &str) -> usize {
        let mut end = None;
        self.wait_until(
            |t| {
                end = String::from_utf8_lossy(&t.shown[from..]).find(text).map(|at| from + at + text.len());
                end.is_some()
            },
            Duration::from_secs(30),
            text,
        );
        end.unwrap()
    }

    /// Whether the terminal echoes what is typed.
    fn echoes(&self) -> bool {
        let mut term = std::mem::MaybeUninit::<libc::termios>::uninit();
        if unsafe { libc::tcgetattr(self.master.as_raw_fd(), term.as_mut_ptr()) } != 0 {
            return true;
        }
        let lflag = unsafe { term.assume_init() }.c_lflag;
        lflag & libc::ECHO != 0
    }

    /// Reads what the terminal shows until `done`. After `limit`, fails
    /// with what it showed if `what` names what it waited for, and ends
    /// the command; else gives up quietly.
    fn wait_until(&mut self, mut done: impl FnMut(&mut Self) -> bool, limit: Duration, what: &str) {
        let deadline = Instant::now() + limit;
        loop {
            let mut buf = [0u8; 512];
            match (&self.master).read(&mut buf) {
                Ok(n) if n > 0 => self.shown.extend_from_slice(&buf[..n]),
                // nothing yet; or the command has closed the terminal
                _ => {}
            }
            if done(self) {
                return;
            }
            if Instant::now() >= deadline {
                if what.is_empty() {
                    return;
                }
                let _ = self.child.kill();
                panic!("waited for {what:?}; the terminal showed: {}", String::from_utf8_lossy(&self.shown));
            }
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

fn stdout(out: &Output) -> String {
    String::from_utf8_lossy(&out.stdout).into_owned()
}

fn stderr(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

// keys add --new-password asks twice (without a terminal it is a usage
// error); two different answers change nothing. The password unlocks at
// the prompt then, whenever a command needs the key; a wrong one is
// WRONG_KEY.
#[test]
fn passwords_typed_at_the_prompt() {
    let e = Env::init();
    let add = |first: &str, again: &str| {
        let answers = [("New password: ", first), ("Repeat the new password: ", again)];
        on_terminal(e.cmd(&["keys", "add", "--new-password"]), &answers)
    };
    // without a terminal there is no one to ask
    let out = e.run(&["keys", "add", "--new-password"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(stderr(&out).contains("--new-password-file"), "{}", stderr(&out));
    let out = add("one", "two");
    assert_eq!(out.status.code(), Some(2), "{}", stderr(&out));
    assert!(stderr(&out).contains("differ"), "{}", stderr(&out));
    assert_eq!(e.json(&["keys"])["keys"], serde_json::json!([]));
    let out = add("correct horse", "correct horse");
    assert_ok(&out, &["keys", "add"]);
    // sealing needs the key: asked for, with the container's name
    let local = host(e.local("in", b"hidden"));
    let prompt = format!("Password for {}: ", e.file.display());
    let out = on_terminal(e.cmd(&["cp", "--seal", &local, "/s"]), &[(&prompt, "correct horse")]);
    assert_ok(&out, &["cp", "--seal"]);
    let out = on_terminal(e.cmd(&["cat", "/s"]), &[(&prompt, "correct horse")]);
    assert_ok(&out, &["cat"]);
    assert_eq!(stdout(&out), "hidden");
    let out = on_terminal(e.cmd(&["cat", "/s"]), &[(&prompt, "wrong")]);
    assert_fails(&out, "WRONG_KEY", &["cat"]);
}

// Deleting for good asks first; only y or yes goes on.
#[test]
fn questions_answered_on_the_terminal() {
    let e = Env::init();
    e.ok(&["mkdir", "/Old", "/Older"]);
    e.ok(&["rm", "-r", "/Old", "/Older"]);
    for answer in ["n", "", "maybe"] {
        let out = on_terminal(e.cmd(&["trash", "purge", "/Old"]), &[("", answer)]);
        assert_eq!(out.status.code(), Some(2), "{answer:?}: {}", stderr(&out));
        assert!(stderr(&out).contains("Delete /Old and everything in it for good? [y/N]"), "{}", stderr(&out));
        assert!(stderr(&out).contains("not confirmed; nothing changed"), "{}", stderr(&out));
    }
    assert_eq!(e.ok(&["trash"]).lines().count(), 2);
    let out = on_terminal(e.cmd(&["trash", "purge", "/Old"]), &[("", "Y")]);
    assert_ok(&out, &["trash", "purge"]);
    let out = on_terminal(e.cmd(&["trash", "empty"]), &[("", "yes")]);
    assert_ok(&out, &["trash", "empty"]);
    assert_eq!(e.ok(&["trash"]), "");
}
