//! The `amqhorad` program: options, start-up and refusals.

use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};

fn amqhorad() -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_amqhorad"));
    for name in [
        "AMQHORAD_ACCESS_KEY",
        "AMQHORAD_SECRET_KEY",
        "AMQHORAD_CONFIG",
        "AMQHORAD_SQL",
        "AMQHORAD_SYNC",
        "AMQHORAD_S3",
        "AMQHORAD_DAV",
    ] {
        c.env_remove(name);
    }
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
fn the_access_key_is_user_unless_given() {
    let dir = tempfile::tempdir().unwrap();
    for access_key in [None, Some("")] {
        let mut command = amqhorad();
        if let Some(key) = access_key {
            command.env("AMQHORAD_ACCESS_KEY", key);
        }
        let mut child = command
            .args(["--data", dir.path().to_str().unwrap(), "--listen", "127.0.0.1:0"])
            .env("AMQHORAD_SECRET_KEY", "SK")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut line = String::new();
        BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
        let addr = line.trim().strip_prefix("amqhorad listening on http://").expect(&line).to_string();
        let login = |name: &str| {
            use base64::Engine as _;
            use std::io::{Read as _, Write as _};
            let basic = base64::engine::general_purpose::STANDARD.encode(format!("{name}:SK"));
            let mut stream = std::net::TcpStream::connect(&addr).unwrap();
            let request = format!(
                "PROPFIND /dav/ HTTP/1.1\r\nHost: {addr}\r\nDepth: 0\r\nAuthorization: Basic {basic}\r\n\
                 Connection: close\r\n\r\n"
            );
            stream.write_all(request.as_bytes()).unwrap();
            let mut answer = String::new();
            stream.read_to_string(&mut answer).unwrap();
            answer.split(' ').nth(1).unwrap().to_string()
        };
        let statuses = (login("user"), login("AK"));
        assert!(interrupt(child));
        assert_eq!(statuses, ("207".to_string(), "401".to_string()));
    }
}

/// A configuration file in `dir` with `text`; its path.
fn config(dir: &tempfile::TempDir, text: &str) -> String {
    let path = dir.path().join("amqhorad.toml");
    std::fs::write(&path, text).unwrap();
    path.to_str().unwrap().to_string()
}

#[test]
fn needs_keys_or_anonymous() {
    let dir = tempfile::tempdir().unwrap();
    let out = amqhorad().args(["--data", dir.path().to_str().unwrap()]).output().unwrap();
    assert!(!out.status.success());
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("anonymous = true") && err.contains("AMQHORAD_ACCESS_KEY"), "{err}");
    // a key without its secret
    let out =
        amqhorad().args(["--data", dir.path().to_str().unwrap()]).env("AMQHORAD_ACCESS_KEY", "AK").output().unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("needs AMQHORAD_SECRET_KEY"));
    // anonymous, and keys all the same
    let file = config(&dir, "anonymous = true");
    let out = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--config", &file])
        .env("AMQHORAD_ACCESS_KEY", "AK")
        .env("AMQHORAD_SECRET_KEY", "SK")
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("excludes"));
}

#[test]
fn a_bad_configuration_stops_the_start() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    for (text, says) in [
        ("[containers]\nreaders = 4\nwall = false\n", "unknown field `wall`"),
        ("[sql]\nidle_seconds = \"10 s\"\n", "idle_seconds"),
        ("[sql]\ntasks_per_bucket = 0\n", "tasks_per_bucket"),
    ] {
        let file = config(&dir, text);
        let out = amqhorad().args(["--data", data.to_str().unwrap(), "--config", &file]).output().unwrap();
        assert_eq!(out.status.code(), Some(2), "{text}");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains(says) && err.contains("amqhorad.toml"), "{text}: {err}");
    }
    let missing = dir.path().join("missing.toml");
    let out =
        amqhorad().args(["--data", data.to_str().unwrap(), "--config", missing.to_str().unwrap()]).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("missing.toml"));
    assert!(!data.exists(), "nothing is made before the configuration is read");
}

#[test]
fn options_that_live_in_the_configuration_file() {
    let dir = tempfile::tempdir().unwrap();
    for option in ["--anonymous", "--no-wal", "--readers", "--sql-idle", "--access-key"] {
        let out = amqhorad().args(["--data", dir.path().to_str().unwrap(), option]).output().unwrap();
        assert_eq!(out.status.code(), Some(2), "{option}");
        assert!(String::from_utf8_lossy(&out.stderr).contains("unexpected argument"), "{option}");
    }
}

#[test]
fn anonymous_on_purpose() {
    let dir = tempfile::tempdir().unwrap();
    let file = config(&dir, "anonymous = true\n[containers]\nwal = false\n");
    let mut child = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--listen", "127.0.0.1:0", "--config", &file])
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
    for option in ["--data", "--listen", "--sql", "--config", "AMQHORAD_ACCESS_KEY", "AMQHORAD_SECRET_KEY"] {
        assert!(help.contains(option), "{option} in {help}");
    }
}

