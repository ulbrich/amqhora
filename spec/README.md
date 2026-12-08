# Amqhora specification in Lean 4

The executable model of every Amqhora operation, proofs of its invariants, and
the generator of the conformance tests. It depends on nothing but Lean's core
library. License: CC0 1.0.

| File | Content |
|---|---|
| `Amqhora/Basic.lean` | Types: IDs, nodes, error codes, limits, valid names and version strings |
| `Amqhora/Sha256.lean` | SHA-256, so the model fixes the content hash exactly |
| `Amqhora/Tree.lean` | The folder-tree operations, with their checks in the order that decides which error is reported |
| `Amqhora/Content.lean` | Content and versions: `write`, `setHead`, `revert`, version strings, chunks; app properties |
| `Amqhora/Ops.lean` | `Op`: every operation as one value, and `Op.apply` (the test names are in `Vectors.opJson`) |
| `Amqhora/Invariants.lean` | `State.wellFormed`: every invariant as a computable check |
| `Amqhora/Proofs.lean` | Theorems that hold for every state and every operation |
| `Vectors.lean` | Writes `conformance/*.json` and checks `wellFormed` after every generated step |

```sh
make spec            # build and check all proofs
make spec-axioms     # show the axioms the theorems use; fails if a proof uses `sorry`
make conformance     # regenerate the conformance tests
```

## How the model relates to the file format

The model describes what a container *means*, not its bytes. IDs are natural
numbers here; the tests write ID `n` as the UUID whose last bytes hold `n`, and
`0` is the nil UUID, the root. Times are passed into every operation, so results
never depend on a clock.

Each operation returns either a new state or an error code. When several errors
apply, the first check in the order written in `Tree.lean` and `Content.lean`
wins; implementations must check in the same order. The header of `Tree.lean`
states the rule behind the order.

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
| Property operations change nothing but the properties (`KeepsContent`, a case of `outcome`) | Proven |
| App property keys unique; keys and values within their limits | Checked after every generated step |

## Proof status: content and versions

| Invariant | Status |
|---|---|
| A version never disappears without a tombstone (`versions_kept`); with unique IDs (checked) this makes versions immutable | Proven |
| `write`, `set_head` and `revert` fail on a read-only file (`content_frozen`) | Proven |
| Node and version IDs unique across both; no tombstoned version | Checked after every generated step |
| Versions belong to files; parents are versions of the same file | Checked after every generated step |
| Version strings unique per file, digits and dots only, at most 255 bytes, and following from their parent's | Checked after every generated step |
| Heads point to a version of their own file | Checked after every generated step |
| Blobs unique; split into chunks of exactly `chunk_size` | Checked after every generated step |
| Files with versions have a head; a version's media type is valid and its blob exists | Checked after every generated step |
| Comments and authors are non-empty and within their limits; versions are never soft-deleted yet | Checked after every generated step |
| Folders and the root are always writable; `chunk_size` is 1 byte to 64 MiB | Checked after every generated step |

"Proven for every container" means: the new container has the property, and
every operation keeps it (`Reachable` in `Proofs.lean`). "Checked" means
`State.wellFormed` holds after each generated step; `make conformance` prints
the counts. Proving these for all states is the next step for the tree; the
cycle proof for `move` is the hardest of them.
