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
| `Amqhora/Content.lean` | Content and versions: `write`, `createFileWithContent`, `setHead`, `revert`, version strings, chunks, pruning; app properties |
| `Amqhora/Trash.lean` | The trash of versions, `setKeepCopies`, `emptyTrash`, `gcBlobs` |
| `Amqhora/Previews.lean` | Previews: `setPreview`, `useAsContainerPreview`, `removePreviews`, `previewFor` |
| `Amqhora/Signatures.lean` | RFC 8785 canonical JSON, the signed payloads, `signVersion`, `signContainer`, `verify`; CMS signatures: greedy certification paths (`buildPath`), their rules (`pathAllowed`, `pathTimeStatus`), the order of the checks (`State.cmsStatus`), and the token a timestamper returns while signing (`Cms.timestampAccepted`, `INVALID_TIMESTAMP`) |
| `Amqhora/Encryption.lean` | Field encryption: `addKey`, `unlock`, `lock`, `removeKey`, `createSealed`, `writeSealed`, `sealNode`, `rekey`; the key checks of the other operations are in their own files |
| `Amqhora/Copy.lean` | `copy`: a file or a folder with new IDs, version "1" of each file, its check order |
| `Amqhora/Merge.lean` | `merge`: one copy of a container merged into another, with the conflicts it fixed there; not an `Op` |
| `Amqhora/Ops.lean` | `Op`: every operation as one value, and `Op.apply` (the test names are in `Vectors.opJson`) |
| `Amqhora/Invariants.lean` | `State.wellFormed`: every invariant as a computable check |
| `Amqhora/Proofs.lean` | Theorems that hold for every state and every operation |
| `Amqhora/ProofsTree.lean` | `TreeInv`: every operation keeps the folder tree valid (`op_treeInv`, `reachable_tree_wellFormed`) |
| `Amqhora/ProofsContent.lean` | `sealNode` and `rekey` keep every version's plain content |
| `Amqhora/ProofsVersions.lean` | `VersionInv`: every operation keeps IDs, versions' files and heads valid (`op_versionInv`, `reachable_versions_wellFormed`); the chunk size never changes |
| `Vectors.lean` | Writes `conformance/*.json` and checks `wellFormed` after every generated step; checks `Hmac.lean` against RFC 4231 |
| `ExchangeVectors.lean` | Writes `conformance/exchange.json` (called by `Vectors.lean`): ZIP files and SQLite Archives built byte by byte, with CRC-32, Adler-32 and hand-written deflate; imports run as `createFolder`, `createFile` and `write` |

```sh
make spec            # build and check all proofs
make spec-axioms     # show the axioms the theorems use; fails if a proof uses `sorry`
make conformance     # regenerate the conformance tests
```

## How the model relates to the file format

The model describes what a container *means*, not its bytes. Sealing is
modelled by what it changes (sealed flags, MACs, which operations need the
key), not by ciphertexts: those depend on random nonces, and `crypto.json`
checks the implementations' cryptography instead. The stored bytes
themselves, with the same random source, are compared across the
implementations by `make conformance-cross`. IDs are natural
numbers here; the tests write ID `n` as the UUID whose last bytes hold `n`, and
`0` is the nil UUID, the root. Times are passed into every operation, so results
never depend on a clock.

Each operation returns either a new state or an error code. When several errors
apply, the first check in the order written in the model's files wins;
implementations must check in the same order. The header of `Tree.lean` states
the rule behind the order.

Integers that a file stores as SQLite's 64-bit `INTEGER` are natural numbers
or integers here. `change_count` is an `Int` that wraps from 2^63 − 1 to
−2^63 (`bumpChangeCount`), so a merge compares wrapped values as signed
numbers; operations never reach the wrap. `keep_copies` may be anything up to
2^63 − 1; a larger argument is the language's invalid argument, not modelled.

## Not modelled

These decisions of the review rounds concern bytes, files on disk, SQLite,
archives or cryptographic primitives. The model has nothing to say about them;
the README and each implementation's own tests define them.

