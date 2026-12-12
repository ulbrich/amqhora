# Test keys

Keys for the tests in `cli/tests/signatures.rs` only, made once with
`ssh-keygen`. They are public: never use them for anything else.

| File | Key |
|---|---|
| `ed25519`, `ed25519.pub` | Ed25519, no passphrase, comment `Test Key <test-only@example.invalid>` |
| `other`, `other.pub` | A second Ed25519 key, no passphrase |
| `encrypted-ctr` | Ed25519 with a passphrase, `aes256-ctr` (the default of `ssh-keygen`) |
| `encrypted-gcm` | The same with `-Z aes256-gcm@openssh.com` |
| `encrypted-chacha` | The same with `-Z chacha20-poly1305@openssh.com` |
| `encrypted-aes128` | The same with `-Z aes128-ctr` |
| `passphrase` | The passphrase of the `encrypted-…` keys |
| `rsa` | RSA, 1024 bits, no passphrase |
| `ecdsa` | ECDSA P-256, no passphrase |
