# amqhora (Rust)

The Rust implementation of [Amqhora](../../README.md), an open file format that
stores a tree of versioned files in a single SQLite database.

```rust
use amqhora::{Code, Container, CreateOptions, Id, NodeOptions, OpenOptions, VersionOptions};

let c = Container::create("notes.amqhora", CreateOptions::new())?; // Container::open for an existing file

let docs = c.create_folder(Id::ROOT, "Docs")?;
let readme = c.create_file(docs, "readme.md")?;
c.soft_delete(docs)?; // to the trash
c.restore(docs)?;     // and back; restore_as takes a new name
assert_eq!(c.path_of(readme)?, "Docs/readme.md");

let v1 = c.write(readme, b"# Notes", "text/markdown",
    VersionOptions::new().comment("First draft").author("Jane Doe"))?;
let v2 = c.write(readme, b"# Notes\n", "text/markdown", VersionOptions::new())?;
c.set_head(readme, v1)?;                          // back to "1"; the next write branches: "1.1.1"
c.revert(readme, v2, VersionOptions::new())?;     // or copy v2 as a new version on top
let content = c.read(readme)?;                    // None while a file has no content
let versions = c.versions(readme)?;               // oldest first; label is "1", "2", "1.1.1", …
// a file with version "1" in one transaction: no empty file if the write fails
let todo = c.create_file_with_content(docs, "todo.txt", b"milk", "text/plain",
    NodeOptions::new(), VersionOptions::new())?;

assert!(c.create_folder(Id::ROOT, "Docs").unwrap_err().is(Code::NameTaken));
```

- Failed operations change nothing. A broken rule of the format is an
  `Error::Format`; `Error::code` gives its `Code` (such as `NAME_TAKEN`), the
  same in every implementation. Other errors come from SQLite, the file system,
  a wrong argument, or a damaged archive on import.
- An operation that would change nothing (renaming to the same name, say)
  succeeds and changes nothing: no timestamp, no change count.
- Options are builders passed by value as the last argument:
  `create_file(parent, name)` uses the defaults, `create_file_with(parent,
  name, NodeOptions::new().sealed_name(true))` does not. `CreateOptions::from`
  takes the `OpenOptions` (clock, ID source, random source, Argon2id cost) of
  a new container.
- A `Container` can be shared between threads; its operations run one at a
  time on one SQLite connection.
- The clock, the ID and random sources, `Ed25519Signer::sign`,
  `CmsSigner::sign_cms` and a CMS timestamper are called while the
  container's lock is held: they must not call that container. Signers and
  timestampers run between the read transaction that checks and the write
  transaction that checks again and stores, so they hold no lock of the file.
- `OpenOptions::clock`, `id_source` and `random` replace the clock and the
  sources of IDs and random bytes, which the conformance tests use. New IDs are
  UUIDv7.
- SQLite is bundled (`rusqlite` with the `bundled` feature), so the minimum
  version the format needs is always met.
- Content is stored once per SHA-256 and split into chunks of
  `CreateOptions::chunk_size` bytes (default 4 MiB, at most 64 MiB), fixed when
  the container is created. `open_reader` and `write_from` stream it chunk by
  chunk.
- Files are untrusted: damage is `CORRUPT`, never a panic, and no walk over a
  tree, a version chain or an archive path recurses per level.
- `Container::create_in_memory` makes a container in memory.

## Signatures

```rust
use amqhora::{Certificate, CmsKey, CmsSignOptions, KeyCmsSigner, SignatureStatus, VerifyOptions};

let sig = c.sign_version(file, version, &ed25519_key, "Jane")?;   // Ed25519
let chain = vec![Certificate::from_der(&leaf_der)?, Certificate::from_der(&intermediate_der)?];
let signer = KeyCmsSigner::new(CmsKey::from_pkcs8_der(&key_der)?, chain)?; // or your own CmsSigner
let options = CmsSignOptions::new()
    .signing_time(now_ms)
    .timestamper(|imprint, hash| ask_tsa(imprint, hash)); // CAdES-T, optional
let cms = c.sign_version_cms(file, version, &signer, "Jane", options)?;
let v = c.verify_with(cms, VerifyOptions::new().anchors(vec![root]).time(now_ms))?;
assert_eq!(v.status, SignatureStatus::Valid); // also v.chain, v.timestamp, v.tsa_chain, v.validated_at
```

- CMS signatures (README 2.10) are built and checked by hand, as the Go
  reference does: strict DER (`src/der.rs`, a port of `cryptobyte`), X.509 as
  Go's `crypto/x509` parses it (`src/x509.rs`), and the profile, the
  greedy path building and the check order of `impl/go/cms.go`
  (`src/cms.rs`). The RustCrypto crates `p256`, `p384` and `rsa` do only the
  signature mathematics.
- An external signer (`CmsSigner`) gives its certificates, an algorithm and
  the raw signature over the signed attributes; the library checks it and
  writes the same DER as every implementation. A signer that does not fit,
  or whose signature does not verify, is `Error::Signing`; one that fails, or
  a timestamper that fails, `Error::Signer` with its own error. A bad
  timestamp token is `INVALID_TIMESTAMP`.
- `verify` without anchors gives `untrusted` at best for CMS; anchors
  without a time are `Error::InvalidArgument`.

## Tests

```sh
make rust-test    # from the repository root; make rust-lint for fmt and clippy
```

`tests/conformance.rs` runs every case in `../../conformance/`; the unit test
`crypto_vectors` checks `conformance/crypto.json`. `tests/cms.rs` covers
what `cms.json` cannot reach: signers and timestampers that fail, damaged
SignedData, the limits, and signing while another connection writes.

License: MIT or Apache-2.0, at your option.
