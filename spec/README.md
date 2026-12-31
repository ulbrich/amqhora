# Amqhora specification in Lean 4

The executable model of every Amqhora operation, proofs of its invariants, and
the generator of the conformance tests. It depends on nothing but Lean's core
library. License: CC0 1.0.

The model exists so that seven implementations in seven languages cannot
read the specification seven ways. It runs: every operation is a function
from a state to a new state or an error code. It is proven: no sequence of
operations breaks an invariant. And it writes the tests that every
implementation must pass, so what is proven here is also checked there.

**Where to start reading:** `Basic.lean` (the state and the error codes),
`Check.lean` (how an operation is a list of named checks and an effect),
`Tree.lean` (the simplest operations in that form, and the rule behind
their check order), `Ops.lean` (all operations as one type), then
`Vectors/Harness.lean` and `Vectors/Tree.lean` (how scenarios become
tests). The proofs can wait until you change an operation; the build tells
you which ones need a new case. Lean without Mathlib is plain functional
programming with `simp`, `cases` and `omega`; no prior Lean is needed to
read the operations.

| File | Content |
|---|---|
| `Amqhora/Basic.lean` | Types: IDs, nodes, error codes, limits, valid names and version strings |
| `Amqhora/Sha256.lean` | SHA-256, so the model fixes the content hash exactly |
| `Amqhora/Hmac.lean` | HMAC-SHA-256 and HKDF-SHA-256: the derived keys, name MACs and content MACs of field encryption |
| `Amqhora/Tree.lean` | The folder-tree operations, with their checks in the order that decides which error is reported |
| `Amqhora/Content.lean` | Content and versions: `write`, `createFileWithContent`, `setHead`, `revert`, version strings, chunks, pruning; app properties |
| `Amqhora/Trash.lean` | The trash of versions, `setKeepCopies`, `emptyTrash`, `gcBlobs` |
| `Amqhora/Previews.lean` | Previews: `setPreview`, `useAsContainerPreview`, `removePreviews`, `previewFor` |
| `Amqhora/Signatures.lean` | RFC 8785 canonical JSON (total functions, so proofs can reason about it), the signed payloads, `signVersion`, `signContainer`, `verify` (a row of the reserved scheme `cms`, which the tests store with SQL, gives `UNSUPPORTED_VERSION`) |
| `Amqhora/Encryption.lean` | Field encryption: `addKey`, `unlock`, `lock`, `removeKey`, `createSealed`, `sealNode`, `rekey`; the key checks of the other operations are in their own files, and how `write` and `revert` seal a new version (`Sealing`, sticky by default) is in `Content.lean` |
| `Amqhora/Values.lean` | Sealed values in extension tables: `sealValue` (which also stores the value at its place) and the read `openValue` |
| `Amqhora/Copy.lean` | `copy`: a file or a folder with new IDs, version "1" of each file, its check order |
| `Amqhora/Metadata.lean` | Node properties, the register of extension tables, and search as a read with a simple reference matcher (SPECIFICATION 2.8, 2.14) |
| `Amqhora/Reads.lean` | The reads: `children`, `isInTrash`, `pathOf`, `nodeAt` (with `pathNames`, a path split at `/`), `versionList`, `getPreview`, `signatureList`; no `Op`, as a read changes nothing. The generator writes what they return for every final state (`readsJson` in `Vectors/Harness.lean`) |
| `Amqhora/Merge.lean` | `merge`: one copy of a container merged into another, with the conflicts it fixed there; not an `Op` |
| `Amqhora/CheckAttr.lean`, `Amqhora/Check.lean` | `Check` (name, error, whether it fails), `runChecks`, the `@[checks]` and `@[effects]` simp sets, the `op_cases` tactic, `runChecks_error_iff` |
| `Amqhora/Ops.lean` | `Op`: every operation as one value, `Op.apply`, `Op.checks` (each operation's checks as data; the test names are in `Vectors/Json.lean`), `Op.name` and `Op.names` (complete by `Op.mem_names`, without repeats by `Op.names_nodup`) |
| `Amqhora/Frame.lean` | `Part`, `Op.touches` (the parts of the state an operation may change) and the frame lemma `Op.frame`: everything else stays equal; `Frame.eq`: a frame of no parts is equality, so a new field of `State` must be a `Part` |
| `Amqhora/Invariants.lean` | `State.wellFormed`: every invariant as a computable check |
| `Amqhora/Proofs.lean` | `Reachable`, `outcome` (what each operation does to nodes and versions), theorems that hold for every state and every operation |
| `Amqhora/ProofsTree.lean` | `TreeInv`: every operation keeps the folder tree valid (`op_treeInv`, `reachable_tree_wellFormed`) |
| `Amqhora/ProofsContent.lean` | `sealNode` and `rekey` keep every version's plain content |
| `Amqhora/ProofsVersions.lean` | `VersionInv`: every operation keeps IDs, versions' files and heads valid (`op_versionInv`, `reachable_versions_wellFormed`); the chunk size never changes |
| `Amqhora/ProofsParents.lean` | `ShapeInv`: every operation keeps version parents in their own file, ranked below their children, and media types, comments and authors valid (`op_shapeInv`); `FlagsInv`: folders stay writable with `keep_copies = 0` (`op_flagsInv`); both for every container (`reachable_parents_wellFormed`) |
| `Amqhora/ProofsBlobs.lean` | `BlobInv`: every operation keeps every version's blob and the chunks of every blob (`op_blobInv`, `reachable_blobs_wellFormed`) |
| `Amqhora/ProofsDepth.lean` | `DepthInv`: no node deeper than 255 levels; `move`, `moveAs` and `copy` shift a whole subtree by the same amount (`op_depthInv`, `reachable_depthValid`) |
| `Amqhora/ProofsPreviews.lean` | `PreviewInv`: previews of existing nodes, one per node and size, valid sizes and media types (`op_previewInv`, `reachable_previewsValid`) |
| `Amqhora/ProofsSignatures.lean` | `SigInv`: signature IDs, signers, public keys and signed versions (`op_sigInv`, `reachable_signatures`) |
| `Amqhora/ProofsEncryption.lean` | `EncInv`: key records, nothing sealed or unlocked without a key, the root's name, sealed previews (`op_encInv`, `reachable_encryption`); `DataKeyInv`: a 32-byte data key once there is a key (`op_dataKeyInv`, `reachable_dataKey`) |
| `Amqhora/ProofsValues.lean` | `ValueInv`: every operation keeps the sealed values valid (`op_valueInv`); a new data key keeps every value's place and plain text (`rekey_keeps_values`) |
| `Amqhora/ProofsMetadata.lean` | `PropInv`, `ExtInv`: app properties and the register of extension tables, each key or name once and within its limits (`op_propInv`, `op_extInv`) |
| `Amqhora/ProofsVersionStrings.lean` | `VStrInv`: version strings unique per file; a new version's string is never used (`nextVersion_fresh`, with the pigeonhole behind its `getD`), `op_vstrInv`, `reachable_versionStrings_unique` |
| `Amqhora/ProofsVersionForm.lean` | `VFormInv`: version strings valid, at most 255 bytes, an odd number of parts, descending from their parent's (`op_vformInv`); `splitOn_dot` (the model's `String.splitOn "."`, which works on byte positions, is `List.splitOn` on the characters), `toNat!_toString`, `descL_trans` |
| `Amqhora/ProofsBuried.lean` | `BuriedInv`: no node carries the ID of a hard-deleted version, no signature or key that of anything hard-deleted (`op_buriedInv`) |
| `Amqhora/ProofsAll.lean` | `AllInv`: every invariant at once, one induction for all (`reachable_allInv`), and the `reachable_…` corollaries for `State.wellFormed` |
| `Amqhora/ProofsChecks.lean` | The checks the generator says never fail, and the pairs it says never both fail, proven under `AllInv` by check name: `version_content_passes`, `container_encrypted_passes` (`Op.keyOnlyForSealed`, which the generator reads), `create_nameFree_depth_passes` (`nameDepthChecks`), `newId_unused_buried_passes` (`idUsed_not_buried`), `createFileWithContent_newId_passes`, `createFileWithContent_write_passes`, `nodeChecks_exists_passes`, `folderChecks_exists_passes`, `fileCheck_exists_passes`, `softDelete_root_passes`; `PairKind` (a helper with its arguments), `PairKind.checks` (its checks, computed from them), `PairKind.never_both` (they never both fail, by the theorems above); `Op.pairs` (which of these helpers each operation's checks contain, which the generator reads) and `Op.pairs_infix`, `readContent.pairs_infix` (their computed checks are neighbours in the operation's checks) |
| `Amqhora/ProofsReads.lean` | The reads against the state: `children` are exactly the live children, without repeats (`children_mem`, `children_nodup`); `versionList` and `signatureList` hold each row once, oldest first (`versionList_spec`, `signatureList_spec`); `nodeAt` finds every node outside the trash at its `pathOf` (`nodeAt_pathOf`) |
| `Amqhora/ProofsJson.lean` | The signed text names one value: `JValue.render_inj` (two payloads with the same RFC 8785 text are equal once their objects' fields are sorted), from `jcsChars_inj` (a string's escaped text) and `toDigits_inj` (a number's digits) |
| `Amqhora/ProofsMerge.lean` | What a merge's result does not depend on, for any two states: `merge_refuses_symm` (both orders refuse alike), `unionBy_comm` (joining the rows of both copies), `laterString_comm`, `larger_comm`, `cmpStr_eq` |
| `CheckAxioms.lean` | `make spec-axioms`: walks every constant of the package and fails if one rests on an axiom beyond `propext`, `Classical.choice` and `Quot.sound` (`sorry`, `native_decide`) |
| `Vectors.lean` | `main`: checks SHA-256 and HMAC against their vectors and runs `mergeSelfCheck`, then runs every slice, checking `wellFormed` after every generated step; writes `conformance/*.json` and the check-order table of SPECIFICATION 3.3 only when all of it passes |
| `Vectors/Json.lean` | UUIDs, `stateJson`, `opJson` (the JSON name and fields of every operation), `State.maxId` |
| `Vectors/Harness.lean` | `Run.step`, cases, `Slice` and `Slice.run` (one slice, written only after the check order passes), `Step` (an operation or a read: byte range, search, raw SQL), and the coverage of the check order (`neverFails`, `unreachable`, `writeOnNewFile`, `noSliceCode`, `moveAsTwin`) |
| `Vectors/Random.lean` | The pseudo-random generator, `weighted` (choose by weight out of 1000), random cases |
| `Vectors/Crypto.lean` | Vectors of the primitives (`crypto.json`); checks `Hmac.lean` against RFC 4231 |
| `Vectors/Tree.lean`, `Content`, `History`, `Previews`, `Signatures`, `Encryption`, `Copy`, `Metadata`, `Values`, `Merge` | One slice each, written to the JSON file of the same name in lower case (`tree.json`, …): hand-written scenarios, random steps, the slice's error codes (`treeCodes`, …). Each file imports the one before |
| `Vectors/Ranges.lean` | Byte ranges and writes in pieces (`read_range`, `pieces`), part of the content slice (`content.json`) |
| `Vectors/Merge.lean` | Besides the merge slice: `mergeSelfCheck`, which checks the merge's answer on damaged copies that no case can hold (below) |
| `ExchangeVectors.lean` | Writes `conformance/exchange.json` (called by `Vectors.lean`): ZIP files and SQLite Archives built byte by byte, with CRC-32, Adler-32 and hand-written deflate; imports run as `createFolder`, `createFile` and `write`, or, with `update_existing`, `write` alone of a file whose name is taken |
| `OpenVectors.lean` | Writes `conformance/open.json` (called by `Vectors.lean`): containers made by ordinary steps, damaged with SQL or in their bytes, and the result of opening them. The results of `open` are written by hand from SPECIFICATION 5 (R8–R10, R12), not computed; the model gives the steps around them and the final dump |
| `WriteGuardVectors.lean` | Writes `conformance/write_guard.json` (called by `Vectors.lean`): the statements of a write's callback, each with whether it runs or is refused, and the app's rows afterwards. Written by hand from SPECIFICATION 5.6, not computed; it checks only that names and statements do not repeat and that every outcome is `ok` or `INVALID_ARGUMENT` |

`Amqhora.lean` imports every module of the model, and `lake build` builds
only what it imports, so a new file under `Amqhora/` goes there too.
`lakefile.toml` defines the libraries and the `vectors` executable, and
makes every warning an error, so a `sorry` fails the build;
`lean-toolchain` pins the Lean version, which `elan` installs.

```sh
make spec               # build the model and check all proofs (lake build)
make spec-axioms        # fail if any theorem or definition rests on `sorry`, `native_decide` or an axiom of its own
make conformance        # regenerate conformance/*.json and the check-order table of SPECIFICATION 3.3
make conformance-check  # fail if either differs from what the model generates (part of make check)
```

`make conformance` runs `lake exe vectors ../conformance --spec
../SPECIFICATION.md` in this folder and prints the cases and steps of each
slice and how often each error code occurs.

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

## Checks, frames and invariants

Every operation is written as `runChecks (X.checks …) fun _ => effect`: a list
of `Check`s, then the effect. A check has a stable name (`id.exists`,
`name.free`, `container.unlocked`, `version_id.not_head`, …: the subject, a dot, what must
hold), the error it reports, and whether it fails. The first failing check
wins (`runChecks_error_iff`, `Op.apply_error_iff`). The names are what the
generated table in SPECIFICATION 3.3 shows.

The generator records which checks every step ran, which check was the
first to fail in each failing step, and, for each pair of neighbouring
checks, whether a step failed both. Every check must be the first failing
check of some step, unless no container fails it (`neverFails`) or it runs
on a file just created (`writeOnNewFile`). A pair is either covered, has the
same code twice, is unreachable, or not covered. `neverFails` and
`unreachable` in `Vectors/Harness.lean` give each unreachable pair its reason.
`writeOnNewFile` only tells which checks run on the file just created; its
reason is the one `unreachable` gives. A pair of a helper is unreachable by
its position, not by its names: the generator takes the positions of the
proven helpers from `Op.pairs`, and computes each helper's checks from its
tag (`PairKind.checks`). Two exemptions go by name instead, each backed by a
theorem: the `write` checks of `create_file_with_content` on the file just
created (`writeOnNewFile`, `createFileWithContent_write_passes`), and
`id.not_root`, then `id.not_soft_deleted` of `soft_delete`
(`softDelete_root_passes`).

`make conformance` fails, and writes no file, when:

- a check is never the first failing check of a step, or a pair of
  neighbouring checks is not covered;
- a step covers a pair said to be unreachable, or fails a check of
  `neverFails`;
- a `write` check of `create_file_with_content` fails when its create
  checks pass (`createFileWithContent_write_passes` proves that none does);
- an operation's checks differ between two steps;
- a slice lists a code that no step produces, or an `Error` case is in no
  slice's codes (`Error.all`, whose completeness `Error.mem_all` proves;
  `noSliceCode` would name an exception with its reason);
