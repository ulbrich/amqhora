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

/-- Whether the file's current version (its head) is sealed; `false` for a
file without content. -/
def headSealed (s : State) (file : Id) : Bool :=
  (((s.find? file).bind (·.head)).bind s.findVersion?).any (·.sealed)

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
@[checks] abbrev fileNode (file : Id) (s : State) : List Check :=
  [existsCheck "id" file s, fileCheck file s]

/-- `version` is a version of `file`. -/
@[checks] abbrev versionOf (file version : Id) (s : State) : List Check :=
  [⟨"version_id.exists", .notFound, (s.findVersion? version).isNone⟩,
   ⟨"version_id.of_file", .notFound, (s.findVersion? version).any (·.node != file)⟩]

/-- `version`, if it exists, is not in the version trash. -/
@[checks] abbrev versionNotInTrash (version : Id) (s : State) : Check :=
  ⟨"version_id.not_in_trash", .inTrash, (s.findVersion? version).any (·.deletedAt.isSome)⟩

/-- Last checks of every content change: the file is outside the trash and
writable. -/
@[checks] abbrev checkWritable (file : Id) (s : State) : List Check :=
  [⟨"id.not_in_trash", .inTrash, s.inTrash file⟩,
   ⟨"id.writable", .notWritable, (s.find? file).any (!·.isWritable)⟩]

/-- The string the next version of `file` would get must fit in 255 bytes. A
long branch chain is the only way to reach that, so it is checked last. -/
@[checks] abbrev checkVersionLength (file : Id) (s : State) : Check :=
  ⟨"version.length", .versionTooLong,
    (nextVersion s file (((s.find? file).bind (·.head)).bind s.findVersion?)).utf8ByteSize > maxVersionBytes⟩

/-- A comment of at most 64 KiB and an author of at most 1 KiB. -/
@[checks] abbrev textCheck (comment createdBy : Option String) : Check :=
  ⟨"text.valid", .invalidText, !((comment.all validComment) && (createdBy.all validCreatedBy))⟩

@[checks] abbrev writeAs.checks (sealed : Bool) (file vid : Id) (mediaType : String) (comment createdBy : Option String)
    (s : State) : List Check :=
  newIdChecks "new_version_id" vid s ++
  [⟨"media_type.valid", .invalidMediaType, !validMediaType mediaType⟩, textCheck comment createdBy] ++
  fileNode file s ++ checkWritable file s ++ requireKey sealed s ++ [checkVersionLength file s]

@[effects] abbrev writeAs.effect (sealed : Bool) (file vid : Id) (content : String) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : State :=
  match s.find? file with
  | some _ =>
    let size := content.utf8ByteSize
    let hash := if sealed then contentMac s.dataKey content else contentHash content
    let blob : Blob := { hash, size, chunks := chunkSizes s.chunkSize size, sealed, content }
    prune file (addVersion file vid blob mediaType comment createdBy now s)
  | none => s

/-- Write new content: a new version on top of the head. If `sealed`, the
content, comment and author are sealed, and so are the file's previews. The
operations choose `sealed` with a `Sealing`. -/
def writeAs (sealed : Bool) (file vid : Id) (content : String) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : Except Error State :=
  runChecks (writeAs.checks sealed file vid mediaType comment createdBy s) fun _ =>
    writeAs.effect sealed file vid content mediaType comment createdBy now s

/-- Write new content, sealed as `sealing` says: by default like the file's
current version, so that writing over sealed content needs the key
(`container.unlocked`). -/
def write (file vid : Id) (content : String) (mediaType : String)
    (comment createdBy : Option String) (sealing : Sealing) (now : Time) (s : State) : Except Error State :=
  writeAs (sealing.resolve (s.headSealed file)) file vid content mediaType comment createdBy now s

/-- The checks of `createFile`, then those of `write` on the new file, named
`write.…`. -/
@[checks] abbrev createFileWithContent.checks (id parent : Id) (name : String) (nameSealed : Bool) (vid : Id)
    (mediaType : String) (comment createdBy : Option String) (sealed : Bool) (now : Time) (s : State) :
    List Check :=
  createNode.checks id parent name nameSealed s ++
    (writeAs.checks sealed id vid mediaType comment createdBy
      (createNode.effect .file id parent name nameSealed now s)).map fun c => { c with name := "write." ++ c.name }

/-- Create a file and write its first version in one step: `createNode`, then
`writeAs` on the new file, at the same `now`. `nameSealed` seals the name (as
`createSealed`), `sealed` the content, comment and author. A new file has no
current version, so `Sealing.likeCurrent` writes it plain (`Op.apply` passes
`sealing.resolve false`).
The checks are those of `createFile`, then those of `write`, each in its own
order; the first that fails wins and nothing changes. On success the file's
head is its version `1`. -/
def createFileWithContent (id parent : Id) (name : String) (nameSealed : Bool) (vid : Id)
    (content mediaType : String) (comment createdBy : Option String) (sealed : Bool) (now : Time)
    (s : State) : Except Error State :=
  runChecks (createFileWithContent.checks id parent name nameSealed vid mediaType comment createdBy sealed now s)
    fun _ => writeAs.effect sealed id vid content mediaType comment createdBy now
      (createNode.effect .file id parent name nameSealed now s)

