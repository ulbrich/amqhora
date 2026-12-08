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
  s.nodes.all fun n => !s.tombstones.contains n.id && !s.versionTombstones.contains n.id

def noTombstonedVersions (s : State) : Bool :=
  s.versions.all fun v => !s.versionTombstones.contains v.id && !s.tombstones.contains v.id

/-- A version string follows from its parent's: `1` for the first version,
else the parent's with the last number increased, or a branch `parent.b.1`. -/
def followsFrom (parent : Option String) (v : String) : Bool :=
  match parent with
  | none => v == "1"
  | some p =>
    v == incrementLast p ||
      (v.startsWith (p ++ ".") && v.endsWith ".1" && (v.splitOn ".").length == (p.splitOn ".").length + 2)

/-- Every version belongs to an existing file; its parent is a version of the
same file; version strings are unique per file, have the form `1`, `2.1.1`
(an odd number of positive numbers, at most 255 bytes) and follow from their
parent's. -/
def versionsValid (s : State) : Bool :=
  s.versions.all fun v =>
    (s.find? v.node).any (·.kind == .file) &&
    (match v.parent with
     | none => true
     | some p => (s.findVersion? p).any (·.node == v.node)) &&
    ((s.versionsOf v.node).filter (·.version == v.version)).length == 1 &&
    validVersionString v.version && v.version.utf8ByteSize ≤ maxVersionBytes &&
    (v.version.splitOn ".").length % 2 == 1 &&
    followsFrom ((v.parent.bind s.findVersion?).map (·.version)) v.version &&
    v.deletedAt.isNone &&
    v.comment.all (fun c => !c.isEmpty && validComment c) &&
    v.createdBy.all (fun c => !c.isEmpty && validCreatedBy c) &&
    (s.blobs.any (·.hash == v.blob)) && validMediaType v.mediaType

/-- Only files have a head, and it is one of their versions. A file with
versions has a head. -/
def headsValid (s : State) : Bool :=
  s.nodes.all fun n =>
    match n.head with
    | none => n.kind != .file || (s.versionsOf n.id).isEmpty
    | some h => n.kind == .file && (s.findVersion? h).any (·.node == n.id)

/-- Blobs are unique per hash and split into chunks of exactly the chunk
size, the last one shorter. (Once `chunk_size` can change, older blobs keep
their chunks: then any chunk up to `maxChunkSize` will do.) -/
def blobsValid (s : State) : Bool :=
  (s.blobs.map (·.hash)).eraseDups.length == s.blobs.length &&
  s.blobs.all fun b => b.chunks == chunkSizes s.chunkSize b.size

/-- Folders and the root are always writable: the flag is about content. -/
def flagsValid (s : State) : Bool :=
  s.nodes.all fun n => n.kind == .file || n.isWritable

/-- App properties: each key once, keys and values within their limits. -/
def propertiesValid (s : State) : Bool :=
  (s.properties.map (·.1)).eraseDups.length == s.properties.length &&
    s.properties.all fun (k, v) => validPropertyKey k && validPropertyValue v

/-- Every invariant of a valid container. -/
def wellFormed (s : State) : Bool :=
  s.onlyRoot && s.idsUnique && s.parentsValid && s.acyclic && s.namesUnique &&
    s.namesValid && s.noTombstonedNodes && s.noTombstonedVersions && s.versionsValid &&
    s.headsValid && s.blobsValid && s.flagsValid && validChunkSize s.chunkSize &&
    s.depthValid && s.propertiesValid

end State

end Amqhora