| Decision | Subject | Why it is outside the model |
|---|---|---|
| D1, E5, F7, G2, G3 | Text that is not valid UTF-8 is `CORRUPT`; the dump shows U+FFFD | Model strings are always valid Unicode |
| D2 | A decrypted sealed name must be a valid name | Sealed names are plain names here; nothing is decrypted |
| D3 | Ed25519 verification as libsodium | A primitive: `crypto.json` (`ed25519_verify`) checks it |
| | CMS signatures: DER, the profile, ECDSA and RSA, X.509 parsing, RFC 3161 tokens | A `Cms` and its `Cert`s are the facts found in the bytes (does it decode, is it in the profile, do the signatures verify, names, keys, validity, key usage); `spec/fixtures/cms/manifest.json` gives them for each fixture, and the model fixes the order of the checks and what each outcome gives. The fixtures come from `scripts/cms-fixtures/main.go` and verify with OpenSSL |
| D4, E6 | Case collisions on folder export | Export is not modelled |
| D6 | Argon2id cost options | Library options, not file contents |
| D8, F6, G3 | Parsing `kdf_params` | Bytes and JSON of a stored row |
| D9 | No recursion that the file controls | How a walk is written; every walk here is bounded by the count of nodes or versions |
| D10, E2, E4, F1 | ZIP and SQLite Archive reading and writing, import check order | Archives are not modelled |
| E3, F2 | Export of a tree deeper than 255 levels is `CORRUPT` | Export is not modelled; `depthValid` holds after every step |
| F3 | `path_of` is `CORRUPT` after 255 names | Reads are not modelled; only a damaged file reaches it |
| G1 (roles, node property values, `kdf_params`) | Copied byte for byte by merge | Not in the model's state; signers and key labels are, and compare by code point, which is byte order |
| G4 | A tombstone whose `node_id` is not 16 bytes | Bytes of a stored row |
| G5, G6 | Archive paths in Dart, file times in Kotlin | Implementation fixes |

