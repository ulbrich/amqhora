/-
Amqhora specification: the folder tree.

Every operation either fails with an error code and leaves the state unchanged,
or returns the new state. When several errors apply, the first check in the
order written here (and in `Content.lean`) wins. That order is part of the
specification. An operation whose checks pass but that would change nothing
returns the state as it is: no timestamp and no `changeCount` moves.

Two words for the trash: a node is *soft-deleted* when its own `deletedAt` is
set, and *in the trash* (`State.inTrash`) when it or a folder above it is
soft-deleted. `IN_TRASH` from `softDelete` and `NOT_IN_TRASH` from `restore`
are about the node's own soft delete; everywhere else `IN_TRASH` means "in the
trash".

The order follows one rule. An operation that makes something new checks the
new ID first, then its arguments, then the node it works on. An operation on
an existing node looks that node up and checks its kind first (`IS_ROOT`,
`NOT_A_FILE`), then its arguments, then the node's state (trash, flags). An
argument that refers to the node, such as a version of the file, counts as
part of the lookup. `softDelete` and `restore` are about the node's own trash
state, so they check it right after the lookup. The limits that only a large
tree or a long history reaches (`NESTED_TOO_DEEP`, `VERSION_TOO_LONG`) come
last. New operations follow the same rule.
-/
import Amqhora.Basic

namespace Amqhora

namespace State

def find? (s : State) (id : Id) : Option Node :=
  s.nodes.find? (·.id == id)

def parentOf? (s : State) (id : Id) : Option Id :=
  (s.find? id).bind (·.parent)

/-- Ancestors of a node, nearest first, following at most `fuel` parent links. -/
def ancestorsAux (s : State) : Nat → Id → List Id
  | 0, _ => []
  | fuel + 1, id =>
    match s.parentOf? id with
    | none => []
    | some p => p :: s.ancestorsAux fuel p

/-- Ancestors of a node, nearest first. In a valid tree a chain is never longer
than the number of nodes. -/
def ancestors (s : State) (id : Id) : List Id :=
  s.ancestorsAux s.nodes.length id

/-- How deep a node is: the number of its ancestors. The root has depth 0. -/
def depth (s : State) (id : Id) : Nat := (s.ancestors id).length

/-- In the trash: soft-deleted itself, or below a soft-deleted folder. -/
def inTrash (s : State) (id : Id) : Bool :=
  (id :: s.ancestors id).any fun a =>
    match s.find? a with
    | some n => n.deletedAt.isSome
    | none => false

/-- The node and everything below it. -/
def subtree (s : State) (id : Id) : List Node :=
  s.nodes.filter fun n => n.id == id || (s.ancestors n.id).contains id

/-- How far the subtree of a node reaches below it: 0 for a file or an empty
folder. -/
def height (s : State) (id : Id) : Nat :=
  ((s.subtree id).map (s.depth ·.id)).foldl max 0 - s.depth id

/-- Whether another node that is not itself soft-deleted already uses `name` in
the folder `parent`. This mirrors the unique index on `nodes(parent_id, name)
WHERE deleted_at IS NULL`: a node below a soft-deleted folder still counts. -/
def nameTaken (s : State) (parent : Id) (name : String) (except : Id) : Bool :=
  s.nodes.any fun n =>
    n.parent == some parent && n.name == name && n.deletedAt.isNone && n.id != except

/-- Whether comparing a name that is sealed (or not, `sealed`) with the
names in `parent` needs the key: when a node there that is not soft-deleted
has a name of the other kind. Sealed names compare by their MACs, plain names
as they are; only a sealed name against a plain one needs the plain text. -/
def mixedNames (s : State) (parent : Id) (sealed : Bool) (except : Id) : Bool :=
  s.nodes.any fun n =>
    n.parent == some parent && n.deletedAt.isNone && n.id != except && n.nameSealed != sealed

/-- Whether a node, version, signature or key wrapping already uses `id`. IDs
are unique across all four. -/
def idUsed (s : State) (id : Id) : Bool :=
  (s.find? id).isSome || s.versions.any (·.id == id) || s.signatures.any (·.id == id) ||
    s.keys.any (·.id == id)

