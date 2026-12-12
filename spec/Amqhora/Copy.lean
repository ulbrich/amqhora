/-
Amqhora specification: copying a file or folder.

A copy is new: new IDs, no history. A file's copy has one version, "1", with
the content and media type of the file's current version and no comment or
author; a file without content stays without. Flags, `keepCopies`, sealed
names, previews and node properties are copied; versions in the trash, soft-deleted nodes and
signatures are not.

The new IDs come in the order the copy is made: each node (a folder before
what is inside it, children by ID), and after a file with content its new
version's. How many there are depends on what is copied, so they are checked
after the lookups.
-/
import Amqhora.Previews

namespace Amqhora

namespace State

/-- The nodes a copy of `id` copies: the node and everything below it that is
not soft-deleted, a folder before what is inside it, children by ID. -/
def copyPlan (s : State) : Nat → Id → List Node
  | 0, _ => []
  | fuel + 1, id =>
    match s.find? id with
    | none => []
    | some n =>
      let children := (s.nodes.filter fun c => c.parent == some id && c.deletedAt.isNone).map (·.id)
      n :: (children.mergeSort (· ≤ ·)).flatMap (s.copyPlan fuel)

end State

/-- Each copied node with its new ID and, for a file with content, its new
version's ID, taken from `ids` in order. A missing ID is the root's, which is
always taken. -/
def assignIds : List Node → List Id → List (Node × Id × Option Id)
  | [], _ => []
  | n :: rest, ids =>
    match n.head with
    | some _ => (n, ids.headD rootId, some ((ids.drop 1).headD rootId)) :: assignIds rest (ids.drop 2)
    | none => (n, ids.headD rootId, none) :: assignIds rest (ids.drop 1)

/-- The IDs a copy uses: every node's, then, after a file with content, its version's. -/
def freshIds (plan : List (Node × Id × Option Id)) : List Id :=
  plan.flatMap fun (_, nid, vid) => nid :: vid.toList

/-- The new IDs are free: unused, never hard-deleted, and all different. -/
@[checks] abbrev checkFresh (s : State) (fresh : List Id) : List Check :=
  [⟨"new_ids.unused", .idTaken, fresh.any s.idUsed || !decide fresh.Nodup⟩,
   ⟨"new_ids.not_hard_deleted", .hardDeleted, fresh.any s.idBuried⟩]

namespace State

/-- The copied nodes: `id` itself goes into `parent` as `newName`. -/
def copyNodes (id parent : Id) (newName : String) (plan : List (Node × Id × Option Id))
    (now : Time) : List Node :=
  plan.map fun (m, nid, vid) =>
    { m with id := nid,
             parent := if m.id == id then some parent
                       else (plan.find? fun e => some e.1.id == m.parent).map (·.2.1),
             name := if m.id == id then newName else m.name,
             head := vid, changeCount := 0, createdAt := now, updatedAt := now, changedAt := now,
             deletedAt := none }

/-- The first version of each copied file with content. -/
def copyVersions (s : State) (plan : List (Node × Id × Option Id)) (now : Time) : List Version :=
  plan.filterMap fun (m, nid, vid) => do
    let v ← vid
    let h ← m.head.bind s.findVersion?
    return { h with id := v, node := nid, parent := none, version := "1", comment := none,
                    createdBy := none, createdAt := now, deletedAt := none }

/-- The previews of the copied nodes. -/
def copyPreviews (s : State) (plan : List (Node × Id × Option Id)) (now : Time) : List Preview :=
  plan.flatMap fun (m, nid, _) => (s.previewsOf m.id).map fun q => { q with node := nid, createdAt := now }

/-- The properties of the copied nodes. -/
def copyNodeProps (s : State) (plan : List (Node × Id × Option Id)) : List NodeProp :=
  plan.flatMap fun (m, nid, _) => (s.nodeProps.filter (·.node == m.id)).map fun p => { p with node := nid }

end State

/-- Each copied node with its new ID, and its new version's. -/
abbrev copy.plan (id : Id) (ids : List Id) (s : State) : List (Node × Id × Option Id) :=
  assignIds (s.copyPlan (s.nodes.length + 1) id) ids

/-- The new ID of the copy of `id` itself. -/
abbrev copy.top (plan : List (Node × Id × Option Id)) : Id := (plan.head?.map (·.2.1)).getD rootId

@[checks] abbrev copy.checks (id parent : Id) (name : Option String) (ids : List Id) (s : State) : List Check :=
  nodeChecks "id" id s ++ folderChecks "parent" parent s ++
  checkFresh s (freshIds (copy.plan id ids s)) ++
  [⟨"name.valid", .invalidName, (s.find? id).any fun n => !validName (name.getD n.name)⟩,
   ⟨"id.not_in_trash", .inTrash, s.inTrash id⟩,
   ⟨"parent.not_in_trash", .inTrash, s.inTrash parent⟩] ++
  requireKey ((s.find? id).any fun n =>
    (copy.plan id ids s).any (fun (m, _, _) => m.nameSealed || (s.previewsOf m.id).any (·.sealed)) ||
      s.mixedNames parent n.nameSealed (copy.top (copy.plan id ids s))) s ++
  [⟨"name.free", .nameTaken, (s.find? id).any fun n =>
     s.nameTaken parent (name.getD n.name) (copy.top (copy.plan id ids s))⟩,
   -- only what is copied counts: soft-deleted nodes below stay behind
   ⟨"depth.limit", .nestedTooDeep,
     s.depth parent + 1 + (((copy.plan id ids s).map fun (m, _, _) => s.depth m.id).foldl max 0 - s.depth id) >
       maxDepth⟩]

/-- Copy a file or folder into `parent`, under `name` or its own name. -/
def copy (id parent : Id) (name : Option String) (ids : List Id) (now : Time) (s : State) :
    Except Error State :=
  runChecks (copy.checks id parent name ids s) fun _ =>
    match s.find? id, s.find? parent with
    | some n, some _ =>
      let plan := copy.plan id ids s
      { s with nodes := s.nodes ++ State.copyNodes id parent (name.getD n.name) plan now,
               versions := s.versions ++ s.copyVersions plan now,
               previews := s.previews ++ s.copyPreviews plan now,
               nodeProps := s.nodeProps ++ s.copyNodeProps plan }
    | none, _ => s
    | some _, none => s

end Amqhora
