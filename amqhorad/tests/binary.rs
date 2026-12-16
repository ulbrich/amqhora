//! The `amqhorad` program: options, start-up and refusals.

use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};

fn amqhorad() -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_amqhorad"));
    c.env_remove("AMQHORAD_ACCESS_KEY").env_remove("AMQHORAD_SECRET_KEY");
    c
}

#[test]
fn serves_and_says_where() {
    let dir = tempfile::tempdir().unwrap();
    let mut child = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--listen", "127.0.0.1:0"])
        .env("AMQHORAD_ACCESS_KEY", "AK")
        .env("AMQHORAD_SECRET_KEY", "SK")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
    let addr = line.trim().strip_prefix("amqhorad listening on http://").expect(&line).to_string();
    let status = reqwest::blocking_get(&format!("http://{addr}/"));
    assert!(interrupt(child), "Ctrl-C stops the server cleanly");
    assert_eq!(status, 403, "unsigned requests are refused");
}

#[test]
fn needs_keys_or_anonymous() {
    let dir = tempfile::tempdir().unwrap();
    let out = amqhorad().args(["--data", dir.path().to_str().unwrap()]).output().unwrap();
    assert!(!out.status.success());
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("--anonymous"), "{err}");
    // a key without its secret
    let out =
        amqhorad().args(["--data", dir.path().to_str().unwrap()]).env("AMQHORAD_ACCESS_KEY", "AK").output().unwrap();
    assert!(!out.status.success());
}

#[test]
fn anonymous_on_purpose() {
    let dir = tempfile::tempdir().unwrap();
    let mut child = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--listen", "127.0.0.1:0", "--anonymous"])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
    let addr = line.trim().strip_prefix("amqhorad listening on http://").expect(&line).to_string();
    let status = reqwest::blocking_get(&format!("http://{addr}/"));
    assert!(interrupt(child));
    assert_eq!(status, 200);
}

#[test]
fn version_and_help() {
    let out = amqhorad().arg("--version").output().unwrap();
    assert!(String::from_utf8_lossy(&out.stdout).starts_with("amqhorad "));
    let out = amqhorad().arg("--help").output().unwrap();
    let help = String::from_utf8_lossy(&out.stdout);
    for option in ["--data", "--listen", "--anonymous", "AMQHORAD_SECRET_KEY"] {
        assert!(help.contains(option), "{option} in {help}");
    }
}

#[test]
fn a_data_folder_that_cannot_be_made() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("file");
    std::fs::write(&file, "x").unwrap();
    let out = amqhorad().args(["--data", file.join("sub").to_str().unwrap(), "--anonymous"]).output().unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("data folder"));
}

/// Stops the server as Ctrl-C does; whether it ended with success.
fn interrupt(mut child: std::process::Child) -> bool {
    let pid = child.id().to_string();
    Command::new("kill").args(["-INT", &pid]).status().unwrap();
    child.wait().unwrap().success()
}

#[test]
fn an_address_in_use() {
    let dir = tempfile::tempdir().unwrap();
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = taken.local_addr().unwrap().to_string();
    let out =
        amqhorad().args(["--data", dir.path().to_str().unwrap(), "--listen", &addr, "--anonymous"]).output().unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("cannot listen"));
}

mod reqwest {
    /// The status of a GET, with a plain TCP request: the test needs no
    /// runtime.
    pub fn blocking_get(url: &str) -> u16 {
        use std::io::{Read, Write};
        let addr = url.strip_prefix("http://").unwrap().trim_end_matches('/');
        let mut s = std::net::TcpStream::connect(addr).unwrap();
        write!(s, "GET / HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n").unwrap();
        let mut out = String::new();
        s.read_to_string(&mut out).unwrap();
        out.split(' ').nth(1).unwrap().parse().unwrap()
    }
}

#[test]
fn tls_needs_certificate_and_key() {
    let dir = tempfile::tempdir().unwrap();
    let out = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--anonymous", "--tls-cert", "cert.pem"])
        .output()
        .unwrap();
    assert!(!out.status.success());
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("--tls-key"), "{err}");
}

#[test]
fn serves_https_and_says_so() {
    let dir = tempfile::tempdir().unwrap();
    let cert = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
    let (c, k) = (dir.path().join("cert.pem"), dir.path().join("key.pem"));
    std::fs::write(&c, cert.cert.pem()).unwrap();
    std::fs::write(&k, cert.signing_key.serialize_pem()).unwrap();
    let mut child = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--listen", "127.0.0.1:0", "--anonymous"])
        .args(["--tls-cert", c.to_str().unwrap(), "--tls-key", k.to_str().unwrap()])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
    assert!(interrupt(child));
    assert!(line.starts_with("amqhorad listening on https://"), "{line}");
}