- no step runs some `Op` constructor (`Op.names`, whose completeness
  `Op.mem_names` proves);
- `wellFormed` fails after a step.

The table of 3.3 has a row per test
name: `createSealed` shares `create_folder` and `create_file` with the
plain constructors, so one run of `createSealed`, of either kind, counts
for it.

`ProofsChecks.lean` proves the claims of `neverFails` (except `merge`'s,
about damaged files, which is checked only) and of `unreachable`; the
theorems about a named check also prove that the check exists. The proofs
cover the containers that operations make from a new one (`Reachable`,
`AllInv`). Merge cases also run operations on a merged copy, and on copy B
of another container; `merge` is not an `Op`, so no proof covers those
states. There the generator only checks: `wellFormed` after every step, and
no step failing a check of `neverFails` or both checks of an unreachable
pair.

`Op.touches` lists the parts of the state an operation may change, and
`Op.frame` proves that all others stay equal; `Frame.eq` names every field of
`State`, so a new field breaks the build until it has a `Part`. A proof that an operation keeps
an invariant handles the operations that touch its parts and closes all
others with the frame. `AllInv` (`ProofsAll.lean`) bundles every invariant;
`AllInv.step` keeps them all, and one induction gives them for every
container.

To add an operation: its `checks` and effect, an `Op` case with `Op.apply`,
`Op.checks` and `Op.touches` (the frame proof then needs it in its `simp only`
list), a case in `outcome`, and a case in each `op_…Inv` whose parts it
touches; its `Op.name` and its entry in `Op.names`, its case in
`Op.keyOnlyForSealed`, and in `Op.pairs` the proven helpers its checks
contain. A new error code is an `Error` case with its `code` in
`Basic.lean`, and goes into `Error.all` (`Vectors/Harness.lean`). The generator then needs `opJson`, a step
that runs it, scenarios for every check pair, and the slice's codes. The
build and the generator name what is missing; CLAUDE.md ("Changing
behaviour: spec first") has the whole checklist, the seven libraries
included.

Integers that a file stores as SQLite's 64-bit `INTEGER` are natural numbers
or integers here. `change_count` is an `Int` that wraps from 2^63 − 1 to
−2^63 (`bumpChangeCount`), so a merge compares wrapped values as signed
numbers; operations never reach the wrap. `keep_copies` may be anything up to
2^63 − 1; a larger argument is the language's invalid argument, not modelled.

## Not modelled

These decisions concern bytes, files on disk, SQLite, archives or
cryptographic primitives. The model has nothing to say about them;
SPECIFICATION.md and each implementation's own tests define them. Code
comments and tests cite them by their IDs (`decision D1`), so this table is
where to look one up.

| Decision | Subject | Why it is outside the model |
|---|---|---|
| D1, E5, F7, G2, G3 | Text that is not valid UTF-8 is `CORRUPT`; the dump shows U+FFFD | Model strings are always valid Unicode |
| D2 | A decrypted sealed name must be a valid name | Sealed names are plain names here; nothing is decrypted |
| D3 | Ed25519 verification as libsodium | A primitive: `crypto.json` (`ed25519_verify`) checks it |
| D4, E6 | Case collisions on folder export | Export is not modelled |
| D6 | Argon2id cost options | Library options, not file contents |
| D7, E1 | `change_count` past 2^63 − 1 wraps to −2^63, also in SQL, instead of failing with SQLite's integer overflow | The model wraps too (`bumpChangeCount`), but no sequence of operations gets that far; only a crafted file does, which each library's unit tests use |
| D8, F6, G3 | Parsing `kdf_params` | Bytes and JSON of a stored row |
| D9 | No recursion that the file controls | How a walk is written; every walk here is bounded by the count of nodes or versions |
| R8–R10, R12 | What `open` accepts: `application_id`, `user_version`, the schema, `PRAGMA quick_check`, `meta`, `min_reader_version`, and the order of these checks | The model has no file, schema or `meta`. `conformance/open.json` holds cases whose expected results `OpenVectors.lean` takes from SPECIFICATION.md's rules, not from the model; it checks only that every code of opening and every rule has a case and that no case repeats another |
| D10, E2, E4, F1 | ZIP and SQLite Archive reading and writing, import check order | Archives are not modelled |
| E3, F2 | Export of a tree deeper than 255 levels is `CORRUPT` | Export is not modelled; `depthValid` holds after every step |
| F3 | `path_of` is `CORRUPT` after 255 names | The model's states are never deeper than 255 levels (`depthValid`); only a damaged file reaches it |
| F4 | Merging a copy whose tree is a long chain of folders takes time that grows about with the square of the chain, not faster | Running time is not modelled; the libraries' unit tests merge chains of thousands of folders |
| G1 (roles, `kdf_params`, node property values that are not text) | Copied byte for byte by merge | Not in the model's state (node properties are, as text); signers and key labels are, and compare by code point, which is byte order |
| Places that `seal_value` refuses as an invalid argument, and what a rekey skips (SPECIFICATION 2.11, "Values in extension tables") | Which tables, columns and keys can hold a sealed value; the bytes of the row in the associated data | The model has no app tables: it stores a value at its place directly. Each library's unit tests cover the places and the bytes, `make conformance-cross` compares the ciphertexts |
| Search ranking, snippets, FTS5 query syntax beyond plain words, content that is not UTF-8 or over 16 MiB | SQLite's FTS5 | The model's reference matcher covers plain ASCII words; Go's unit tests cover the rest |
| G4 | A tombstone whose `node_id` is not 16 bytes | Bytes of a stored row |
| G5, G6 | Archive paths in Dart, file times in Kotlin | Details of one implementation |
| App rows in a version's transaction (SPECIFICATION 5.6, "Rows that belong to a new version") | The callback of `write` and `create_file` (their `transaction` option), and the line its statements are held to | It runs the app's own SQL, which the model has no tables for. `conformance/write_guard.json` holds statements whose outcome `WriteGuardVectors.lean` takes from SPECIFICATION.md's rules, not from the model; every library runs it |
| Group commit | Concurrent writes sharing one commit, each in a savepoint; a failure, a rollback by SQLite or a cancelled call fails only what it must | Concurrency: the model runs operations one at a time on one connection, and each grouped write has the outcome it would have alone. Each library's unit tests cover it |
| Stale key after `unlock` (SPECIFICATION 2.11) | An unlocked connection whose key's `key_id` is no longer in `encryption_keys` forgets the key and fails with `LOCKED` | The model has one connection per container: `unlocked` is that connection's state, and only its own `rekey` changes `keyId`, which keeps it unlocked. No step can make a key stale: the `sql` steps only change the search index table, insert signatures of scheme `cms` (which the model cannot compute) and, in the exchange tests, overwrite blob sizes; none touches `encryption_keys`, and merge copies are separate containers. The implementations' own tests cover it |

Damaged copies that operations cannot make, so that no conformance case can
hold them (`mergeSelfCheck` in `Vectors/Merge.lean` checks the merge's answer instead):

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

## Proof status

No proof uses `sorry` or an axiom of its own. `lake build` fails on a
`sorry`, since every warning is an error, and `make spec-axioms`
(`CheckAxioms.lean`) checks every theorem and definition of the package,
not a list of them. "Proven for every
container" means: the new container has the property, and every operation
keeps it (`Reachable` in `Proofs.lean`, `reachable_allInv`). "Proven" alone
is a theorem about a single step, from any state. "Checked" means
`State.wellFormed` holds after each generated step; `make conformance` prints
the counts.

### The tree, metadata, previews, signatures and keys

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
| No node deeper than 255 levels | Proven for every container (`reachable_depthValid`) |
| Property, node property, extension register and preview operations change neither nodes nor versions (`KeepsNodes.of_frame`, a case of `outcome`) | Proven |
| Previews belong to existing nodes, one per node and size; sizes and media types valid | Proven for every container (`reachable_previewsValid`) |
| Signing changes neither nodes nor versions; verifying changes nothing | Proven |
| Signature IDs unique and unlike node and version IDs; signers non-empty and within their limit; an Ed25519 signature has a public key, one of scheme `cms` none (the type `PublicKey` holds 64 hex digits); a version's signature belongs to an existing version | Proven for every container (`reachable_signatures`) |
| A version's signature matches the version's payload | Checked after every generated step. After `rekey` it rests on keyed MACs not colliding with other hashes |
| Key operations change neither nodes nor versions (`KeepsNodes`) | Proven |
| `copy` only adds nodes, with fresh IDs that were never hard-deleted, and only adds versions (`copy_ok`, outcome `adds`) | Proven |
| `seal` keeps every node's ID and every version's description (`sealNode_ok`, outcome `maps`); `rekey` changes neither nodes nor versions' descriptions (`rekey_ok`) | Proven |
| `seal` and `rekey` keep every version's plain content (`sealNode_keeps_plain`, `rekey_keeps_plain`) | Proven, assuming no hash collision: every version's blob exists before, blob hashes are unique after, and for `seal` no blob already carries the MAC of another blob's content |
| Key IDs unique and unlike node, version and signature IDs; passwords and labels valid; nothing sealed and never unlocked without a key; the root's name never sealed; a file with sealed content has only sealed previews | Proven for every container (`reachable_encryption`) |
| A data key of 32 bytes whenever there are keys (the type `DataKey` holds 32 bytes) | Proven for every container (`reachable_dataKey`) |
| A version is sealed exactly when its blob is | Checked after every generated step. It rests on keyed MACs and content hashes never colliding |
| `emptyTrash` removes only deletable nodes (`emptyTrash_ok`, so `reachable_non_deletable_survives` covers it) | Proven |
| `moveAs` keeps every invariant `move` and `rename` keep (`moveAs_ok`, `moveAs_tree`, `moveAs_depthInv`, and its case in every `op_…Inv`) | Proven for every container |
| A `moveAs` that stays in its folder is `rename`; one that keeps a plain name is `move` (`moveAsTwin` in `Vectors/Harness.lean`) | Checked for every generated `moveAs` step |
| App property keys unique; keys and values within their limits (`propertiesValid`) | Proven for every container (`reachable_propertiesValid`) |
| The register of extension tables has unique, valid names, purposes and owners (`extensionsValid`) | Proven for every container (`reachable_extensionsValid`) |
| Node properties belong to existing nodes, one per node and key, within their limits (`nodePropsValid`) | Checked after every generated step. A proof needs that every operation but `purge` and `emptyTrash` keeps every node ID, and that `copy` gives its copies distinct fresh IDs |
| No ID is both in use (node, version, signature, key) and hard-deleted (`BuriedInv`, `idUsed_not_buried`) | Proven for every container |
| The checks the generator says never fail: `version_id.content`, `container.encrypted` of the operations that need the key only for sealed data (`Op.keyOnlyForSealed`); the pairs it says never both fail: `name.free` with `depth.limit` of creating a node, `unused` with `not_hard_deleted` of a new ID, `exists` with the check about what it found, `not_root` with `not_soft_deleted` of `soft_delete` | Proven for every container (`ProofsChecks.lean`), by check name, with each named check's existence; that a pair's checks are the proven helper's, by `PairKind.checks`, `PairKind.never_both` and `Op.pairs_infix`; that the `write` checks of `create_file_with_content` about the new file pass once creating it passes, by `createFileWithContent_write_passes`. On merged copies checked only: the generator fails if a step fails one or both |

### Content and versions

| Invariant | Status |
|---|---|
| A version never disappears without a tombstone, and its description (file, version string, media type, comment, author, time) never changes: only its parent (pruning), `deletedAt`, and the blob when it is sealed (`versions_kept`) | Proven |
| `write`, `set_head`, `revert`, `soft_delete_version`, `restore_version` and `set_keep_copies` fail on a read-only file (`content_frozen`) | Proven |
| `create_file_with_content` is `create_file`, then `write`: it succeeds exactly when both do, fails with the first one's error (`createFileWithContent_ok_iff`, `_error_iff`, `_plain`), adds just the new file, whose head is the new version (`createFileWithContent_ok`, `_head`) | Proven |
| Node and version IDs unique across both (`idsUnique`); no tombstoned version (`noTombstonedVersions`) | Proven for every container (`reachable_versions_wellFormed`) |
| Versions belong to files | Proven for every container |
| Parents are versions of the same file; a rank falls from each version to its parent, so parent chains have no cycles and pruning's walk (`survivingParent`) always reaches the nearest ancestor that stays (`survivingParent_spec`) | Proven for every container (`reachable_parents_wellFormed`) |
| Version strings unique per file, also against the strings of hard-deleted versions | Proven for every container (`reachable_versionStrings_unique`) |
| Version strings of digits and dots only, at most 255 bytes, an odd number of parts, and descending from their parent's; `descendsFrom` is transitive, so a version still descends from the ancestor pruning makes its parent (`survivingParent_desc`) | Proven for every container (`reachable_versionStrings_wellFormed`) |
| Heads point to a version of their own file that is not in the trash; files with versions have a head (`headsValid`) | Proven for every container |
| Blobs split into chunks of exactly `chunk_size` | Proven for every container (`reachable_blobs_wellFormed`) |
| Blob hashes unique | Checked after every generated step. After `seal` and `rekey` it rests on keyed MACs of different content being different, which no proof here can show |
| A version's blob exists | Proven for every container (`reachable_blobs_wellFormed`) |
| A version's media type is valid | Proven for every container (`reachable_parents_wellFormed`) |
| Comments and authors are non-empty and within their limits | Proven for every container (`reachable_parents_wellFormed`) |
| Folders and the root are always writable and keep `keep_copies = 0` | Proven for every container (`reachable_parents_wellFormed`) |
| `chunk_size` is 1 byte to 64 MiB (`reachable_validChunkSize`) | Proven for every container |

### Reads and the signed text

| Property | Status |
|---|---|
| `children` lists exactly the live children of a folder, each once (`children_mem`, `children_nodup`) | Proven for every container |
| `versionList` and `signatureList` hold every row of their file or node once, oldest first, ties by ID (`versionList_spec`, `signatureList_spec`) | Proven for every container |
| `nodeAt` of `pathOf` gives back the node, for every node outside the trash (`nodeAt_pathOf`) | Proven for every container |
| Two payloads with the same RFC 8785 text are the same value once their objects' fields are sorted (`JValue.render_inj`) | Proven |
| What each read returns for a final state | Checked: every runner compares it (`reads` in the conformance files) |

`merge` is not an operation of one container, so the theorems about
operations do not cover it: a hard delete in one copy removes a node the other
made non-deletable. Proven for any two states (`ProofsMerge.lean`): the
checks refuse both orders alike with the same code, joining the rows of both
copies gives the same list in both orders, and the choices by version string
and by value do not depend on the order. That the whole result is the same in
both orders also needs the fix-ups of steps 4 to 7 proven order-free, and
rests on the copies sharing their history (two rows of one key wrapping
agree on all but their label only because operations made them so). The
generator checks every merge instead: the result is
`wellFormed`, the same in both directions, and merging it again with either
copy or with itself changes nothing and reports no conflict (`Merge.isNew`:
a merge reports only what it changed in the copy merged into). Cases with
three copies merge them in between, so the result of one merge meets the
others again. Renumbering can give a version string longer than 255 bytes;
such a version gets a shorter string by a fallback rule (`Merge.renumber`,
conflict `too_long`).

`Reachable` starts from a new container whose chunk size is valid; no
operation changes it (`op_chunkSize`, `reachable_validChunkSize`). Operations
create folders and files only (`NewKind`), so there is never a second root.
No cycles is proven with a rank that falls from each node to its parent;
`move` and `moveAs` keep one by lifting the moved subtree above its new parent.
