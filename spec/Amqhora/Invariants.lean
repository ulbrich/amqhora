/-
Amqhora specification: invariants of the tree, its content and versions.

`State.wellFormed` checks every invariant and is computable: the test
generator runs it after every generated step. `Proofs.lean` proves some of
them for every container; the ones still checked only by the generator are
listed in `spec/README.md`.
-/
import Amqhora.Ops

namespace Amqhora

namespace State

/-- Exactly one root, with the root ID, no parent, no name, no head, never
soft-deleted. -/
def onlyRoot (s : State) : Bool :=
  (s.nodes.filter (·.kind == .root)).map (·.id) == [rootId] &&
    (s.find? rootId).any fun r =>
      r.parent.isNone && r.name == "" && r.head.isNone && r.deletedAt.isNone

/-- Node and version IDs are unique, also across both. -/
def idsUnique (s : State) : Bool :=
  let ids := s.nodes.map (·.id) ++ s.versions.map (·.id)
  ids.eraseDups.length == ids.length

def parentsValid (s : State) : Bool :=
  s.nodes.all fun n =>
    n.kind == .root ||
      match n.parent with
      | some p => (s.find? p).any (·.kind != .file)
      | none => false

def acyclic (s : State) : Bool :=
  s.nodes.all fun n => n.id == rootId || (s.ancestors n.id).contains rootId

def namesUnique (s : State) : Bool :=
  s.nodes.all fun n =>
    n.kind == .root || n.deletedAt.isSome ||
      (s.nodes.filter fun m =>
        m.parent == n.parent && m.name == n.name && m.deletedAt.isNone).length == 1

def namesValid (s : State) : Bool :=
  s.nodes.all fun n => n.kind == .root || validName n.name

/-- No node is deeper than `maxDepth`. -/
def depthValid (s : State) : Bool :=
  s.nodes.all fun n => s.depth n.id ≤ maxDepth

def noTombstonedNodes (s : State) : Bool :=
  s.nodes.all fun n => !s.tombstones.contains n.id && !s.idBuried n.id

def noTombstonedVersions (s : State) : Bool :=
  s.versions.all fun v => !s.idBuried v.id

/-- A version string descends from its parent's: the same numbers but for the
last one of the parent, which is at least as large, then more numbers or a
larger last one. Writing increases the last number or appends `.b.1`; pruning
moves a version up to an older ancestor, whose string it still descends from.
The first version of a file (no parent) is `1`, unless pruning removed it. -/
def descendsFrom (parent : Option String) (v : String) : Bool :=
  match parent with
  | none => true
  | some p =>
    let ps := p.splitOn "."
    let vs := v.splitOn "."
    let k := ps.length - 1
    vs.take k == ps.take k && ps.length ≤ vs.length &&
      (if ps.length == vs.length then ps[k]!.toNat! < vs[k]!.toNat!
       else ps[k]!.toNat! ≤ vs[k]!.toNat!)

/-- Every version belongs to an existing file; its parent is a version of the
same file; version strings are unique per file, also among the strings of
hard-deleted versions, have the form `1`, `2.1.1` (an odd number of positive
numbers, at most 255 bytes) and descend from their parent's. -/
def versionsValid (s : State) : Bool :=
  s.versions.all fun v =>
    (s.find? v.node).any (·.kind == .file) &&
    (match v.parent with
     | none => true
     | some p => (s.findVersion? p).any (·.node == v.node)) &&
    ((s.usedVersions v.node).filter (· == v.version)).length == 1 &&
    validVersionString v.version && v.version.utf8ByteSize ≤ maxVersionBytes &&
    (v.version.splitOn ".").length % 2 == 1 &&
    descendsFrom ((v.parent.bind s.findVersion?).map (·.version)) v.version &&
    v.comment.all (fun c => !c.isEmpty && validComment c) &&
    v.createdBy.all (fun c => !c.isEmpty && validCreatedBy c) &&
    (s.blobs.any (·.hash == v.blob)) && validMediaType v.mediaType

/-- Only files have a head, and it is one of their versions, not in the
trash. A file with versions has a head. -/
def headsValid (s : State) : Bool :=
  s.nodes.all fun n =>
    match n.head with
    | none => n.kind != .file || (s.versionsOf n.id).isEmpty
    | some h => n.kind == .file && (s.findVersion? h).any fun v => v.node == n.id && v.deletedAt.isNone

/-- Blobs are unique per hash and split into chunks of exactly the chunk
size, the last one shorter. (Once `chunk_size` can change, older blobs keep
their chunks: then any chunk up to `maxChunkSize` will do.) -/
def blobsValid (s : State) : Bool :=
  (s.blobs.map (·.hash)).eraseDups.length == s.blobs.length &&
  s.blobs.all fun b => b.chunks == chunkSizes s.chunkSize b.size