#[test]
fn nothing_to_serve_stops_the_start() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    let keys = [("AMQHORAD_ACCESS_KEY", "AK"), ("AMQHORAD_SECRET_KEY", "SK")];
    let by_options =
        amqhorad().args(["--data", data.to_str().unwrap(), "--s3", "false", "--dav=false"]).envs(keys).output();
    let by_variables = amqhorad()
        .args(["--data", data.to_str().unwrap()])
        .envs(keys)
        .env("AMQHORAD_S3", "false")
        .env("AMQHORAD_DAV", "false")
        .output();
    for out in [by_options.unwrap(), by_variables.unwrap()] {
        assert_eq!(out.status.code(), Some(2));
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(
            err.contains("nothing to serve")
                && err.contains("--sql")
                && err.contains("--sync")
                && err.contains("[artefacts]"),
            "{err}"
        );
    }
    // nothing to serve is said before missing keys
    let out = amqhorad().args(["--data", data.to_str().unwrap(), "--s3", "false", "--dav=false"]).output().unwrap();
    assert!(String::from_utf8_lossy(&out.stderr).contains("nothing to serve"));
    assert!(!data.exists(), "nothing is made");
    // a bare switch means true, and an option wins over its variable
    let out = amqhorad()
        .args(["--data", data.to_str().unwrap(), "--s3", "--dav", "false"])
        .env("AMQHORAD_S3", "false")
        .output()
        .unwrap();
    assert!(!String::from_utf8_lossy(&out.stderr).contains("nothing to serve"), "--s3 alone turns S3 on");
    let out = amqhorad().args(["--data", data.to_str().unwrap(), "--s3", "no"]).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("invalid value 'no'"));
    // --sql takes a value too: --sql false leaves nothing to serve here
    for sql in [vec!["--sql", "false"], vec!["--sql=false"]] {
        let out = amqhorad()
            .args(["--data", data.to_str().unwrap(), "--s3", "false", "--dav", "false"])
            .args(sql)
            .envs(keys)
            .env("AMQHORAD_SQL", "true")
            .output()
            .unwrap();
        assert!(String::from_utf8_lossy(&out.stderr).contains("nothing to serve"), "an option wins over AMQHORAD_SQL");
    }
}

#[test]
fn artefacts_alone_need_no_keys() {
    let dir = tempfile::tempdir().unwrap();
    let file = config(&dir, "[artefacts]\nbuckets = [\"site\"]\n");
    let data = dir.path().join("data");
    let mut child = amqhorad()
        .args([
            "--data",
            data.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
            "--config",
            &file,
            "--s3=false",
            "--dav",
            "false",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
    let addr = line.trim().strip_prefix("amqhorad listening on http://").expect(&line).to_string();
    let status = reqwest::blocking_get(&format!("http://{addr}/"));
    assert!(interrupt(child));
    assert_eq!(status, 404, "no S3");
    // with S3 on, keys are needed again
    let out = amqhorad().args(["--data", data.to_str().unwrap(), "--config", &file]).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("AMQHORAD_ACCESS_KEY"));
}

#[test]
fn a_data_folder_that_cannot_be_made() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("file");
    std::fs::write(&file, "x").unwrap();
    let anonymous = config(&dir, "anonymous = true");
    let out = amqhorad().args(["--data", file.join("sub").to_str().unwrap(), "--config", &anonymous]).output().unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("data folder"));
}

/// Stops the server as Ctrl-C does; whether it ended with success.
fn interrupt(child: std::process::Child) -> bool {
    stop(child, "-INT")
}

/// Sends `signal` (as `kill` writes it) to the server; whether it ended with
/// success.
fn stop(mut child: std::process::Child, signal: &str) -> bool {
    let pid = child.id().to_string();
    Command::new("kill").args([signal, &pid]).status().unwrap();
    child.wait().unwrap().success()
}

#[test]
fn sigterm_stops_cleanly_and_leaves_no_wal() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    std::fs::create_dir(&data).unwrap();
    amqhora::Container::create(data.join("docs.amqhora"), amqhora::CreateOptions::new()).unwrap().close().unwrap();
    let anonymous = config(&dir, "anonymous = true");
    let mut child = amqhorad()
        .args(["--data", data.to_str().unwrap(), "--listen", "127.0.0.1:0", "--config", &anonymous])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
    let addr = line.trim().strip_prefix("amqhorad listening on http://").expect(&line).to_string();
    assert_eq!(reqwest::get_path(&addr, "/docs?list-type=2"), 200, "the bucket is open");
    assert!(data.join("docs.amqhora-wal").exists(), "open in WAL mode");
    assert!(stop(child, "-TERM"), "SIGTERM stops the server cleanly");
    assert!(!data.join("docs.amqhora-wal").exists(), "back to the rollback journal");
    assert!(!data.join("docs.amqhora-shm").exists());
}

#[test]
fn two_accounts_with_one_key_stop_the_start() {
    let dir = tempfile::tempdir().unwrap();
    let file = config(&dir, "[[accounts]]\naccess_key = \"AK\"\nsecret_key = \"SK2\"\n");
    let out = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--config", &file])
        .env("AMQHORAD_ACCESS_KEY", "AK")
        .env("AMQHORAD_SECRET_KEY", "SK")
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&out.stderr).contains("two accounts share the access key or the secret key of AK"));
}

#[test]
fn an_address_in_use() {
    let dir = tempfile::tempdir().unwrap();
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = taken.local_addr().unwrap().to_string();
    let anonymous = config(&dir, "anonymous = true");
    let out = amqhorad()
        .args(["--data", dir.path().to_str().unwrap(), "--listen", &addr, "--config", &anonymous])
        .output()
        .unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("cannot listen"));
}

mod reqwest {
    /// The status of a GET, with a plain TCP request: the test needs no
    /// runtime.
    pub fn blocking_get(url: &str) -> u16 {
        get_path(url.strip_prefix("http://").unwrap().trim_end_matches('/'), "/")
    }

    /// The status of a GET of `path` at `addr`.
    pub fn get_path(addr: &str, path: &str) -> u16 {
        use std::io::{Read, Write};
        let mut s = std::net::TcpStream::connect(addr).unwrap();
        write!(s, "GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n").unwrap();
        let mut out = String::new();
        s.read_to_string(&mut out).unwrap();
        out.split(' ').nth(1).unwrap().parse().unwrap()
    }
}