@[checks] abbrev setHead.checks (file version : Id) (s : State) : List Check :=
  fileNode file s ++ versionOf file version s ++ checkWritable file s ++
  [versionNotInTrash version s]

/-- Make an older version the current one. The next write starts a branch
from it. A version in the trash cannot become the head. Setting the version
that already is the head changes nothing. -/
def setHead (file version : Id) (now : Time) (s : State) : Except Error State :=
  runChecks (setHead.checks file version s) fun _ =>
    match s.find? file, s.findVersion? version with
    | some n, some _ =>
      if n.head == some version then s else s.modify file fun n => { n with head := some version, updatedAt := now }
    | none, _ => s
    | some _, none => s

/-- The content of version `version`, if its blob is there. -/
def blobOf (s : State) (v : Version) : Option Blob := s.blobs.find? (·.hash == v.blob)

/-- Whether the version `revert` adds is sealed: as `sealing` says, where like
the current version means sealed if the head or the old version is, so that
reverting never unseals content unless asked to. -/
def revertSealed (sealing : Sealing) (file version : Id) (s : State) : Bool :=
  sealing.resolve (s.headSealed file || (s.findVersion? version).any (·.sealed))

@[checks] abbrev revert.checks (file version vid : Id) (comment createdBy : Option String) (sealing : Sealing)
    (s : State) : List Check :=
  newIdChecks "new_version_id" vid s ++ [textCheck comment createdBy] ++
  fileNode file s ++ versionOf file version s ++ checkWritable file s ++
  requireKey ((s.findVersion? version).any (·.sealed) || revertSealed sealing file version s) s ++
  [checkVersionLength file s,
  -- cannot fail: every version's blob exists (`State.versionsValid`)
  ⟨"version_id.content", .notFound, (s.findVersion? version).any fun v => (blobOf s v).isNone⟩]

/-- Copy an old version's content and media type into a new version on top of
the head, sealed as `revertSealed` says. The old version may be in the trash.
Reading a sealed version or sealing the copy needs the key. The content is
stored as `writeAs` stores it, under its content hash or, sealed, its MAC:
a copy in the old version's form has the old blob's hash and shares it; a
copy in the other form is a blob of its own. -/
def revert (file version vid : Id) (comment createdBy : Option String) (sealing : Sealing) (now : Time)
    (s : State) : Except Error State :=
  runChecks (revert.checks file version vid comment createdBy sealing s) fun _ =>
    match s.find? file, s.findVersion? version with
    | some _, some v =>
      match blobOf s v with
      | some blob =>
        writeAs.effect (revertSealed sealing file version s) file vid blob.content v.mediaType comment createdBy now s
      | none => s
    | none, _ => s
    | some _, none => s

/-! ### Reading content

Reading changes nothing, so it is a query, not an `Op`. -/

/-- The version a read reads: `version`, or else the file's head. -/
def readTarget (file : Id) (version : Option Id) (s : State) : Option Id :=
  match version with
  | some v => some v
  | none => (s.find? file).bind (·.head)

/-- `versionOf` for the version a read reads, if there is one: a file without
content has none, and reads as empty. -/
@[checks] abbrev readContent.checks (file : Id) (version : Option Id) (s : State) : List Check :=
  fileNode file s ++
  Check.onlyIf (readTarget file version s).isSome (versionOf file ((readTarget file version s).getD file) s) ++
  [-- cannot fail: every version's blob exists (`State.versionsValid`)
   ⟨"version_id.content", .notFound, (readTarget file version s).any fun i =>
     (s.findVersion? i).any fun v => (blobOf s v).isNone⟩,
   ⟨"container.unlocked", .locked, (readTarget file version s).any fun i =>
     (s.findVersion? i).any fun v => (blobOf s v).any fun b => b.sealed && !s.unlocked⟩]

/-- The bytes of a file's current version, or of `version`. A file without
content reads as empty. Sealed content needs the key; a version in the
version trash, or of a file in the trash, can be read. -/
def readContent (file : Id) (version : Option Id) (s : State) : Except Error (List UInt8) :=
  runChecks (readContent.checks file version s) fun _ =>
    match (readTarget file version s).bind s.findVersion? with
    | some v => ((blobOf s v).map (·.content.toUTF8.toList)).getD []
    | none => []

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
    Except Error (Option (List UInt8)) :=
  (readContent file version s).map (byteRange · start stop)

/-! ### App properties

`container_properties` holds the app's own metadata. Setting a key replaces its
value; removing a key that is not set changes nothing. -/

@[checks] abbrev setProperty.checks (key value : String) : List Check :=
  [⟨"key.valid", .invalidProperty, !validPropertyKey key⟩,
   ⟨"value.valid", .invalidProperty, !validPropertyValue value⟩]

def setProperty (key value : String) (s : State) : Except Error State :=
  runChecks (setProperty.checks key value) fun _ =>
    { s with properties := s.properties.filter (·.1 != key) ++ [(key, value)] }

def removeProperty (key : String) (s : State) : Except Error State :=
  runChecks [] fun _ => { s with properties := s.properties.filter (·.1 != key) }

end Amqhora
