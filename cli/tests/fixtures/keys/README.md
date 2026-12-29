# Test keys

Keys for the command line's tests, made once with `ssh-keygen`: signing in
`cli/tests/signatures.rs`, signing sealed versions and refusing an SSH key as
an unlock key in `cli/tests/encryption.rs`, and a signature for `verify` in
`cli/tests/mcp.rs`. They are public: never use them for anything else.

| File | Key |
|---|---|
| `ed25519`, `ed25519.pub` | Ed25519, no passphrase, comment `Test Key <test-only@example.invalid>` |
| `other`, `other.pub` | A second Ed25519 key, no passphrase, comment `other test key` |
| `encrypted-ctr` | Ed25519 with a passphrase, `aes256-ctr` (the default of `ssh-keygen`) |
| `encrypted-gcm` | The same with `-Z aes256-gcm@openssh.com` |
| `encrypted-chacha` | The same with `-Z chacha20-poly1305@openssh.com` |
| `encrypted-aes128` | The same with `-Z aes128-ctr` |
| `passphrase` | The passphrase of the `encrypted-…` keys |
| `rsa` | RSA, 1024 bits, no passphrase, to be refused (`INVALID_KEY`) |
| `ecdsa` | ECDSA P-256, no passphrase, to be refused (`INVALID_KEY`) |
