# Amqhora specification in Lean 4

The executable model of every Amqhora operation, proofs of its invariants, and
the generator of the conformance tests. It depends on nothing but Lean's core
library. License: CC0 1.0.

| File | Content |
|---|---|
| `Amqhora/Basic.lean` | Types: IDs, nodes, error codes, limits, valid names and version strings |
| `Amqhora/Sha256.lean` | SHA-256, so the model fixes the content hash exactly |
| `Amqhora/Hmac.lean` | HMAC-SHA-256 and HKDF-SHA-256: the derived keys, name MACs and content MACs of field encryption |
| `Amqhora/Tree.lean` | The folder-tree operations, with their checks in the order that decides which error is reported |
| `Amqhora/Content.lean` | Content and versions: `write`, `setHead`, `revert`, version strings, chunks, pruning; app properties |
| `Amqhora/Trash.lean` | The trash of versions, `setKeepCopies`, `emptyTrash`, `gcBlobs` |
| `Amqhora/Previews.lean` | Previews: `setPreview`, `useAsContainerPreview`, `removePreviews`, `previewFor` |
| `Amqhora/Signatures.lean` | RFC 8785 canonical JSON, the signed payloads, `signVersion`, `signContainer`, `verify` |
| `Amqhora/Encryption.lean` | Field encryption: `addKey`, `unlock`, `lock`, `removeKey`, `createSealed`, `writeSealed`, `sealNode`, `rekey`; the key checks of the other operations are in their own files |
| `Amqhora/Copy.lean` | `copy`: a file or a folder with new IDs, version "1" of each file, its check order |
| `Amqhora/Merge.lean` | `merge`: two copies of a container as one, with the conflicts it fixed; not an `Op` |
| `Amqhora/Ops.lean` | `Op`: every operation as one value, and `Op.apply` (the test names are in `Vectors.opJson`) |
| `Amqhora/Invariants.lean` | `State.wellFormed`: every invariant as a computable check |
| `Amqhora/Proofs.lean` | Theorems that hold for every state and every operation |
| `Vectors.lean` | Writes `conformance/*.json` and checks `wellFormed` after every generated step; checks `Hmac.lean` against RFC 4231 |

```sh
make spec            # build and check all proofs
make spec-axioms     # show the axioms the theorems use; fails if a proof uses `sorry`
make conformance     # regenerate the conformance tests
```

## How the model relates to the file format

The model describes what a container *means*, not its bytes. Sealing is
modelled by what it changes (sealed flags, MACs, which operations need the
key), not by ciphertexts: those depend on random nonces, and `crypto.json`
checks the implementations' cryptography instead. IDs are natural
numbers here; the tests write ID `n` as the UUID whose last bytes hold `n`, and
`0` is the nil UUID, the root. Times are passed into every operation, so results
never depend on a clock.

Each operation returns either a new state or an error code. When several errors
apply, the first check in the order written in the model's files wins;
implementations must check in the same order. The header of `Tree.lean` states
the rule behind the order.

## Proof status: folder tree

| Invariant | Status |
|---|---|
| Node tombstones only grow (`tombstones_grow`) | Proven |
| No node carries the ID of a hard-deleted node (`reachable_noTombstonedNodes`) | Proven for every container |
| Node IDs are unique (`reachable_nodeIdsUnique`) | Proven for every container |
| A non-deletable node is never removed (`reachable_non_deletable_survives`) | Proven for every container |
| A soft delete only hides deletable nodes (`softDelete_needs_deletable_subtree`) | Proven |
| Exactly one root | Checked after every generated step |
| Every parent exists and is a folder or the root | Checked after every generated step |
| No cycles | Checked after every generated step |
| Names unique per folder among nodes not soft-deleted | Checked after every generated step |
| Names valid | Checked after every generated step |
| No node deeper than 255 levels | Checked after every generated step |
| Property and preview operations change neither nodes nor versions (`KeepsNodes`, a case of `outcome`) | Proven |
| Previews belong to existing nodes, one per node and size; sizes and media types valid | Checked after every generated step |
| Signing changes neither nodes nor versions; verifying changes nothing | Proven |
| Signature IDs unique and unlike node and version IDs; a version's signature belongs to an existing version and matches its payload | Checked after every generated step |
| Key operations change neither nodes nor versions (`KeepsNodes`) | Proven |
| `copy` only adds nodes, with fresh IDs that were never hard-deleted, and only adds versions (`copy_ok`, outcome `adds`) | Proven |
| `seal` keeps every node's ID and every version's description (`sealNode_ok`, outcome `maps`); `rekey` changes neither nodes nor versions' descriptions (`rekey_ok`) | Proven |
| Key IDs unique and unlike other IDs; passwords and labels valid; a data key of 32 bytes whenever there are keys; nothing sealed and never unlocked without a key; the root's name never sealed; a version is sealed exactly when its blob is; a file with sealed content has only sealed previews (`encryptionValid`) | Checked after every generated step |
| `emptyTrash` removes only deletable nodes (`emptyTrash_ok`, so `reachable_non_deletable_survives` covers it) | Proven |
| App property keys unique; keys and values within their limits | Checked after every generated step |

## Proof status: content and versions

| Invariant | Status |
|---|---|
| A version never disappears without a tombstone, and its description (file, version string, media type, comment, author, time) never changes: only its parent (pruning), `deletedAt`, and the blob when it is sealed (`versions_kept`) | Proven |
| `write`, `set_head`, `revert`, `soft_delete_version`, `restore_version` and `set_keep_copies` fail on a read-only file (`content_frozen`) | Proven |
| Node and version IDs unique across both; no tombstoned version | Checked after every generated step |
| Versions belong to files; parents are versions of the same file | Checked after every generated step |
| Version strings unique per file, also against the strings of hard-deleted versions; digits and dots only, at most 255 bytes, and descending from their parent's | Checked after every generated step |
| Heads point to a version of their own file that is not in the trash | Checked after every generated step |
| Blobs unique; split into chunks of exactly `chunk_size` | Checked after every generated step |
| Files with versions have a head; a version's media type is valid and its blob exists | Checked after every generated step |
| Comments and authors are non-empty and within their limits | Checked after every generated step |
| Folders and the root are always writable and keep `keep_copies = 0`; `chunk_size` is 1 byte to 64 MiB | Checked after every generated step |

`merge` is not an operation of one container, so the theorems about
operations do not cover it: a hard delete in one copy removes a node the other
made non-deletable. The generator checks every merge instead: the result is
`wellFormed`, the same in both directions, and merging it again with either
copy or with itself changes nothing.

"Proven for every container" means: the new container has the property, and
every operation keeps it (`Reachable` in `Proofs.lean`). "Checked" means
`State.wellFormed` holds after each generated step; `make conformance` prints
the counts. Proving these for all states is the next step for the tree; the
cycle proof for `move` is the hardest of them.
