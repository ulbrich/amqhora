/-
Amqhora specification: file content and versions.

`write` adds a version as a child of the file's current version (its head);
`setHead` goes back to an older version, so that the next write starts a new
branch; `revert` copies an old version's content into a new version on top of
the head. A version's content and description never change (sealing stores the
same content sealed). Content is stored
once per SHA-256 hash and split into chunks of `meta.chunk_size` bytes.

After every `write` and `revert`, pruning hard-deletes the versions that the
file's `keepCopies` no longer keeps (`prune`).
-/
import Amqhora.Tree
import Amqhora.Hmac

namespace Amqhora

namespace State

def findVersion? (s : State) (id : Id) : Option Version :=
  s.versions.find? (·.id == id)

def versionsOf (s : State) (file : Id) : List Version :=
  s.versions.filter (·.node == file)

/-- Every version string `file` has used: its versions' and those of its
hard-deleted versions. A string is never given out twice. -/
def usedVersions (s : State) (file : Id) : List String :=
  (s.versionsOf file).map (·.version) ++
    (s.versionTombstones.filter (·.node == file)).map (·.version)

/-- The nearest of `p` and its ancestors that is not in `ids`, following at
most `fuel` parent links. -/
def survivingParent (s : State) (ids : List Id) : Nat → Option Id → Option Id
  | 0, p => p
  | _, none => none
  | fuel + 1, some p =>
    if ids.contains p then s.survivingParent ids fuel ((s.findVersion? p).bind (·.parent))
    else some p

/-- Hard-delete versions: they leave tombstones, and their children move up to
the nearest ancestor that stays. -/
def removeVersions (s : State) (ids : List Id) : State :=
  { s with
    versions := (s.versions.filter (fun v => !ids.contains v.id)).map fun v =>
      { v with parent := s.survivingParent ids s.versions.length v.parent },
    versionTombstones := s.versionTombstones ++
      (s.versions.filter (fun v => ids.contains v.id)).map Version.tombstone,
    signatures := s.signatures.filter (·.version.all (!ids.contains ·)) }

/-- Whether a signature covers the version. Signed versions are never pruned. -/
def isSigned (s : State) (version : Id) : Bool :=
  s.signatures.any (·.version == some version)

/-- The versions above `p` that are not soft-deleted, nearest first, following
at most `fuel` parent links. -/
def liveAncestors (s : State) : Nat → Option Id → List Id
  | 0, _ => []
  | _, none => []
  | fuel + 1, some p =>
    match s.findVersion? p with
    | none => []
    | some v => (if v.deletedAt.isNone then [v.id] else []) ++ s.liveAncestors fuel v.parent

