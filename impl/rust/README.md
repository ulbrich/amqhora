# amqhora (Rust)

The Rust implementation of [Amqhora](../../README.md): one SQLite database
that holds a tree of folders and versioned files. The format is defined in
[SPECIFICATION.md](../../SPECIFICATION.md).

## Install

The crate is not on crates.io. Depend on it from the repository:

```toml
[dependencies]
amqhora = { git = "https://github.com/ulbrich/amqhora" }
```

Rust 1.88 or later (edition 2024). SQLite is compiled into the crate
(`rusqlite` with the `bundled` feature), so the minimum SQLite version the
format needs (3.38) is always met; a C compiler is needed to build it.

## Quick start

```rust
use amqhora::{Code, Container, CreateOptions, Id, PROPERTY_PURPOSE, VersionOptions};

fn main() -> amqhora::Result<()> {
    let c = Container::create("notes.amqhora", CreateOptions::new())?; // Container::open for an existing file

    let docs = c.create_folder(Id::ROOT, "Docs")?;
    let readme = c.create_file(docs, "readme.md")?;

    c.set_keep_copies(readme, None)?; // keep every version; the default keeps only the newest per branch
    let v1 = c.write(readme, b"# Notes", "text/markdown", VersionOptions::new().comment("First draft"))?;
    c.write(readme, b"# Notes\n\nMilk.", "text/markdown", VersionOptions::new())?;
    let content = c.read(readme)?; // None while a file has no content
    assert_eq!(content.as_deref(), Some(&b"# Notes\n\nMilk."[..]));
    c.set_head(readme, v1)?; // back to "1"
    c.write(readme, b"# Ideas", "text/markdown", VersionOptions::new())?; // a branch: "1.1.1"
    let labels: Vec<String> = c.versions(readme)?.into_iter().map(|v| v.label).collect();
    assert_eq!(labels, ["1", "2", "1.1.1"]);

    c.trash().delete(docs)?; // to the trash, with everything in it
    c.trash().restore(docs)?; // and back; restore_as takes a new name

    c.node_properties().set(readme, PROPERTY_PURPOSE, "Shopping notes. Append items; never delete the history.")?;
    for hit in c.search().query("shopping", 10)? {
        println!("{} {}", hit.path, hit.snippet);
    }

    assert!(c.create_folder(Id::ROOT, "Docs").unwrap_err().is(Code::NameTaken));
    Ok(())
}
```

`create_file_with_content` creates a file with its first version in one
transaction, so a failed write leaves no empty file behind;
`create_file_from` does the same with content streamed from a reader, as
`write_from` writes it.

## API groups

The tree and the content are methods of `Container`: `create_folder`,
`create_file` (and `…_with` variants that take `NodeOptions`),
`create_file_with_content`, `create_file_from`, `rename`, `move_node`, `move_as`
(a move under a new name, in one transaction), `copy`, `root`, `node`, `role` (the app's role of a node, if any), `children`, `all_children`, `node_at`,
`path_of`, `set_writable`,
`set_deletable`, `write`, `write_from`, `read`, `read_version`, `open_reader`
(with `ReadOptions`), `version`, `versions`, `set_head`, `revert`,
`set_keep_copies`, `export`, `import`, `merge` and `info`. The rest is
grouped:

| Group | Methods |
|---|---|
| `trash()` | `delete`, `restore`, `restore_as`, `purge`, `empty`, `contains`, `delete_version`, `restore_version` |
| `properties()` | `get`, `all`, `set`, `remove`: the app's metadata of the container |
| `node_properties()` | `get`, `all`, `set`, `remove`: metadata per node; keys `PROPERTY_TITLE`, `PROPERTY_PURPOSE`, … |
| `previews()` | `set`, `get`, `all`, `remove`, `set_container`, `container`, `use_as_container` |
| `encryption()` | `add_password`, `add_key`, `unlock`, `unlock_with_key`, `lock`, `is_unlocked`, `keys`, `remove_key`, `seal`, `rekey_with_password`, `rekey_with_key` |
| `signatures()` | `sign_version`, `sign_container` (any `Ed25519Signer`, such as `SigningKey`), `verify`, `all`, `of_version` |
| `extensions()` | `register`, `get`, `all`, `remove`: the register of `x_…` and `cache_…` tables |
| `search()` | `query`, `refresh`, `drop` |
| `maintenance()` | `check`, `repair`, `compact`, `clean_copy`, `collect_garbage`, `dump` |

Options are builders passed by value as the last argument: `VersionOptions`,
`NodeOptions`, `ImportOptions`, `CleanCopyOptions`, `CreateOptions` and
`OpenOptions` (clock, ID source, random source, Argon2id cost).
`CreateOptions::from` takes the `OpenOptions` of a new container.
`Container::create_in_memory` makes a container in memory.

## Errors

- A broken rule of the format is `Error::Format`; `Error::code` gives its
  `Code` (such as `NAME_TAKEN`), the same in every implementation, and
  `err.is(Code::NameTaken)` checks it.
- Other errors come from SQLite, the file system, a wrong argument, or a
  damaged archive on import.
- A failed operation changes nothing. An operation that would change nothing
  succeeds without a new timestamp or change count.
- Files are untrusted: damage is `CORRUPT`, never a panic, and no walk over a
  tree, a version chain or an archive path recurses per level.

## Concurrency

- The API is synchronous. A `Container` is `Send` and `Sync`; its operations
  run one at a time on one SQLite connection.
- The clock, the ID and random sources and `Ed25519Signer::sign` are called
  while the container's lock is held: they must not call that container.
- A signer runs between the read transaction that checks and the write
  transaction that checks again and stores, so a slow key holds no lock of
  the file.

## Platform notes

- Connections apply `SQLITE_DBCONFIG_DEFENSIVE` and the `sqlite3_limit()`
  values of rule R10; the bundled SQLite has FTS5 for search.
- Cryptography comes from the RustCrypto crates (Ed25519, XChaCha20-Poly1305,
  Argon2id, HKDF, HMAC); `flate2` handles deflate in ZIP files.

## Tests

```sh
make rust-test    # from the repository root
make rust-lint    # cargo fmt --check and clippy -D warnings
```

`tests/conformance.rs` runs every case in
[`../../conformance/`](../../conformance/README.md); the unit test
`crypto_vectors` checks `conformance/crypto.json`.

Licence: MIT or Apache-2.0, at your option.
