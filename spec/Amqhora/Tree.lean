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
import Amqhora.Check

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

/-! ### Shared checks

Fragments of check lists that several operations share. The first word of a
check's name is the argument it is about, as the conformance tests name it. -/

/-- A new ID: not used by a node, version, signature or key, and never
hard-deleted. -/
@[checks] abbrev newIdChecks (arg : String) (id : Id) (s : State) : List Check :=
  [⟨arg ++ ".unused", .idTaken, s.idUsed id⟩,
   ⟨arg ++ ".not_hard_deleted", .hardDeleted, s.idBuried id⟩]

/-- Sealing, or comparing a sealed with a plain name, needs the data key:
`NOT_ENCRYPTED` without any key, `LOCKED` while this connection does not hold
it. A state check: it comes after the lookups and arguments. Neither fails
unless `need`. -/
@[checks] abbrev requireKey (need : Bool) (s : State) : List Check :=
  [⟨"container.encrypted", .notEncrypted, need && s.keys.isEmpty⟩,
   ⟨"container.unlocked", .locked, need && !s.unlocked⟩]

/-- The node `arg` names exists. -/
@[checks] abbrev existsCheck (arg : String) (id : Id) (s : State) : Check :=
  ⟨arg ++ ".exists", .notFound, (s.find? id).isNone⟩

/-- The node `id` names, if it exists, is a file. -/
@[checks] abbrev fileCheck (id : Id) (s : State) : Check :=
  ⟨"id.file", .notAFile, (s.find? id).any (·.kind != .file)⟩

/-- The node an operation works on exists and is not the root. -/
@[checks] abbrev nodeChecks (arg : String) (id : Id) (s : State) : List Check :=
  [existsCheck arg id s,
   ⟨arg ++ ".not_root", .isRoot, (s.find? id).any (·.kind == .root)⟩]

/-- A folder to put something in exists and is a folder or the root. -/
@[checks] abbrev folderChecks (arg : String) (id : Id) (s : State) : List Check :=
  [existsCheck arg id s,
   ⟨arg ++ ".folder", .notAFolder, (s.find? id).any (·.kind == .file)⟩]

/-- The last two checks of creating a node: the name is free in `parent`,
and the new node is within the depth limit. -/
@[checks] abbrev nameDepthChecks (id parent : Id) (name : String) (s : State) : List Check :=
  [⟨"name.free", .nameTaken, s.nameTaken parent name id⟩,
   ⟨"depth.limit", .nestedTooDeep, s.depth parent + 1 > maxDepth⟩]

/-! ### Operations -/

@[checks] abbrev createNode.checks (id parent : Id) (name : String) (sealed : Bool) (s : State) : List Check :=
  newIdChecks "id" id s ++
  [⟨"name.valid", .invalidName, !validName name⟩] ++
  folderChecks "parent" parent s ++
  [⟨"parent.not_in_trash", .inTrash, s.inTrash parent⟩] ++
  requireKey (sealed || s.mixedNames parent sealed id) s ++
  nameDepthChecks id parent name s

/-- The state after `createNode`, when its checks pass. -/
@[effects] abbrev createNode.effect (kind : Kind) (id parent : Id) (name : String) (sealed : Bool) (now : Time)
    (s : State) : State :=
  { s with nodes := s.nodes ++ [{ Node.new kind id (some parent) name now with nameSealed := sealed }] }

/-- Create a folder or file, with a sealed name if `sealed`. A new file has no
content: `write` adds versions. -/
def createNode (kind : Kind) (id parent : Id) (name : String) (sealed : Bool) (now : Time)
    (s : State) : Except Error State :=
  runChecks (createNode.checks id parent name sealed s) fun _ => createNode.effect kind id parent name sealed now s

def createFolder (id parent : Id) (name : String) (now : Time) (s : State) : Except Error State :=
  createNode .folder id parent name false now s

def createFile (id parent : Id) (name : String) (now : Time) (s : State) : Except Error State :=
  createNode .file id parent name false now s

