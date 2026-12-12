//! Ed25519 keys from files: private keys for `sign` (a raw seed, or an
//! OpenSSH private key, also one protected by a passphrase) and public keys
//! for `verify` (OpenSSH public key lines, as in `authorized_keys`, or hex).
//! OpenSSH keys are read with the `ssh-key` crate. Key bytes are wiped after
//! use, and messages never quote a key file's content.

use std::path::Path;

use ssh_key::public::{Ed25519PublicKey, KeyData};
use zeroize::Zeroizing;

use crate::output::{ErrorCode, Failure};
use crate::secret;

/// The most bytes a key file may have; a key file is small.
const MAX_KEY_FILE: u64 = 1 << 20;

/// The key type of Ed25519 in OpenSSH.
const SSH_ED25519: &str = "ssh-ed25519";

/// The start of an OpenSSH private key file.
const OPENSSH_BEGIN: &str = "-----BEGIN OPENSSH PRIVATE KEY-----";

/// A private key read from a file: the 32-byte seed, wiped when dropped,
/// and the comment of an OpenSSH key.
pub struct PrivateKey {
    pub seed: Zeroizing<[u8; 32]>,
    pub comment: Option<String>,
}

/// `INVALID_KEY` for the key file `path`.
fn invalid(path: &Path, message: impl Into<String>) -> Failure {
    Failure::new(ErrorCode::InvalidKey, message).local(path)
}

/// Reads a small file whole, into memory that is wiped when dropped.
pub fn read_small(path: &Path) -> Result<Zeroizing<Vec<u8>>, Failure> {
    use std::io::Read;
    let file = std::fs::File::open(path).map_err(|e| Failure::from(e).local(path))?;
    let mut bytes = Zeroizing::new(Vec::new());
    file.take(MAX_KEY_FILE + 1).read_to_end(&mut bytes).map_err(|e| Failure::from(e).local(path))?;
    if bytes.len() as u64 > MAX_KEY_FILE {
        return Err(invalid(path, "is too large for a key file"));
    }
    Ok(bytes)
}

/// Reads the private key of `--key`: a file of exactly 32 bytes (the seed),
/// 64 hex digits (surrounding white space allowed), or an OpenSSH private
/// key of type `ssh-ed25519`. A key protected by a passphrase is decrypted
/// with the passphrase from `passphrase_file`, else from a prompt.
pub fn private_key(path: &Path, passphrase_file: Option<&Path>) -> Result<PrivateKey, Failure> {
    let bytes = read_small(path)?;
    if let Ok(seed) = <[u8; 32]>::try_from(bytes.as_slice()) {
        return Ok(PrivateKey { seed: Zeroizing::new(seed), comment: None });
    }
    let text = std::str::from_utf8(&bytes).map_err(|_| unknown_private(path))?.trim();
    if let Some(seed) = hex32(text) {
        return Ok(PrivateKey { seed, comment: None });
    }
    if text.starts_with(OPENSSH_BEGIN) {
        return openssh_private(path, text, passphrase_file);
    }
    if text.starts_with("ssh-") || text.starts_with("ecdsa-") {
        return Err(invalid(path, "is a public key; give the private key (the file without .pub)"));
    }
    if text.starts_with("-----BEGIN ") {
        return Err(invalid(
            path,
            "is not an OpenSSH private key; convert it with `ssh-keygen -p -f FILE` (OpenSSH format), \
             or give a raw Ed25519 seed",
        ));
    }
    Err(unknown_private(path))
}

fn unknown_private(path: &Path) -> Failure {
    invalid(
        path,
        "is not an Ed25519 private key: give an OpenSSH private key (ssh-keygen -t ed25519), \
         a file of the 32-byte seed, or the seed as 64 hex digits",
    )
}