/-- Folders and the root are always writable and keep `keepCopies = 0`: both
are about content. -/
def flagsValid (s : State) : Bool :=
  s.nodes.all fun n => n.kind == .file || (n.isWritable && n.keepCopies == some 0)

/-- App properties: each key once, keys and values within their limits. -/
def propertiesValid (s : State) : Bool :=
  (s.properties.map (·.1)).eraseDups.length == s.properties.length &&
    s.properties.all fun (k, v) => validPropertyKey k && validPropertyValue v

/-- Node properties belong to existing nodes, each node and key once, keys
and values within their limits. -/
def nodePropsValid (s : State) : Bool :=
  let keys := s.nodeProps.map fun p => (p.node, p.key)
  keys.eraseDups.length == keys.length &&
    s.nodeProps.all fun p => (s.find? p.node).isSome && validPropertyKey p.key && validPropertyValue p.value

/-- The register of extension tables: each name once, valid names, purposes
and owners. -/
def extensionsValid (s : State) : Bool :=
  let names := s.extensions.map (·.name)
  names.eraseDups.length == names.length &&
    s.extensions.all fun e =>
      validTableName e.name && validPurpose e.purpose && e.owner.all (fun o => !o.isEmpty && validOwner o)

/-- Previews belong to existing nodes, at most one per node and size; sizes are
16 to 4,096 pixels and the media type is the image's. -/
def previewsValid (s : State) : Bool :=
  s.previews.all (fun p =>
    (s.find? p.node).isSome && validPreviewPx p.maxPx && previewMediaType p.image == some p.mediaType &&
      (s.previews.filter fun q => q.node == p.node && q.maxPx == p.maxPx).length == 1)

/-- Signatures have unique IDs, unlike any node or version; a version's
signature belongs to an existing version and its payload is that version's.
An Ed25519 signature has a public key, one of scheme `cms` none. -/
def signaturesValid (s : State) : Bool :=
  let ids := s.signatures.map (·.id)
  ids.eraseDups.length == ids.length &&
  s.signatures.all fun g =>
    (s.find? g.id).isNone && !s.versions.any (·.id == g.id) &&
    g.signer.all (fun t => !t.isEmpty && validCreatedBy t) &&
    g.cms == g.publicKey.isEmpty &&
    match g.version with
    | some v => (s.findVersion? v).any (s.versionPayload · == g.payload)
    | none => true

/-- Field encryption: wrappings have unique IDs, unlike any node, version or
signature, valid secrets and labels; once there is a wrapping there is a
32-byte data key. Anything sealed needs a key; the root's name is never
sealed. A version is sealed exactly when its blob is, and a sealed blob is
keyed by the MAC (so no plain blob shares its hash by accident). Every preview
of a node with sealed content is sealed. Sealed and plain names never collide
(`namesUnique` compares the plain names). -/
def encryptionValid (s : State) : Bool :=
  let ids := s.keys.map (·.id)
  let sealedAny := s.nodes.any (·.nameSealed) || s.versions.any (·.sealed) ||
    s.blobs.any (·.sealed) || s.previews.any (·.sealed)
  ids.eraseDups.length == ids.length &&
  s.keys.all (fun w =>
    w.secret.valid && w.label.all (fun t => !t.isEmpty && validCreatedBy t) &&
    (s.find? w.id).isNone && !s.versions.any (·.id == w.id) && !s.signatures.any (·.id == w.id)) &&
  (s.keys.isEmpty || s.dataKey.length == 32) &&
  (!sealedAny || !s.keys.isEmpty) &&
  (!s.unlocked || !s.keys.isEmpty) &&
  s.nodes.all (fun n => n.kind != .root || !n.nameSealed) &&
  s.versions.all (fun v => (s.blobs.find? (·.hash == v.blob)).any (·.sealed == v.sealed)) &&
  s.previews.all (fun p => p.sealed || !s.versions.any (fun v => v.node == p.node && v.sealed))

/-- Sealed values in extension tables: one per place, valid table names, all
sealed with the data key the container has now, none without a key. -/
def valuesValid (s : State) : Bool :=
  let places := s.values.map (·.place)
  places.eraseDups.length == places.length &&
    s.values.all (fun v => validTableName v.table && v.keyId == s.keyId) &&
    (s.values.isEmpty || !s.keys.isEmpty)

/-- Every invariant of a valid container. -/
def wellFormed (s : State) : Bool :=
  s.onlyRoot && s.idsUnique && s.parentsValid && s.acyclic && s.namesUnique &&
    s.namesValid && s.noTombstonedNodes && s.noTombstonedVersions && s.versionsValid &&
    s.headsValid && s.blobsValid && s.flagsValid && validChunkSize s.chunkSize &&
    s.depthValid && s.propertiesValid && s.previewsValid && s.signaturesValid && s.encryptionValid &&
    s.nodePropsValid && s.extensionsValid && s.valuesValid

end State

end Amqhora
