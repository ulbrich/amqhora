# Amqhora conformance tests

Generated from the Lean specification by `make conformance`. Do not edit these
files; change the specification instead. `make check` fails if they are out of
date. License: CC0 1.0, except 12 cases of `ed25519_verify` in `crypto.json`
(their `source` starts with "Taming the many EdDSAs"), which come from
[ed25519-speccheck](https://github.com/novifinancial/ed25519-speccheck) under
Apache-2.0.

Every implementation runs all cases and must produce exactly the expected
results.

| File | Slice |
|---|---|
| `tree.json` | The folder tree and app properties |
| `content.json` | Content and versions (with tree operations in between) |
| `history.json` | The trash of versions, pruning, emptying the trash, unused content (with content and tree operations in between) |
| `previews.json` | Previews (with tree operations in between) |
| `signatures.json` | Signing and verifying (with content and tree operations in between) |
| `encryption.json` | Field encryption: keys, sealed names, content and previews, sealing what is stored, a new data key (with content, tree, preview and signature operations in between) |
| `copy.json` | Copies of files and folders (with content, tree and version operations in between) |
| `merge.json` | Merging two copies of a container (below) |
| `crypto.json` | Test vectors of the cryptography (below) |

All files but `merge.json` and `crypto.json` have the same format.

## Format

```json
{
  "format": "amqhora-conformance/1",
  "slice": "tree",
  "cases": [
    {
      "name": "create folders and files",
      "created_at": 1700000000000,
      "chunk_size": 4194304,
      "steps": [
        { "op": "create_folder", "id": "…01", "parent": "…00", "name": "Docs",
          "now": 1700000001000, "expect": "ok" }
      ],
      "final": { "nodes": [ … ], "versions": [ … ], "blobs": [ … ], "tombstones": [ … ], "properties": [ … ] }
    }
  ]
}
```

To run a case:

1. Create an empty container with `meta.chunk_size = chunk_size`. Its clock
   returns `created_at`; its container ID must be
   `ffffffff-ffff-ffff-ffff-ffffffffffff`, which container signatures cover.
2. For each step, set the clock to `now` (if present) and run `op`. For
   `create_folder` and `create_file`, the next ID the container generates must
   be `id`; for `write` and `revert`, it must be `new_version_id`; for
   `sign_version` and `sign_container`, `new_signature_id`; for `add_password`
   and `add_key`, `id`; for `rekey`, `id`, and the random source returns
   `data_key`, then `key_id`; for `copy`, the IDs of `new_ids` in order and,
   when they run out, the root's ID (which is taken). If an `add_password` or
   `add_key` step has `data_key` and `key_id`, the container's random source
   must return those bytes first (the data key, then its `key_id`); other random bytes (salts, nonces) never
   show in the dump. Passwords cost 8 KiB and 1 pass of Argon2id in the tests.
3. Compare the result with `expect`: `"ok"`, or the error code
   (`NOT_FOUND`, `ID_TAKEN`, `HARD_DELETED`, `INVALID_NAME`, `NOT_A_FOLDER`,
   `IS_ROOT`, `NAME_TAKEN`, `CYCLE`, `IN_TRASH`, `NOT_IN_TRASH`,
   `NOT_DELETABLE`, `NOT_A_FILE`, `NESTED_TOO_DEEP`, `INVALID_PROPERTY`,
   `NOT_WRITABLE`, `INVALID_MEDIA_TYPE`, `INVALID_TEXT`, `VERSION_TOO_LONG`,
   `IS_HEAD`, `INVALID_PREVIEW`, `NOT_ENCRYPTED`, `LOCKED`, `WRONG_KEY`,
   `LAST_KEY`, `INVALID_KEY`). A failed step must not change anything, and neither does
   a step that succeeds without anything to change (renaming to the same name,
   for example): no timestamp and no `change_count` moves.
4. After the last step, compare the canonical dump with `final`, and read every
   version's content back: its SHA-256 must be the version's `blob` (for a
   sealed version, its HMAC with the content key, which reading checks; while
   the container is locked, sealed versions are skipped).

| Operation | Fields |
|---|---|
| `create_folder`, `create_file` | `id`, `parent`, `name`, `now`; `sealed: true` for a sealed name |
| `rename` | `id`, `name`, `now` |
| `move` | `id`, `parent`, `now` |
| `soft_delete` | `id`, `now` |
| `restore` | `id`, `name` (new name or `null`), `now` |
| `purge` | `id` |
| `set_deletable`, `set_writable` | `id`, `value` (`true` or `false`), `now` |
| `write` | `id` (the file), `new_version_id`, `content`, `media_type`, `comment`, `created_by` (both may be `null`), `now`; `sealed: true` for sealed content |
| `set_head` | `id` (the file), `version_id`, `now` |
| `revert` | `id` (the file), `version_id` (the one to copy), `new_version_id`, `comment`, `created_by`, `now` |
| `set_property` | `key`, `value` (text); no `now`: app properties carry no timestamps |
| `remove_property` | `key`; removing a key that is not set succeeds and changes nothing |
| `soft_delete_version` | `id` (the file), `version_id`, `now` |
| `restore_version` | `id` (the file), `version_id`; no `now`: only `deleted_at` changes, back to `null` |
| `set_keep_copies` | `id` (the file), `value` (a number, or `null` to keep every version), `now` |
| `empty_trash`, `gc_blobs` | no fields |
| `set_preview` | `id` (the node; the root for the container preview), `image` (hex), `max_px`, `now` |
| `use_as_container_preview` | `id`, `now` |
| `remove_previews` | `id` |
| `sign_version` | `id` (the file), `version_id`, `new_signature_id`, `private_key` and `public_key` (Ed25519, hex), `signer` (text or `null`), `now` |
| `sign_container` | `new_signature_id`, `private_key`, `public_key`, `signer`, `now` |
| `verify` | `id` (the signature); a successful step also has `result`: `valid`, `changed` or `invalid` |
| `add_password` | `id`, `password` (text), `label` (text or `null`), `now`, and `data_key` and `key_id` (hex) if the container has no key yet |
| `add_key` | as `add_password`, with `raw_key` (hex) instead of `password` |
| `unlock` | `password` or `raw_key` |
| `lock` | no fields |
| `remove_key` | `id` |
| `copy` | `id` (the node), `parent` (the folder to copy into), `name` (text, or `null` for the node's own name), `new_ids`, `now` |
| `seal` | `id` (the node to seal with everything below it) |
| `rekey` | `id` (the new wrapping), `password` or `raw_key`, `label`, `data_key` and `key_id` (hex), `now` |

`content` is text; the bytes are its UTF-8 encoding.

IDs are 32 lowercase hex digits (a UUID without dashes). Times are Unix
milliseconds.

### Canonical dump

```json
{
  "nodes": [
    { "id": "…", "parent": "…" | null, "type": "root" | "folder" | "file",
      "name": "…" | null, "name_sealed": false, "name_mac": "<hex>" | null, "head": "…" | null, "is_writable": true, "is_deletable": true,
      "keep_copies": 0 | null, "change_count": 0,
      "created_at": 0, "updated_at": 0, "changed_at": 0, "deleted_at": 0 | null }
  ],
  "versions": [
    { "id": "…", "node": "…", "parent": "…" | null, "version": "2.1.1",
      "blob": "<sha-256 hex>", "media_type": "text/plain", "comment": "…" | null,
      "created_by": "…" | null, "created_at": 0, "deleted_at": 0 | null, "sealed": false }
  ],
  "blobs": [ { "hash": "<sha-256 hex>", "size": 10, "chunks": [4, 4, 2], "sealed": false } ],
  "tombstones": [ { "id": "…", "kind": "node" | "version", "node": "…" | null, "version": "…" | null } ],
  "properties": [ { "key": "…", "value": "…" } ],
  "previews": [ { "node": "…", "max_px": 64, "media_type": "image/png", "hash": "<sha-256 hex>" | null,
                  "size": 120, "created_at": 0, "sealed": false } ],
  "signatures": [ { "id": "…", "scope": "version" | "container", "version": "…" | null,
                    "scheme": "ed25519", "signer": "…" | null, "public_key": "<hex>" | null,
                    "payload": "<the signed JSON>", "created_at": 0 } ],
  "keys": [ { "id": "…", "key_id": "…", "kdf": "argon2id" | "raw", "label": "…" | null, "created_at": 0 } ],
  "unlocked": false
}
```

Nodes, versions and tombstones are sorted by ID (byte order, which equals the
order of the hex strings), blobs by hash, properties by key (byte order of
the UTF-8 encoding, SQLite's `BINARY` collation), previews by node and
`max_px`, signatures and keys by ID. A preview's `hash` and `size` are the SHA-256 and
length of its image. The dump leaves out the signature bytes: Ed25519 is
deterministic, but the runners check them by verifying every signature at the
end of a case instead, which must not give `invalid`. `chunks` lists the sizes of the
blob's chunks in order. A version's tombstone names its file (`node`) and its
version string; a node's has `null` for both.

Sealed values appear in plain form while the container is unlocked; while it
is locked, a sealed name, comment or author is `null`, and so is a sealed
preview's `hash`. A preview's `size` is always the length of the plain image.
A sealed blob's `hash` (and the `blob` of its versions) is HMAC-SHA-256 with
the content key, `name_mac` HMAC-SHA-256 of the plain name with the name MAC
key. `unlocked` says whether the connection holds the data key.

## `merge.json`

A merge case has no `steps` and no `final`; instead:

1. Create container A as above and run the steps of `base`.
2. Make copy B: a copy of A's file, opened anew, so locked (`VACUUM INTO`
   will do). With `"other_container": true`, B is instead a new container
   whose ID is `ffffffff-ffff-ffff-ffff-fffffffffffe`.
3. Run the steps of `a` on A and those of `b` on B, as above.
4. Merge B into A and compare with `expect`. If it is `"ok"`, A's dump must
   be `merged` and the conflicts, in order, `conflicts` (each `kind` and
   `id`); merging B into A again must change nothing. Otherwise A must not
   have changed. B never changes.
5. Do it all again the other way: merge A into B; B's dump must be `merged`.

## `crypto.json`

Test vectors for the cryptography the format uses; every implementation checks
them with the libraries it uses:

| Key | What |
|---|---|
| `ed25519` | RFC 8032, section 7.1: private key, public key, message, signature |
| `ed25519_verify` | Verification edge cases: `source`, `case` (what it tests), `public_key`, `message`, `signature`, and `valid`, whether the signature is valid under the rule of README 2.10 |
| `hmac_sha256` | RFC 4231, test cases 1 and 2 |
| `hkdf_sha256` | RFC 5869, test case 1 (with salt; Amqhora's own derivation has none) |
| `xchacha20poly1305` | draft-irtf-cfrg-xchacha, A.3.1: key, nonce, associated data, plaintext, ciphertext with tag |
| `argon2id` | Password, salt, memory, passes, output (one lane, 32 bytes) |
| `amqhora` | A data key and its `key_id`, the derived keys, a name MAC and a content MAC, a sealed name with its nonce and associated data, and a password-wrapped data key |

The Argon2id outputs and the `amqhora` section were computed with Go's
`golang.org/x/crypto` and confirmed with libsodium in the Dart tests.

`ed25519_verify` holds 27 cases. Only 4 are valid. A verifier must give
exactly the expected boolean for each; it is the result of libsodium's
`crypto_sign_verify_detached` (checked with libsodium 1.0.18).

| Cases | Source | What they test |
|---|---|---|
| 12 | "Taming the many EdDSAs" (Chalkias, Garillot, Nikolaenko, 2020), cases 0 to 11 of `cases.json` in github.com/novifinancial/ed25519-speccheck | Public key A and commitment R of small or mixed order, S ≥ L, non-canonical encodings of A and R. Only case 3 is valid |
| 13 | Built for Amqhora with curve25519-dalek | A plain valid signature; S + L; S with its top bits set; A or R the neutral element, also as y = p + 1 and with the sign bit set; A of order 8 or 4 where the equation still holds; A of mixed order where k is or is not a multiple of 8 (only the first is valid); A not on the curve |
| 2 | RFC 8032, 7.1 | Test 1 (valid) and test 2 with one bit of the message changed |

The cases where "the equation holds" are the ones a lax verifier accepts:
they separate the strict rule from cofactored verification and from
verifiers that skip the small-order checks.