/// The seed and comment of an OpenSSH private key (`openssh-key-v1`) of
/// type `ssh-ed25519`. `ssh-key` checks the two check numbers, the padding
/// and that the private part holds the public key; the seed must also make
/// that public key.
fn openssh_private(path: &Path, text: &str, passphrase_file: Option<&Path>) -> Result<PrivateKey, Failure> {
    let damaged = |e: ssh_key::Error| invalid(path, format!("is damaged or not supported: {e}"));
    let mut key = ssh_key::PrivateKey::from_openssh(text).map_err(|e| match e {
        // a type this build of ssh-key does not know, such as ECDSA
        ssh_key::Error::AlgorithmUnknown | ssh_key::Error::AlgorithmUnsupported { .. } => {
            invalid(path, "holds a key of another type than ssh-ed25519; only ssh-ed25519 keys sign")
        }
        e => damaged(e),
    })?;
    let algorithm = key.algorithm();
    if !algorithm.clone().is_ed25519() {
        return Err(invalid(path, format!("holds an {} key; only ssh-ed25519 keys sign", algorithm.as_str())));
    }
    if key.is_encrypted() {
        let passphrase = secret::read(
            passphrase_file,
            &format!("Passphrase for {}: ", path.display()),
            "the key is protected by a passphrase: give --passphrase-file FILE (or set \
             AMQHORA_KEY_PASSPHRASE_FILE), or run amqhora on a terminal to be asked",
        )?;
        key = key.decrypt(passphrase.as_slice()).map_err(|e| match e {
            // the check numbers differ (CTR, ChaCha20), or the tag is wrong (GCM)
            ssh_key::Error::Crypto => {
                Failure::new(ErrorCode::WrongPassphrase, "wrong passphrase for the key").local(path)
            }
            e => damaged(e),
        })?;
    }
    let Some(pair) = key.key_data().ed25519() else {
        return Err(invalid(path, "is damaged: no Ed25519 key in its private part"));
    };
    let seed = Zeroizing::new(pair.private.to_bytes());
    let derived = amqhora::Ed25519Signer::public_key(&amqhora::SigningKey::from_bytes(&seed));
    if derived != pair.public.0 {
        return Err(invalid(path, "is damaged: its seed does not make its public key"));
    }
    let comment = key.comment().as_str_lossy().to_string();
    Ok(PrivateKey { seed, comment: (!comment.is_empty()).then_some(comment) })
}

/// The unlock key of `--unlock-key-file` or `--new-unlock-key-file`: a
/// 256-bit key that unwraps the container's data key (a `raw` wrapping), as
/// a file of exactly 32 bytes or 64 hex digits (surrounding white space
/// allowed). An SSH key cannot unlock a container: it is refused with a
/// message that says so.
pub fn unlock_key(path: &Path) -> Result<Zeroizing<[u8; 32]>, Failure> {
    let bytes = read_small(path)?;
    if let Ok(key) = <[u8; 32]>::try_from(bytes.as_slice()) {
        return Ok(Zeroizing::new(key));
    }
    let text = std::str::from_utf8(&bytes).unwrap_or_default().trim();
    if let Some(key) = hex32(text) {
        return Ok(key);
    }
    if text.starts_with("-----BEGIN ") || text.starts_with("ssh-") {
        return Err(invalid(
            path,
            "is an SSH or other signing key, which cannot unlock a container; an unlock key is a secret of \
             its own: 32 bytes or 64 hex digits (amqhora keys generate FILE makes one)",
        ));
    }
    Err(invalid(path, "is not an unlock key: give a file of 32 bytes or of 64 hex digits"))
}

/// Writes a new unlock key to `path`: 32 bytes from the operating system's
/// random source, as 64 hex digits and a line break. The file must not
/// exist (`EXISTS`); on Unix only its owner may read it (mode 0600) from the
/// start.
pub fn generate_unlock_key(path: &Path) -> Result<(), Failure> {
    use std::io::Write;
    let mut key = Zeroizing::new([0u8; 32]);
    getrandom::fill(&mut key[..])
        .map_err(|e| Failure::new(ErrorCode::Internal, format!("no random bytes from the system: {e}")))?;
    // written into wiped memory directly: no copy of the key stays behind
    let mut text = Zeroizing::new(String::with_capacity(65));
    for b in key.iter() {
        let _ = std::fmt::Write::write_fmt(&mut *text, format_args!("{b:02x}"));
    }
    text.push('\n');
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(path).map_err(|e| Failure::from(e).local(path))?;
    let written = file.write_all(text.as_bytes()).and_then(|_| file.sync_all());
    if let Err(e) = written {
        drop(file);
        let _ = std::fs::remove_file(path);
        return Err(Failure::from(e).local(path));
    }
    Ok(())
}