/-- Whether `id` belonged to a node or version that was hard-deleted. -/
def idBuried (s : State) (id : Id) : Bool :=
  s.tombstones.contains id || s.versionTombstones.any (·.id == id)

/-- Remove nodes with all their versions, previews and properties, keeping
their IDs as tombstones. -/
def removeNodes (s : State) (ids : List Id) : State :=
  { s with
    nodes := s.nodes.filter (fun m => !ids.contains m.id),
    previews := s.previews.filter (fun p => !ids.contains p.node),
    nodeProps := s.nodeProps.filter (fun p => !ids.contains p.node),
    signatures := s.signatures.filter fun g =>
      g.version.all fun v => !(s.versions.any fun w => w.id == v && ids.contains w.node),
    tombstones := s.tombstones ++ ids,
    versions := s.versions.filter (fun v => !ids.contains v.node),
    versionTombstones := s.versionTombstones ++
      (s.versions.filter (fun v => ids.contains v.node)).map Version.tombstone }

/-- Change one node. Every change increases its `changeCount`, which wraps
(`bumpChangeCount`). -/
def modify (s : State) (id : Id) (f : Node → Node) : State :=
  { s with nodes := s.nodes.map fun n =>
      if n.id == id then { f n with changeCount := bumpChangeCount n.changeCount } else n }

end State

/-- Sealing, or comparing a sealed with a plain name, needs the data key:
`NOT_ENCRYPTED` without any key, `LOCKED` while this connection does not hold
it. A state check: it comes after the lookups and arguments. -/
def requireKey (s : State) : Except Error Unit := do
  if s.keys.isEmpty then throw .notEncrypted
  unless s.unlocked do throw .locked

/-- Create a folder or file, with a sealed name if `sealed`. A new file has no
content: `write` adds versions. -/
def createNode (kind : Kind) (id parent : Id) (name : String) (sealed : Bool) (now : Time)
    (s : State) : Except Error State := do
  if s.idUsed id then throw .idTaken
  if s.idBuried id then throw .hardDeleted
  unless validName name do throw .invalidName
  let some p := s.find? parent | throw .notFound
  if p.kind == .file then throw .notAFolder
  if s.inTrash parent then throw .inTrash
  if sealed || s.mixedNames parent sealed id then requireKey s
  if s.nameTaken parent name id then throw .nameTaken
  if s.depth parent + 1 > maxDepth then throw .nestedTooDeep
  return { s with nodes := s.nodes ++ [{ Node.new kind id (some parent) name now with nameSealed := sealed }] }

def createFolder (id parent : Id) (name : String) (now : Time) (s : State) : Except Error State :=
  createNode .folder id parent name false now s

def createFile (id parent : Id) (name : String) (now : Time) (s : State) : Except Error State :=
  createNode .file id parent name false now s

/-- Rename a node. A soft-deleted node may take a name that is in use; a node
below a soft-deleted folder may not (see `nameTaken`). -/
def rename (id : Id) (name : String) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  unless validName name do throw .invalidName
  -- a sealed name is sealed again
  if n.nameSealed || (n.deletedAt.isNone && s.mixedNames (n.parent.getD rootId) n.nameSealed id) then
    requireKey s
  -- `getD`: only the root has no parent, and it was refused above
  if n.deletedAt.isNone && s.nameTaken (n.parent.getD rootId) name id then throw .nameTaken
  if n.name == name then return s
  return s.modify id fun n => { n with name, changedAt := now }

/-- Move a node into another folder, which must not be in the trash (soft
delete is the way into the trash). A node in the trash only because a folder
above it is soft-deleted leaves the trash by moving; a soft-deleted node moves
and stays soft-deleted. -/
def move (id parent : Id) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  let some p := s.find? parent | throw .notFound
  if p.kind == .file then throw .notAFolder
  if parent == id || (s.ancestors parent).contains id then throw .cycle
  if s.inTrash parent then throw .inTrash
  if n.deletedAt.isNone && s.mixedNames parent n.nameSealed id then requireKey s
  if n.deletedAt.isNone && s.nameTaken parent n.name id then throw .nameTaken
  if s.depth parent + 1 + s.height id > maxDepth then throw .nestedTooDeep
  if n.parent == some parent then return s
  return s.modify id fun n => { n with parent := some parent, changedAt := now }

