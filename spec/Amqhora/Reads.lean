/-
Amqhora specification: reads.

What the reading calls return (SPECIFICATION 3.1, "Reading the tree",
"Content", "Previews", "Signatures"). A read changes nothing, so it is no
`Op`; the generator writes what these functions return for the final state
of every case, and every implementation must return the same.

Two rules hold for all of them. An unknown ID, also one of a purged node, is
`NOT_FOUND`. A sealed name, image or other value is read only with the data
key: without it a read that must show or compare one is `LOCKED`, except that
`children` sorts a sealed name it cannot open as the empty name.
-/
import Amqhora.Previews

namespace Amqhora

namespace State

/-- A node's name as a connection sees it: a sealed name reads as empty while
the container is locked. -/
def shownName (s : State) (n : Node) : String :=
  if n.nameSealed && !s.unlocked then "" else n.name

/-- Whether `a` comes before `b` in a listing of children: by name, compared
by code point (the byte order of UTF-8), then by ID. -/
def childBefore (s : State) (a b : Node) : Bool :=
  s.shownName a < s.shownName b || (s.shownName a == s.shownName b && a.id < b.id)

end State

/-- The nodes directly inside `id` that are not soft-deleted, by name and
then by ID; a file has none. -/
def children (id : Id) (s : State) : Except Error (List Id) :=
  match s.find? id with
  | none => .error .notFound
  | some _ =>
    let kids := s.nodes.filter fun n => n.parent == some id && n.deletedAt.isNone
    .ok ((kids.mergeSort fun a b => s.childBefore a b).map (·.id))

/-- Whether the node is in the trash: soft-deleted itself or below a
soft-deleted folder. -/
def isInTrash (id : Id) (s : State) : Except Error Bool :=
  match s.find? id with
  | none => .error .notFound
  | some _ => .ok (s.inTrash id)

/-- The node's path from the root: its ancestors' names and its own, joined
by `/`; empty for the root. Also for a node in the trash. `LOCKED` while a
name on the path is sealed and the container locked. -/
def pathOf (id : Id) (s : State) : Except Error String :=
  match s.find? id with
  | none => .error .notFound
  | some _ =>
    let chain := ((id :: s.ancestors id).filterMap s.find?).filter (·.kind != .root)
    if !s.unlocked && chain.any (·.nameSealed) then .error .locked
    else .ok ("/".intercalate (chain.reverse.map (·.name)))

/-- The runs of characters between the separators `sep`, empty ones too:
`a//b` is `a`, the empty run and `b`. -/
def splitAt (sep : Char) : List Char → List (List Char)
  | [] => [[]]
  | c :: cs =>
    let runs := splitAt sep cs
    if c = sep then [] :: runs else (c :: runs.headD []) :: runs.tail

/-- The names of a `/`-separated path: its parts but the empty ones. -/
def pathNames (path : String) : List String :=
  ((splitAt '/' path.toList).filter (!·.isEmpty)).map String.ofList

/-- One name of a path: the child of `cur` with that name that is not
soft-deleted (`nodeAt`). -/
def nodeAtStep (s : State) (cur : Id) (name : String) : Except Error Id :=
  let kids := s.nodes.filter fun n => n.parent == some cur && n.deletedAt.isNone
  match kids.find? fun n => n.name == name && (!n.nameSealed || s.unlocked) with
  | some n => .ok n.id
  | none => if !s.unlocked && kids.any (·.nameSealed) then .error .locked else .error .notFound

/-- The node at a `/`-separated path from the root, outside the trash; empty
parts are skipped, so the empty path is the root. Each name is looked up
among the children that are not soft-deleted. `NOT_FOUND` if there is none,
`LOCKED` if there is none while the container is locked and a child with a
sealed name could be the one. -/
def nodeAt (path : String) (s : State) : Except Error Id :=
  (pathNames path).foldlM (init := rootId) (nodeAtStep s)

/-- The IDs of a file's versions, those in the trash too, oldest first and
then by ID. `NOT_A_FILE` for a folder or the root. -/
def versionList (id : Id) (s : State) : Except Error (List Id) :=
  match s.find? id with
  | none => .error .notFound
  | some n =>
    if n.kind != .file then .error .notAFile
    else .ok (((s.versionsOf id).mergeSort fun a b =>
      a.createdAt < b.createdAt || (a.createdAt == b.createdAt && a.id ≤ b.id)).map (·.id))

/-- The size of the preview to show at `minPx` pixels (`State.previewFor`),
or `none` when the node has no preview. `LOCKED` while the node has a sealed
preview and the container is locked. -/
def getPreview (id : Id) (minPx : Nat) (s : State) : Except Error (Option Nat) :=
  match s.find? id with
  | none => .error .notFound
  | some _ =>
    if !s.unlocked && (s.previewsOf id).any (·.sealed) then .error .locked
    else .ok ((s.previewFor id minPx).map (·.maxPx))

/-- The IDs of every signature, oldest first and then by ID. -/
def signatureList (s : State) : List Id :=
  (s.signatures.mergeSort fun a b => a.createdAt < b.createdAt || (a.createdAt == b.createdAt && a.id ≤ b.id)).map
    (·.id)

end Amqhora
