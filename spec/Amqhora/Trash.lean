/-
Amqhora specification: the trash of versions, pruning, emptying the trash and
collecting unused content.

A single version can be soft-deleted and restored; only its `deletedAt`
changes. `setKeepCopies` says how many previous versions per branch a file
keeps and prunes at once; `write` and `revert` prune too (`Content.lean`).
`emptyTrash` hard-deletes what is in the trash, `gcBlobs` the content no
version uses any more. The checks follow the order rule in `Tree.lean`.
-/
import Amqhora.Content

namespace Amqhora

/-- Set the `deletedAt` of one version. -/
def State.setVersionDeleted (s : State) (version : Id) (deletedAt : Option Time) : State :=
  { s with versions := s.versions.map fun v => if v.id == version then { v with deletedAt } else v }

@[checks] abbrev softDeleteVersion.checks (file version : Id) (s : State) : List Check :=
  fileNode file s ++ versionOf file version s ++
  [versionNotInTrash version s] ++
  checkWritable file s ++
  [⟨"version_id.not_head", .isHead, (s.find? file).any (·.head == some version)⟩]

/-- Move one version of a file to the trash. Fails with `IN_TRASH` if the
version already is there, then like every content change if the file is in
the trash or read-only, and with `IS_HEAD` for the current version. -/
def softDeleteVersion (file version : Id) (now : Time) (s : State) : Except Error State :=
  runChecks (softDeleteVersion.checks file version s) fun _ =>
    match s.find? file, s.findVersion? version with
    | some _, some _ => s.setVersionDeleted version (some now)
    | none, _ => s
    | some _, none => s

@[checks] abbrev restoreVersion.checks (file version : Id) (s : State) : List Check :=
  fileNode file s ++ versionOf file version s ++
  [⟨"version_id.soft_deleted", .notInTrash, (s.findVersion? version).any (·.deletedAt.isNone)⟩] ++
  checkWritable file s

/-- Take one version of a file out of the trash. Fails with `NOT_IN_TRASH`
unless the version is soft-deleted. -/
def restoreVersion (file version : Id) (s : State) : Except Error State :=
  runChecks (restoreVersion.checks file version s) fun _ =>
    match s.find? file, s.findVersion? version with
    | some _, some _ => s.setVersionDeleted version none
    | none, _ => s
    | some _, none => s

@[checks] abbrev setKeepCopies.checks (file : Id) (s : State) : List Check :=
  nodeChecks "id" file s ++ [fileCheck file s] ++
  checkWritable file s

/-- Set how many previous versions per branch a file keeps (`none`: all of
them) and prune at once. Like the flags, it changes `changedAt`; like a content
change, it needs a writable file outside the trash. Setting the current value
changes nothing. -/
def setKeepCopies (file : Id) (value : Option Nat) (now : Time) (s : State) : Except Error State :=
  runChecks (setKeepCopies.checks file s) fun _ =>
    match s.find? file with
    | some n =>
      if n.keepCopies == value then s
      else prune file (s.modify file fun n => { n with keepCopies := value, changedAt := now })
    | none => s

namespace State

/-- The nodes `emptyTrash` removes: everything below a soft-deleted node whose
subtree is deletable (a node can be made non-deletable while it is in the
trash; then its soft-deleted folder stays). -/
def trashedNodes (s : State) : List Node :=
  let roots := s.nodes.filter fun d => d.deletedAt.isSome && (s.subtree d.id).all (·.isDeletable)
  s.nodes.filter fun m =>
    m.isDeletable && roots.any fun d => m.id == d.id || (s.ancestors m.id).contains d.id

/-- The versions `emptyTrash` removes: soft-deleted versions of writable files
outside the trash. (Versions of a read-only file stay, as its content is frozen.) -/
def trashedVersions (s : State) : List Id :=
  (s.versions.filter fun v =>
    v.deletedAt.isSome && (s.find? v.node).any fun n => n.isWritable && !s.inTrash n.id).map (·.id)

end State

/-- Hard-delete everything in the trash that can be: first the soft-deleted
nodes with everything below them, then the soft-deleted versions. Never fails;
an empty trash changes nothing. -/
def emptyTrash (s : State) : Except Error State :=
  runChecks [] fun _ =>
    let s1 := s.removeNodes (s.trashedNodes.map (·.id))
    s1.removeVersions s1.trashedVersions

/-- Remove the content that no version uses any more, also not a version in
the trash. Never fails. -/
def gcBlobs (s : State) : Except Error State :=
  runChecks [] fun _ => { s with blobs := s.blobs.filter fun b => s.versions.any (·.blob == b.hash) }

end Amqhora