/-- Move a node into a folder under a new name, in one change: `rename` and
`move` together. The checks are `move`'s with `rename`'s name checks in
between: the name is an argument, so `INVALID_NAME` comes right after the
lookups, as in `copy`; `NAME_TAKEN` checks the new name in the target. Staying
in the same folder is a rename, which a folder in the trash allows, so
`IN_TRASH` applies only to a new folder. A sealed node needs the key, as for
`rename`: its new name is sealed again, and comparing it with the old one
needs the plain text. -/
def moveAs (id parent : Id) (name : String) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  let some p := s.find? parent | throw .notFound
  if p.kind == .file then throw .notAFolder
  unless validName name do throw .invalidName
  if parent == id || (s.ancestors parent).contains id then throw .cycle
  if n.parent != some parent && s.inTrash parent then throw .inTrash
  if n.nameSealed || (n.deletedAt.isNone && s.mixedNames parent n.nameSealed id) then requireKey s
  if n.deletedAt.isNone && s.nameTaken parent name id then throw .nameTaken
  if s.depth parent + 1 + s.height id > maxDepth then throw .nestedTooDeep
  if n.parent == some parent && n.name == name then return s
  return s.modify id fun n => { n with parent := some parent, name, changedAt := now }

/-- Soft delete: marks only this node. Everything below counts as deleted
through it. Fails with `IN_TRASH` only if the node itself is soft-deleted; a
node below a soft-deleted folder can be soft-deleted on its own, so that it
stays deleted when the folder is restored. Fails if anything in the subtree is
not deletable. -/
def softDelete (id : Id) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  if n.deletedAt.isSome then throw .inTrash
  if (s.subtree id).any (!·.isDeletable) then throw .notDeletable
  return s.modify id fun n => { n with deletedAt := some now, changedAt := now }

/-- Undo a soft delete, optionally under a new name (needed when the old name
has been taken in the meantime). Fails with `NOT_IN_TRASH` unless the node
itself is soft-deleted. If a folder above it is soft-deleted too, the node stays
in the trash until that folder is restored. -/
def restore (id : Id) (newName : Option String) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  if n.deletedAt.isNone then throw .notInTrash
  let name := newName.getD n.name
  unless validName name do throw .invalidName
  -- a new name of a sealed node is sealed
  if (newName.isSome && n.nameSealed) || s.mixedNames (n.parent.getD rootId) n.nameSealed id then
    requireKey s
  -- `getD`: only the root has no parent, and it was refused above
  if s.nameTaken (n.parent.getD rootId) name id then throw .nameTaken
  return s.modify id fun n => { n with name, deletedAt := none, changedAt := now }

/-- Hard delete: removes the node and everything below it with all their
versions, and records their IDs as tombstones. Fails if anything in the subtree
is not deletable. The node does not need to be in the trash first. Blobs stay
until garbage collection. -/
def purge (id : Id) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  let sub := s.subtree id
  if sub.any (!·.isDeletable) then throw .notDeletable
  return s.removeNodes (sub.map (·.id))

/-- Protect a node against soft and hard delete, also through a folder above
it, or lift the protection. -/
def setDeletable (id : Id) (value : Bool) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  if n.isDeletable == value then return s
  return s.modify id fun n => { n with isDeletable := value, changedAt := now }

/-- Make a file's content read-only or writable again. Renaming and moving the
file stay possible. Folders have no content: `NOT_A_FILE`. -/
def setWritable (id : Id) (value : Bool) (now : Time) (s : State) : Except Error State := do
  let some n := s.find? id | throw .notFound
  if n.kind == .root then throw .isRoot
  if n.kind != .file then throw .notAFile
  if n.isWritable == value then return s
  return s.modify id fun n => { n with isWritable := value, changedAt := now }

end Amqhora