/// 64 hex digits as 32 bytes.
fn hex32(text: &str) -> Option<Zeroizing<[u8; 32]>> {
    let t = text.as_bytes();
    if t.len() != 64 {
        return None;
    }
    let mut out = Zeroizing::new([0u8; 32]);
    for (i, pair) in t.chunks(2).enumerate() {
        out[i] = (hex_digit(pair[0])? << 4) | hex_digit(pair[1])?;
    }
    Some(out)
}

fn hex_digit(c: u8) -> Option<u8> {
    match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        b'A'..=b'F' => Some(c - b'A' + 10),
        _ => None,
    }
}

/// Lowercase hex.
pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Reads the trusted keys of `--public-key`: lines `ssh-ed25519 BASE64
/// [comment]`, as in `authorized_keys` (options before the key type are
/// skipped), or 64 hex digits. Empty lines, `#` comments and lines of other
/// SSH key types are skipped; a file without any Ed25519 key is an error.
pub fn public_keys(path: &Path) -> Result<Vec<[u8; 32]>, Failure> {
    let bytes = read_small(path)?;
    let text = std::str::from_utf8(&bytes).map_err(|_| invalid(path, "is not a text file of public keys"))?;
    let mut keys = Vec::new();
    for (n, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let at = |m: String| invalid(path, format!("line {}: {m}", n + 1));
        if let Some(key) = hex32(line) {
            keys.push(*key);
            continue;
        }
        let words: Vec<&str> = line.split_whitespace().collect();
        if let Some(i) = words.iter().position(|w| *w == SSH_ED25519) {
            let Some(blob) = words.get(i + 1) else {
                return Err(at("the ssh-ed25519 key is missing".into()));
            };
            let key = ssh_key::PublicKey::from_openssh(&format!("{SSH_ED25519} {blob}"))
                .map_err(|e| at(format!("the ssh-ed25519 key cannot be read: {e}")))?;
            match key.key_data() {
                KeyData::Ed25519(k) => keys.push(k.0),
                _ => return Err(at("the key is not an ssh-ed25519 key".into())),
            }
            continue;
        }
        let other = |w: &&str| w.starts_with("ssh-") || w.starts_with("ecdsa-") || w.starts_with("sk-");
        if words.iter().any(other) {
            continue;
        }
        return Err(at("is neither an OpenSSH public key line nor 64 hex digits".into()));
    }
    if keys.is_empty() {
        return Err(invalid(path, "holds no Ed25519 public key (ssh-ed25519 or 64 hex digits)"));
    }
    Ok(keys)
}

/// A public key as OpenSSH writes it: `ssh-ed25519 AAAA…`; `None` if it is
/// not 32 bytes.
pub fn ssh_public_key(key: &[u8]) -> Option<String> {
    let key = <[u8; 32]>::try_from(key).ok()?;
    ssh_key::PublicKey::from(Ed25519PublicKey(key)).to_openssh().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hex_seeds() {
        let h = "00".repeat(31) + "Ff";
        assert_eq!(hex32(&h).unwrap()[31], 0xff);
        assert!(hex32(&"0".repeat(63)).is_none());
        assert!(hex32(&("g".to_string() + &"0".repeat(63))).is_none());
    }

    // The public key of RFC 8032's first test vector, as OpenSSH writes it.
    #[test]
    fn ssh_form() {
        let key = hex32("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a").unwrap();
        let line = ssh_public_key(&key[..]).unwrap();
        assert_eq!(line, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdamAGCsQq31Uv+08lkBzoO4XLz2qYjJa8CGmj3B1Ea");
        assert!(ssh_public_key(&[0; 31]).is_none());
    }
}
