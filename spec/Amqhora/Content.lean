/-
Amqhora specification: file content and versions.

`write` adds a version as a child of the file's current version (its head);
`setHead` goes back to an older version, so that the next write starts a new
branch; `revert` copies an old version's content into a new version on top of
the head. Versions never change. Content is stored once per SHA-256 hash and
split into chunks of `meta.chunk_size` bytes.
-/
import Amqhora.Tree
import Amqhora.Sha256

namespace Amqhora

namespace State

def findVersion? (s : State) (id : Id) : Option Version :=
  s.versions.find? (·.id == id)

def versionsOf (s : State) (file : Id) : List Version :=
  s.versions.filter (·.node == file)

end State

/-- `3` → `4`, `2.1.1` → `2.1.2`. -/
def incrementLast (v : String) : String :=
  -- version strings are never empty and consist of numbers (`versionsValid`)
  let parts := v.splitOn "."
  ".".intercalate (parts.dropLast ++ [toString ((parts.getLast!).toNat! + 1)])

/-- The version string of a new child of `parent` (none: the file's first version).

* The first version is `1`.
* A child of a version without children increases the last number.
* Otherwise, or if that string is taken, the child starts branch `b` of its
  parent: `p.b.1`, with the smallest `b` that no version of the file uses yet.
  Such a `b` exists among the first `used.length + 1` numbers (pigeonhole), so
  the `getD` never applies. "Taken" cannot happen while versions are never
  deleted; it matters once they can be. -/
def nextVersion (s : State) (file : Id) (parent : Option Version) : String :=
  let used := (s.versionsOf file).map (·.version)
  match parent with
  | none => "1"
  | some p =>
    let inc := incrementLast p.version
    let hasChild := (s.versionsOf file).any (·.parent == some p.id)
    if !hasChild && !used.contains inc then inc else
    let free := fun (b : Nat) => used.all fun u =>
      !(u.startsWith (p.version ++ "." ++ toString b ++ "."))
    let b := ((List.range (used.length + 1)).map (· + 1)).find? free |>.getD (used.length + 1)
    p.version ++ "." ++ toString b ++ ".1"

/-- Add a version on top of the file's head and make it the head. The checks
are done by the callers. -/
def addVersion (file vid : Id) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : State :=
  let head := (s.find? file).bind (·.head)
  let parent := head.bind s.findVersion?
  let v : Version := {
    id := vid, node := file, parent := head, version := nextVersion s file parent,
    blob := blob.hash, mediaType, comment := nonEmpty comment, createdBy := nonEmpty createdBy,
    createdAt := now, deletedAt := none }
  let s' := s.modify file fun n => { n with head := some vid, updatedAt := now }
  { s' with
    versions := s.versions ++ [v],
    blobs := if s.blobs.any (·.hash == blob.hash) then s.blobs else s.blobs ++ [blob] }

/-- First checks of every content operation: the file exists and is a file. -/
def fileNode (file : Id) (s : State) : Except Error Node := do
  let some n := s.find? file | throw .notFound
  if n.kind != .file then throw .notAFile
  return n

/-- `version` is a version of `file`. -/
def versionOf (file version : Id) (s : State) : Except Error Version := do
  let some v := s.findVersion? version | throw .notFound
  if v.node != file then throw .notFound
  return v

/-- Last checks of every content change: the file is outside the trash and
writable. -/
def checkWritable (file : Id) (n : Node) (s : State) : Except Error Unit := do
  if s.inTrash file then throw .inTrash
  unless n.isWritable do throw .notWritable

/-- The string the next version of `file` would get must fit in 255 bytes. A
long branch chain is the only way to reach that, so it is checked last. -/
def checkVersionLength (file : Id) (s : State) : Except Error Unit := do
  let parent := ((s.find? file).bind (·.head)).bind s.findVersion?
  if (nextVersion s file parent).utf8ByteSize > maxVersionBytes then throw .versionTooLong

/-- Write new content: a new version on top of the head. -/
def write (file vid : Id) (content : String) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : Except Error State := do
  if s.idUsed vid then throw .idTaken
  if s.idBuried vid then throw .hardDeleted
  unless validMediaType mediaType do throw .invalidMediaType
  unless (comment.all validComment) && (createdBy.all validCreatedBy) do throw .invalidText
  let n ← fileNode file s
  checkWritable file n s
  checkVersionLength file s
  let size := content.utf8ByteSize
  let blob : Blob := { hash := contentHash content, size, chunks := chunkSizes s.chunkSize size }
  return addVersion file vid blob mediaType comment createdBy now s

/-- Make an older version the current one. The next write starts a branch
from it. Setting the version that already is the head changes nothing. -/
def setHead (file version : Id) (now : Time) (s : State) : Except Error State := do
  let n ← fileNode file s
  let _ ← versionOf file version s
  checkWritable file n s
  if n.head == some version then return s
  return s.modify file fun n => { n with head := some version, updatedAt := now }

/-- Copy an old version's content and media type into a new version on top of
the head. -/
def revert (file version vid : Id) (comment createdBy : Option String) (now : Time)
    (s : State) : Except Error State := do
  if s.idUsed vid then throw .idTaken
  if s.idBuried vid then throw .hardDeleted
  unless (comment.all validComment) && (createdBy.all validCreatedBy) do throw .invalidText
  let n ← fileNode file s
  let v ← versionOf file version s
  checkWritable file n s
  checkVersionLength file s
  -- cannot fail: every version's blob exists (`State.versionsValid`)
  let some blob := s.blobs.find? (·.hash == v.blob) | throw .notFound
  return addVersion file vid blob v.mediaType comment createdBy now s

/-! ### App properties

`container_properties` holds the app's own metadata. Setting a key replaces its
value; removing a key that is not set changes nothing. -/

def setProperty (key value : String) (s : State) : Except Error State := do
  unless validPropertyKey key do throw .invalidProperty
  unless validPropertyValue value do throw .invalidProperty
  return { s with properties := s.properties.filter (·.1 != key) ++ [(key, value)] }

def removeProperty (key : String) (s : State) : Except Error State :=
  return { s with properties := s.properties.filter (·.1 != key) }

end Amqhora