/-- `getD`: only the root has no parent, and it was refused before. -/
@[checks] abbrev rename.checks (id : Id) (name : String) (s : State) : List Check :=
  nodeChecks "id" id s ++
  [⟨"name.valid", .invalidName, !validName name⟩] ++
  -- a sealed name is sealed again
  requireKey ((s.find? id).any fun n =>
    n.nameSealed || (n.deletedAt.isNone && s.mixedNames (n.parent.getD rootId) n.nameSealed id)) s ++
  [⟨"name.free", .nameTaken, (s.find? id).any fun n =>
    n.deletedAt.isNone && s.nameTaken (n.parent.getD rootId) name id⟩]

/-- Rename a node. A soft-deleted node may take a name that is in use; a node
below a soft-deleted folder may not (see `nameTaken`). -/
def rename (id : Id) (name : String) (now : Time) (s : State) : Except Error State :=
  runChecks (rename.checks id name s) fun _ =>
    match s.find? id with
    | some n => if n.name == name then s else s.modify id fun n => { n with name, changedAt := now }
    | none => s

/-- A move would put the node inside itself. -/
@[checks] abbrev cycleCheck (id parent : Id) (s : State) : Check :=
  ⟨"parent.not_inside_id", .cycle, parent == id || (s.ancestors parent).contains id⟩

/-- How deep the moved subtree would reach. -/
@[checks] abbrev depthCheck (id parent : Id) (s : State) : Check :=
  ⟨"depth.limit", .nestedTooDeep, s.depth parent + 1 + s.height id > maxDepth⟩

@[checks] abbrev move.checks (id parent : Id) (s : State) : List Check :=
  nodeChecks "id" id s ++ folderChecks "parent" parent s ++
  [cycleCheck id parent s,
   ⟨"parent.not_in_trash", .inTrash, s.inTrash parent⟩] ++
  requireKey ((s.find? id).any fun n => n.deletedAt.isNone && s.mixedNames parent n.nameSealed id) s ++
  [⟨"name.free", .nameTaken, (s.find? id).any fun n => n.deletedAt.isNone && s.nameTaken parent n.name id⟩,
   depthCheck id parent s]

/-- Move a node into another folder, which must not be in the trash (soft
delete is the way into the trash). A node in the trash only because a folder
above it is soft-deleted leaves the trash by moving; a soft-deleted node moves
and stays soft-deleted. -/
def move (id parent : Id) (now : Time) (s : State) : Except Error State :=
  runChecks (move.checks id parent s) fun _ =>
    match s.find? id, s.find? parent with
    | some n, some _ =>
      if n.parent == some parent then s else s.modify id fun n => { n with parent := some parent, changedAt := now }
    | none, _ => s
    | some _, none => s

@[checks] abbrev moveAs.checks (id parent : Id) (name : String) (s : State) : List Check :=
  nodeChecks "id" id s ++ folderChecks "parent" parent s ++
  [⟨"name.valid", .invalidName, !validName name⟩,
   cycleCheck id parent s,
   ⟨"parent.not_in_trash", .inTrash, (s.find? id).any fun n => n.parent != some parent && s.inTrash parent⟩] ++
  requireKey ((s.find? id).any fun n =>
    n.nameSealed || (n.deletedAt.isNone && s.mixedNames parent n.nameSealed id)) s ++
  [⟨"name.free", .nameTaken, (s.find? id).any fun n => n.deletedAt.isNone && s.nameTaken parent name id⟩,
   depthCheck id parent s]

/-- Move a node into a folder under a new name, in one change: `rename` and
`move` together. The checks are `move`'s with `rename`'s name checks in
between: the name is an argument, so `INVALID_NAME` comes right after the
lookups, as in `copy`; `NAME_TAKEN` checks the new name in the target. Staying
in the same folder is a rename, which a folder in the trash allows, so
`IN_TRASH` applies only to a new folder. A sealed node needs the key, as for
`rename`: its new name is sealed again, and comparing it with the old one
needs the plain text. -/
def moveAs (id parent : Id) (name : String) (now : Time) (s : State) : Except Error State :=
  runChecks (moveAs.checks id parent name s) fun _ =>
    match s.find? id, s.find? parent with
    | some n, some _ =>
      if n.parent == some parent && n.name == name then s
      else s.modify id fun n => { n with parent := some parent, name, changedAt := now }
    | none, _ => s
    | some _, none => s