/-- A branch tip: a version that is not soft-deleted and has no descendant
that is not soft-deleted (the schema's view `version_tips`). -/
def isTip (s : State) (v : Version) : Bool :=
  v.deletedAt.isNone &&
    !s.versions.any fun w => w.deletedAt.isNone && (s.liveAncestors s.versions.length w.parent).contains v.id

/-- The versions of `file` that pruning removes. `keepCopies = none` keeps
every version. Otherwise the head, every branch tip and every signed version
stay, the head and the tips each with up to `keepCopies` versions above it that
are not soft-deleted. Soft-deleted versions neither count nor go: they wait for
`emptyTrash`. -/
def pruned (s : State) (file : Id) : List Id :=
  match s.find? file with
  | none => []
  | some n =>
    match n.keepCopies with
    | none => []
    | some k =>
      let live := (s.versionsOf file).filter (·.deletedAt.isNone)
      let anchors := live.filter fun v => s.isTip v || n.head == some v.id
      let kept := anchors.flatMap fun a => a.id :: (s.liveAncestors s.versions.length a.parent).take k
      (live.filter fun v => !kept.contains v.id && !s.isSigned v.id).map (·.id)

end State

/-- Remove the versions of `file` that its `keepCopies` no longer keeps. -/
def prune (file : Id) (s : State) : State := s.removeVersions (s.pruned file)

/-- `3` → `4`, `2.1.1` → `2.1.2`. -/
def incrementLast (v : String) : String :=
  -- version strings are never empty and consist of numbers (`versionsValid`)
  let parts := v.splitOn "."
  ".".intercalate (parts.dropLast ++ [toString ((parts.getLast!).toNat! + 1)])

/-- The version string of a new child of `parent` (none: the file's first version).

* The first version is `1`.
* A child of a version without children increases the last number.
* Otherwise, or if the file ever used that string (also a hard-deleted
  version), the child starts branch `b` of its parent: `p.b.1`, with the
  smallest `b` that no string of the file uses yet. Such a `b` exists among the
  first `used.length + 1` numbers (pigeonhole), so the `getD` never applies. -/
def nextVersion (s : State) (file : Id) (parent : Option Version) : String :=
  let used := s.usedVersions file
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

/-- Seal the previews of `node`: once some of its content is sealed, its
previews are too. -/
def State.sealPreviews (s : State) (node : Id) : State :=
  { s with previews := s.previews.map fun p => if p.node == node then { p with sealed := true } else p }

/-- Add a version on top of the file's head and make it the head. The checks
are done by the callers. -/
def addVersion (file vid : Id) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : State :=
  let head := (s.find? file).bind (·.head)
  let parent := head.bind s.findVersion?
  let v : Version := {
    id := vid, node := file, parent := head, version := nextVersion s file parent,
    blob := blob.hash, mediaType, comment := nonEmpty comment, createdBy := nonEmpty createdBy,
    createdAt := now, deletedAt := none, sealed := blob.sealed }
  let s' := s.modify file fun n => { n with head := some vid, updatedAt := now }
  { s' with
    versions := s.versions ++ [v],
    blobs := if s.blobs.any (·.hash == blob.hash) then s.blobs else s.blobs ++ [blob],
    previews := if blob.sealed then (s.sealPreviews file).previews else s.previews }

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

/-- Write new content: a new version on top of the head. If `sealed`, the
content, comment and author are sealed, and so are the file's previews. -/
def writeAs (sealed : Bool) (file vid : Id) (content : String) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : Except Error State := do
  if s.idUsed vid then throw .idTaken
  if s.idBuried vid then throw .hardDeleted
  unless validMediaType mediaType do throw .invalidMediaType
  unless (comment.all validComment) && (createdBy.all validCreatedBy) do throw .invalidText
  let n ← fileNode file s
  checkWritable file n s
  if sealed then requireKey s
  checkVersionLength file s
  let size := content.utf8ByteSize
  let hash := if sealed then contentMac s.dataKey content else contentHash content
  let blob : Blob := { hash, size, chunks := chunkSizes s.chunkSize size, sealed, content }
  return prune file (addVersion file vid blob mediaType comment createdBy now s)

def write (file vid : Id) (content : String) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : Except Error State :=
  writeAs false file vid content mediaType comment createdBy now s

/-- Create a file and write its first version in one step: `createNode`, then
`writeAs` on the new file, at the same `now`. `nameSealed` seals the name (as
`createSealed`), `sealed` the content, comment and author (as `writeSealed`).
The checks are those of `createFile`, then those of `write`, each in its own
order; the first that fails wins and nothing changes. On success the file's
head is its version `1`. -/
def createFileWithContent (id parent : Id) (name : String) (nameSealed : Bool) (vid : Id)
    (content mediaType : String) (comment createdBy : Option String) (sealed : Bool) (now : Time)
    (s : State) : Except Error State := do
  let s1 ← createNode .file id parent name nameSealed now s
  writeAs sealed id vid content mediaType comment createdBy now s1

/-- Make an older version the current one. The next write starts a branch
from it. A version in the trash cannot become the head. Setting the version
that already is the head changes nothing. -/
def setHead (file version : Id) (now : Time) (s : State) : Except Error State := do
  let n ← fileNode file s
  let v ← versionOf file version s
  checkWritable file n s
  if v.deletedAt.isSome then throw .inTrash
  if n.head == some version then return s
  return s.modify file fun n => { n with head := some version, updatedAt := now }

/-- Copy an old version's content and media type into a new version on top of
the head. The old version may be in the trash. A sealed version's copy is
sealed too, so it needs the key. -/
def revert (file version vid : Id) (comment createdBy : Option String) (now : Time)
    (s : State) : Except Error State := do
  if s.idUsed vid then throw .idTaken
  if s.idBuried vid then throw .hardDeleted
  unless (comment.all validComment) && (createdBy.all validCreatedBy) do throw .invalidText
  let n ← fileNode file s
  let v ← versionOf file version s
  checkWritable file n s
  if v.sealed then requireKey s
  checkVersionLength file s
  -- cannot fail: every version's blob exists (`State.versionsValid`)
  let some blob := s.blobs.find? (·.hash == v.blob) | throw .notFound
  return prune file (addVersion file vid blob v.mediaType comment createdBy now s)

/-! ### Reading content

Reading changes nothing, so it is a query, not an `Op`. -/

/-- The bytes of a file's current version, or of `version`. A file without
content reads as empty. Sealed content needs the key; a version in the
version trash, or of a file in the trash, can be read. -/
def readContent (file : Id) (version : Option Id) (s : State) : Except Error (List UInt8) := do
  let n ← fileNode file s
  let some id := (match version with | some v => some v | none => n.head) | return []
  let v ← versionOf file id s
  -- cannot fail: every version's blob exists (`State.versionsValid`)
  let some blob := s.blobs.find? (·.hash == v.blob) | throw .notFound
  if blob.sealed && !s.unlocked then throw .locked
  return blob.content.toUTF8.toList

/-- The bytes from `start` up to, not including, `stop` (`none`: the end).
`none` if the range is not within the content: `start` must be between 0 and
the size, `stop` between `start` and the size. The libraries report that with
their invalid-argument error, not with a code of SPECIFICATION 3.2; the conformance
tests call it `INVALID_RANGE`. -/
def byteRange (bytes : List UInt8) (start : Int) (stop : Option Int) : Option (List UInt8) :=
  let size : Int := bytes.length
  let stop := stop.getD size
  if start < 0 || start > size || stop < start || stop > size then none
  else some ((bytes.drop start.toNat).take (stop - start).toNat)

/-- A byte range of a file's current version, or of `version`: the checks of
`readContent` first, then the range (`none` if it is not within the content). -/
def readRange (file : Id) (version : Option Id) (start : Int) (stop : Option Int) (s : State) :
    Except Error (Option (List UInt8)) := do
  return byteRange (← readContent file version s) start stop

theorem byteRange_whole (bytes : List UInt8) : byteRange bytes 0 none = some bytes := by
  simp [byteRange]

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