Damaged copies that operations cannot make, so that no conformance case can
hold them (`Vectors.mergeSelfCheck` checks the merge's answer instead):

- **The root.** `merge` fails with `CORRUPT` when, in either copy, the node
  with the root's ID is missing, has a tombstone, is not of type `root` or
  has a parent (`State.rootSound`), after `OTHER_CONTAINER` and before
  `WRONG_KEY` and `LOCKED`. So a node the tree fixes move to the root is at
  depth 1 and on no cycle, every pass of `fixCycles` and `fixDepth` moves
  another node, and their fuel is never reached.
- **A node other than the root without a parent.** `fixOrphans` moves it to
  the root; the schema's CHECK makes such a file fail `PRAGMA quick_check`.
- **Version parent chains with cycles** (D5). Every walk is bounded by the
  number of versions; a version on a cycle is never a branch tip, so pruning
  keeps it only as the head, as a signed version, or above another anchor.
- **Two rows of one key wrapping or one signature that differ.** The larger
  label wins, and for signatures the row whose payload matches, then the
  larger by payload, public key, signer and time, whichever copy it is in.

## Proof status: folder tree

| Invariant | Status |
|---|---|
| Node tombstones only grow (`tombstones_grow`) | Proven |
| No node carries the ID of a hard-deleted node (`reachable_noTombstonedNodes`) | Proven for every container |
| Node IDs are unique (`reachable_nodeIdsUnique`) | Proven for every container |
| A non-deletable node is never removed (`reachable_non_deletable_survives`) | Proven for every container |
| A soft delete only hides deletable nodes (`softDelete_needs_deletable_subtree`) | Proven |
| Exactly one root (`onlyRoot`) | Proven for every container (`reachable_tree_wellFormed`) |
| Every parent exists and is a folder or the root (`parentsValid`) | Proven for every container |
| No cycles (`acyclic`) | Proven for every container |
| Names unique per folder among nodes not soft-deleted (`namesUnique`) | Proven for every container |
| Names valid (`namesValid`) | Proven for every container |
| No node deeper than 255 levels | Checked after every generated step |
| Property and preview operations change neither nodes nor versions (`KeepsNodes`, a case of `outcome`) | Proven |
| Previews belong to existing nodes, one per node and size; sizes and media types valid | Checked after every generated step |
| Signing changes neither nodes nor versions; verifying changes nothing | Proven |
| CMS: a path never has more than 6 certificates (`pathTo_length`); a SignedData over 64 KiB is `CORRUPT` whatever else holds (`cmsStatus_too_large`); Ed25519 never gives `CORRUPT` or `UNSUPPORTED_VERSION` (`verifyStatus_ed25519`) | Proven |
| An Ed25519 signature has a public key, a CMS signature none | Checked after every generated step |
| Signature IDs unique and unlike node and version IDs; a version's signature belongs to an existing version and matches its payload | Checked after every generated step |
| Key operations change neither nodes nor versions (`KeepsNodes`) | Proven |
| `copy` only adds nodes, with fresh IDs that were never hard-deleted, and only adds versions (`copy_ok`, outcome `adds`) | Proven |
| `seal` keeps every node's ID and every version's description (`sealNode_ok`, outcome `maps`); `rekey` changes neither nodes nor versions' descriptions (`rekey_ok`) | Proven |
| `seal` and `rekey` keep every version's plain content (`sealNode_keeps_plain`, `rekey_keeps_plain`) | Proven, assuming no hash collision: every version's blob exists before, blob hashes are unique after, and for `seal` no blob already carries the MAC of another blob's content |
| Key IDs unique and unlike other IDs; passwords and labels valid; a data key of 32 bytes whenever there are keys; nothing sealed and never unlocked without a key; the root's name never sealed; a version is sealed exactly when its blob is; a file with sealed content has only sealed previews (`encryptionValid`) | Checked after every generated step |
| `emptyTrash` removes only deletable nodes (`emptyTrash_ok`, so `reachable_non_deletable_survives` covers it) | Proven |
| App property keys unique; keys and values within their limits | Checked after every generated step |

## Proof status: content and versions

| Invariant | Status |
|---|---|
| A version never disappears without a tombstone, and its description (file, version string, media type, comment, author, time) never changes: only its parent (pruning), `deletedAt`, and the blob when it is sealed (`versions_kept`) | Proven |
| `write`, `set_head`, `revert`, `soft_delete_version`, `restore_version` and `set_keep_copies` fail on a read-only file (`content_frozen`) | Proven |
| `create_file_with_content` is `create_file`, then `write`: it succeeds exactly when both do, fails with the first one's error (`createFileWithContent_ok_iff`, `_error_iff`, `_plain`), adds just the new file, whose head is the new version (`createFileWithContent_ok`, `_head`) | Proven |
| Node and version IDs unique across both (`idsUnique`); no tombstoned version (`noTombstonedVersions`) | Proven for every container (`reachable_versions_wellFormed`) |
| Versions belong to files | Proven for every container |
| Parents are versions of the same file | Checked after every generated step |
| Version strings unique per file, also against the strings of hard-deleted versions; digits and dots only, at most 255 bytes, and descending from their parent's | Checked after every generated step |
| Heads point to a version of their own file that is not in the trash; files with versions have a head (`headsValid`) | Proven for every container |
| Blobs unique; split into chunks of exactly `chunk_size` | Checked after every generated step |
| A version's media type is valid and its blob exists | Checked after every generated step |
| Comments and authors are non-empty and within their limits | Checked after every generated step |
| Folders and the root are always writable and keep `keep_copies = 0` | Checked after every generated step |
| `chunk_size` is 1 byte to 64 MiB (`reachable_validChunkSize`) | Proven for every container |

`merge` is not an operation of one container, so the theorems about
operations do not cover it: a hard delete in one copy removes a node the other
made non-deletable. The generator checks every merge instead: the result is
`wellFormed`, the same in both directions, and merging it again with either
copy or with itself changes nothing and reports no conflict (`Merge.isNew`:
a merge reports only what it changed in the copy merged into). Cases with
three copies merge them in between, so the result of one merge meets the
others again. The check found that renumbering could
give a version string longer than 255 bytes; such a version now gets a
shorter string by a fallback rule (`Merge.renumber`, conflict `too_long`).

"Proven for every container" means: the new container has the property, and
every operation keeps it (`Reachable` in `Proofs.lean`). "Checked" means
`State.wellFormed` holds after each generated step; `make conformance` prints
the counts.

`Reachable` starts from a new container whose chunk size is valid; no
operation changes it (`op_chunkSize`, `reachable_validChunkSize`). Operations
create folders and files only (`NewKind`), so there is never a second root.
No cycles is proven with a rank that falls from each node to its parent;
`move` keeps one by lifting the moved subtree above its new parent.