/-- Nothing in the subtree of `id` is protected. -/
@[checks] abbrev deletableCheck (id : Id) (s : State) : Check :=
  ⟨"id.deletable", .notDeletable, (s.subtree id).any (!·.isDeletable)⟩

@[checks] abbrev softDelete.checks (id : Id) (s : State) : List Check :=
  nodeChecks "id" id s ++
  [⟨"id.not_soft_deleted", .inTrash, (s.find? id).any (·.deletedAt.isSome)⟩,
   deletableCheck id s]

/-- Soft delete: marks only this node. Everything below counts as deleted
through it. Fails with `IN_TRASH` only if the node itself is soft-deleted; a
node below a soft-deleted folder can be soft-deleted on its own, so that it
stays deleted when the folder is restored. Fails if anything in the subtree is
not deletable. -/
def softDelete (id : Id) (now : Time) (s : State) : Except Error State :=
  runChecks (softDelete.checks id s) fun _ =>
    match s.find? id with
    | some _ => s.modify id fun n => { n with deletedAt := some now, changedAt := now }
    | none => s

/-- `getD`: only the root has no parent, and it was refused before. -/
@[checks] abbrev restore.checks (id : Id) (newName : Option String) (s : State) : List Check :=
  nodeChecks "id" id s ++
  [⟨"id.soft_deleted", .notInTrash, (s.find? id).any (·.deletedAt.isNone)⟩,
   ⟨"name.valid", .invalidName, (s.find? id).any fun n => !validName (newName.getD n.name)⟩] ++
  -- a new name of a sealed node is sealed
  requireKey ((s.find? id).any fun n =>
    (newName.isSome && n.nameSealed) || s.mixedNames (n.parent.getD rootId) n.nameSealed id) s ++
  [⟨"name.free", .nameTaken, (s.find? id).any fun n =>
    s.nameTaken (n.parent.getD rootId) (newName.getD n.name) id⟩]

/-- Undo a soft delete, optionally under a new name (needed when the old name
has been taken in the meantime). Fails with `NOT_IN_TRASH` unless the node
itself is soft-deleted. If a folder above it is soft-deleted too, the node stays
in the trash until that folder is restored. -/
def restore (id : Id) (newName : Option String) (now : Time) (s : State) : Except Error State :=
  runChecks (restore.checks id newName s) fun _ =>
    match s.find? id with
    | some n => s.modify id fun m => { m with name := newName.getD n.name, deletedAt := none, changedAt := now }
    | none => s

@[checks] abbrev purge.checks (id : Id) (s : State) : List Check :=
  nodeChecks "id" id s ++ [deletableCheck id s]

/-- Hard delete: removes the node and everything below it with all their
versions, and records their IDs as tombstones. Fails if anything in the subtree
is not deletable. The node does not need to be in the trash first. Blobs stay
until garbage collection. -/
def purge (id : Id) (s : State) : Except Error State :=
  runChecks (purge.checks id s) fun _ =>
    match s.find? id with
    | some _ => s.removeNodes ((s.subtree id).map (·.id))
    | none => s

@[checks] abbrev setDeletable.checks (id : Id) (s : State) : List Check := nodeChecks "id" id s

/-- Protect a node against soft and hard delete, also through a folder above
it, or lift the protection. -/
def setDeletable (id : Id) (value : Bool) (now : Time) (s : State) : Except Error State :=
  runChecks (setDeletable.checks id s) fun _ =>
    match s.find? id with
    | some n => if n.isDeletable == value then s else s.modify id fun n => { n with isDeletable := value, changedAt := now }
    | none => s

@[checks] abbrev setWritable.checks (id : Id) (s : State) : List Check :=
  nodeChecks "id" id s ++ [fileCheck id s]

/-- Make a file's content read-only or writable again. Renaming and moving the
file stay possible. Folders have no content: `NOT_A_FILE`. -/
def setWritable (id : Id) (value : Bool) (now : Time) (s : State) : Except Error State :=
  runChecks (setWritable.checks id s) fun _ =>
    match s.find? id with
    | some n => if n.isWritable == value then s else s.modify id fun n => { n with isWritable := value, changedAt := now }
    | none => s

end Amqhora
