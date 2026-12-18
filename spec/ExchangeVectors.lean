/-
Generates `conformance/exchange.json`: import of ZIP files and SQLite
Archives, export to ZIP, SQLite Archive and a folder (SPECIFICATION 2.13).

Exchange is outside the model's operations, but an import is a sequence of
them: per entry in archive order, `create_folder` for every folder of its
path that does not exist yet, then `create_file` and `write` with the
entry's content. With `update_existing`, a file entry whose name a file
holds is a `write` of that file instead. The generator builds each archive byte by byte, decides
from SPECIFICATION 2.13 where it is damaged, and runs the model's operations for
the rest; the expected state is the model's. Export cases list what the
archive must hold, as SPECIFICATION 2.13 says (names, sizes, CRC-32, times), and
import the archive again.

`Vectors.lean` calls `generate` with its canonical dump and step encoding.
-/
import Amqhora
import Lean.Data.Json
import Vectors.Json

open Lean (Json ToJson toJson)
open Amqhora

namespace ExchangeVectors

/-! ### Bytes, CRC-32, Adler-32 -/

abbrev Bytes := List UInt8

def u16 (n : Nat) : Bytes := [(n % 256).toUInt8, (n / 256 % 256).toUInt8]
def u32 (n : Nat) : Bytes := u16 (n % 65536) ++ u16 (n / 65536 % 65536)
def u32be (n : Nat) : Bytes := (u32 n).reverse
def utf8 (s : String) : Bytes := s.toUTF8.toList

def crcTable : Array UInt32 := Id.run do
  let mut t : Array UInt32 := #[]
  for n in [0:256] do
    let mut c : UInt32 := n.toUInt32
    for _ in [0:8] do
      c := if c &&& 1 != 0 then (0xEDB88320 : UInt32) ^^^ (c >>> 1) else c >>> 1
    t := t.push c
  return t

/-- The CRC-32 of ZIP (ISO 3309, reflected, polynomial 0xEDB88320). -/
def crc32 (data : Bytes) : Nat :=
  let c := data.foldl (fun (c : UInt32) b => crcTable[((c ^^^ b.toUInt32) &&& 0xff).toNat]! ^^^ (c >>> 8))
    0xFFFFFFFF
  (c ^^^ 0xFFFFFFFF).toNat

/-- The Adler-32 checksum that ends a zlib stream (RFC 1950). -/
def adler32 (data : Bytes) : Nat :=
  let (a, b) := data.foldl (fun (a, b) x => let a := (a + x.toNat) % 65521; (a, (b + a) % 65521)) (1, 0)
  b * 65536 + a

/-! ### Deflate (RFC 1951), written by hand

Stored blocks, and blocks with the fixed Huffman codes: literals, lengths 3
to 10 and distances 1 to 4, none of which take extra bits. -/

/-- A stored block (BTYPE 00) at a byte boundary. -/
def storedBlock (final : Bool) (data : Bytes) : Bytes :=
  [if final then 1 else 0] ++ u16 data.length ++ u16 (65535 - data.length) ++ data

inductive Sym where
  | lit (b : UInt8)
  /-- A back-reference: length 3 to 10, distance 1 to 4. -/
  | copy (len dist : Nat)

/-- `n` bits of `v`, least significant first (header fields). -/
def lsb (v n : Nat) : List Bool := (List.range n).map fun i => v / 2 ^ i % 2 == 1
/-- `n` bits of `v`, most significant first (Huffman codes). -/
def msb (v n : Nat) : List Bool := (lsb v n).reverse

/-- The fixed Huffman code of a literal/length symbol (RFC 1951, 3.2.6). -/
def litLen (v : Nat) : List Bool :=
  if v < 144 then msb (0x30 + v) 8
  else if v < 256 then msb (0x190 + v - 144) 9
  else if v < 280 then msb (v - 256) 7
  else msb (0xC0 + v - 280) 8

def symBits : Sym → List Bool
  | .lit b => litLen b.toNat
  | .copy len dist => litLen (257 + len - 3) ++ msb (dist - 1) 5

/-- Bits to bytes, the first bit the least significant; the last byte is
filled with `pad`. -/
def pack (bits : List Bool) (pad : Bool) : Bytes :=
  let padded := bits ++ List.replicate ((8 - bits.length % 8) % 8) pad
  (List.range (padded.length / 8)).map fun i =>
    ((List.range 8).foldl (fun acc j => acc + if padded[8 * i + j]! then 2 ^ j else 0) 0).toUInt8

/-- One block with the fixed codes (BTYPE 01); without `eob` it lacks the
end-of-block code, and the last byte is filled with ones, which start no
complete code. -/
def fixedBlock (final : Bool) (syms : List Sym) (eob : Bool := true) : Bytes :=
  pack ([final, true, false] ++ syms.flatMap symBits ++ (if eob then litLen 256 else [])) (!eob)

def lits (s : String) : List Sym := (utf8 s).map .lit

/-- A zlib stream (RFC 1950) around raw deflate data of `content`. -/
def zlibOf (deflate : Bytes) (content : Bytes) : Bytes := [0x78, 0x01] ++ deflate ++ u32be (adler32 content)

/-! ### ZIP files -/

/-- One entry: its central directory record and, unless it shares another's,
its local header and data. `none` in a local field means "as in the
directory". -/
structure Entry where
  name : Bytes
  flags : Nat := 0
  method : Nat := 0
  data : Bytes := []
  crc : Nat := 0
  csize : Nat := 0
  usize : Nat := 0
  localName : Option Bytes := none
  localFlags : Option Nat := none
  localMethod : Option Nat := none
  localCrc : Option Nat := none
  localCsize : Option Nat := none
  localUsize : Option Nat := none
  localExtra : Bytes := []
  /-- The extra field length the local header declares, if not its own. -/
  localExtraLength : Option Nat := none
  centralExtra : Bytes := []
  /-- Bytes after the data, such as a data descriptor. -/
  after : Bytes := []
  /-- Points to the local header of entry `k` instead of having its own. -/
  sharesWith : Option Nat := none
  /-- Added to the true offset in the directory. -/
  offsetDelta : Nat := 0
  deriving Inhabited

def storedBytes (name : Bytes) (c : Bytes) : Entry :=
  { name, data := c, crc := crc32 c, csize := c.length, usize := c.length }

def stored (name content : String) : Entry := storedBytes (utf8 name) (utf8 content)

/-- A deflated entry whose data is `stream`. -/
def deflated (name content : String) (stream : Bytes) : Entry :=
  let c := utf8 content
  { name := utf8 name, method := 8, data := stream, crc := crc32 c, csize := stream.length, usize := c.length }

/-- A directory entry; `name` ends with `/`. -/
def dirEntry (name : String) : Entry := { name := utf8 name }

/-- What surrounds the entries. -/
structure Layout where
  before : Bytes := []
  /-- Between the directory and the end record. -/
  between : Bytes := []
  comment : Bytes := []
  commentLength : Option Nat := none
  after : Bytes := []
  count : Option Nat := none
  /-- Bytes inside the directory after the record of entry `k`, counted in
  its size. -/
  centralJunk : List (Nat × Bytes) := []
  /-- Bytes cut from the end of the file. -/
  cut : Nat := 0

/-- MS-DOS time and date of the local headers and the directory: 1980-01-01. -/
def dosDay : Nat := 0x21

def zipFile (es : List Entry) (l : Layout := {}) : Bytes := Id.run do
  let mut out : Bytes := l.before
  let mut offsets : Array Nat := #[]
  for e in es do
    match e.sharesWith with
    | some k => offsets := offsets.push offsets[k]!
    | none =>
      offsets := offsets.push out.length
      let name := e.localName.getD e.name
      out := out ++ u32 0x04034b50 ++ u16 20 ++ u16 (e.localFlags.getD e.flags) ++ u16 (e.localMethod.getD e.method) ++
        u16 0 ++ u16 dosDay ++
        u32 (e.localCrc.getD e.crc) ++ u32 (e.localCsize.getD e.csize) ++ u32 (e.localUsize.getD e.usize) ++
        u16 name.length ++ u16 (e.localExtraLength.getD e.localExtra.length) ++ name ++ e.localExtra ++ e.data ++ e.after
  let start := out.length
  let mut central : Bytes := []
  for i in [0:es.length] do
    let e := es[i]!
    central := central ++ u32 0x02014b50 ++ u16 20 ++ u16 20 ++ u16 e.flags ++ u16 e.method ++ u16 0 ++
      u16 dosDay ++ u32 e.crc ++ u32 e.csize ++ u32 e.usize ++ u16 e.name.length ++ u16 e.centralExtra.length ++
      u16 0 ++ u16 0 ++ u16 0 ++ u32 0 ++ u32 (offsets[i]! + e.offsetDelta) ++ e.name ++ e.centralExtra ++
      ((l.centralJunk.filter (·.1 == i)).flatMap (·.2))
  let n := l.count.getD es.length
  let all := out ++ central ++ l.between ++ u32 0x06054b50 ++ u16 0 ++ u16 0 ++ u16 n ++ u16 n ++
    u32 central.length ++ u32 start ++ u16 (l.commentLength.getD l.comment.length) ++ l.comment ++ l.after
  return all.take (all.length - l.cut)

/-! ### What an import does, by the model -/

/-- An entry as the reader sees it: its path without the trailing `/` of a
folder, decoded; content (text, so that the model can write it) and whether
reading it fails (a CRC-32 that does not match, bad deflate data). -/
structure Item where
  path : String
  dir : Bool := false
  content : String := ""
  damaged : Bool := false

/-- The code the runners report for a damaged or unsupported archive. -/
def damagedCode : String := "DAMAGED_ARCHIVE"
/-- The code the runners report when a folder export refuses a name. -/
def unportableCode : String := "UNPORTABLE_NAME"

def mediaType : String := "application/octet-stream"

def liveFolder? (s : State) (parent : Id) (name : String) : Option Id :=
  (s.nodes.find? fun n => n.parent == some parent && n.kind == .folder && n.deletedAt.isNone && n.name == name).map
    (·.id)

/-- The file named `name` in `parent`, if it is not soft-deleted. -/
def liveFile? (s : State) (parent : Id) (name : String) : Option Id :=
  (s.nodes.find? fun n => n.parent == some parent && n.kind == .file && n.deletedAt.isNone && n.name == name).map
    (·.id)

def lift (r : Except Error State) : Except String State :=
  match r with
  | .ok s => .ok s
  | .error e => .error e.code

/-- The options of an import (SPECIFICATION 2.13). -/
structure ImportOpts where
  /-- Seal the names of what the import creates, and the content of every
  version it writes. -/
  sealed : Bool := false
  /-- A file entry whose name a file (not soft-deleted) in its folder holds
  gives that file a new version instead of failing with `NAME_TAKEN`. -/
  updateExisting : Bool := false
  /-- How the content of every version the import writes is sealed, unless
  `sealed`. -/
  sealing : Sealing := .likeCurrent
  comment : Option String := none
  createdBy : Option String := none
  /-- What the app's media-type callback gives every file; `none`: no callback. -/
  mediaType : Option String := none

/-- The sealing of every version an import writes: `sealed` seals it. -/
def ImportOpts.contentSealing (o : ImportOpts) : Sealing := if o.sealed then .sealed else o.sealing

/-- What an import checks before it looks up a file entry's name with
`update_existing`: the checks of `create_file` that come before its name
check (`name.free`), without those of the new ID, as an update draws none.
Comparing a plain name with a sealed one needs the key. `create_file`
repeats these checks when the name is not a file's, so they fail as they
would without `update_existing`. -/
def lookupChecks (parent : Id) (name : String) (sealed : Bool) (s : State) : List Check :=
  [⟨"name.valid", .invalidName, !validName name⟩] ++ folderChecks "parent" parent s ++
    [⟨"parent.not_in_trash", .inTrash, s.inTrash parent⟩] ++
    requireKey (sealed || s.mixedNames parent sealed rootId) s

/-- Import `items` into `into` as SPECIFICATION 2.13 says, taking IDs from `ids`;
`directory`: the archive's directory is damaged, `whole`: what it declares
as a whole is. Per file entry: the lookup's checks (with
`update_existing`), then `create_file` unless the name is a file's, then
the entry's content (damaged or not), then `write` of the file with the
import's sealing, comment, author and media type. A new file has no
current version, so like the current version writes it plain. The new
state and the number of files created or updated, or the code. -/
def runImport (s0 : State) (into now : Nat) (ids : List Id) (items : List Item) (directory whole : Bool)
    (o : ImportOpts := {}) : Except String (State × Nat) := do
  if directory then throw damagedCode
  let some top := s0.find? into | throw Error.notFound.code
  if top.kind == .file then throw Error.notAFolder.code
  if whole then throw damagedCode
  let mut s := s0
  let mut ids := ids
  let mut files := 0
  for item in items do
    let parts := item.path.splitOn "/"
    let folders := if item.dir then parts else parts.dropLast
    let mut parent := into
    let mut k := 0
    for name in folders do
      -- one leading `/` names the target itself
      unless k == 0 && name.isEmpty do
        match liveFolder? s parent name with
        | some id => parent := id
        | none =>
          let id := ids.head!
          ids := ids.tail
          s ← lift (createNode .folder id parent name o.sealed now s)
          parent := id
      k := k + 1
    unless item.dir do
      let name := parts.getLast!
      let mut existing : Option Id := none
      if o.updateExisting then
        s ← lift (runChecks (lookupChecks parent name o.sealed s) fun _ => s)
        existing := liveFile? s parent name
      let mut file := 0
      match existing with
      | some f => file := f
      | none =>
        file := ids.head!
        ids := ids.tail
        s ← lift (createNode .file file parent name o.sealed now s)
      if item.damaged then throw damagedCode
      let vid := ids.head!
      ids := ids.tail
      s ← lift (write file vid item.content (o.mediaType.getD mediaType) o.comment o.createdBy o.contentSealing now s)
      files := files + 1
  return (s, files)

/-! ### What an export writes, by the model -/

structure Exported where
  path : String
  folder : Bool
  /-- The file's current content; `none` for a folder or a file without content. -/
  content : Option String
  /-- The current version's time; for a folder or a file without content, the
  node's `updatedAt` (SPECIFICATION 2.13). -/
  time : Time
  /-- Whether its name or content is sealed, so that it needs the key. -/
  sealed : Bool := false

def bytesLt (a b : Bytes) : Bool :=
  match a, b with
  | [], [] => false
  | [], _ => true
  | _, [] => false
  | x :: xs, y :: ys => x < y || (x == y && bytesLt xs ys)

/-- The live children of a folder by the bytes of their names. -/
def liveChildren (s : State) (id : Id) : List Node :=
  (s.nodes.filter fun n => n.parent == some id && n.deletedAt.isNone).toArray.qsort
    (fun a b => bytesLt (utf8 a.name) (utf8 b.name)) |>.toList

/-- Everything below `id` that is not in the trash, each folder before what is
inside it, a folder's entries by the bytes of their names. -/
def exportItems (s : State) (id : Id) : Nat → String → List Exported
  | 0, _ => []
  | fuel + 1, pre => (liveChildren s id).flatMap fun n =>
    let path := pre ++ n.name
    if n.kind == .file then
      let head := n.head.bind fun h => s.versions.find? (·.id == h)
      let content := head.bind fun v => (s.blobs.find? (·.hash == v.blob)).map (·.content)
      [{ path, folder := false, content, time := (head.map (·.createdAt)).getD n.updatedAt,
         sealed := n.nameSealed || head.any (·.sealed) }]
    else
      { path, folder := true, content := none, time := n.updatedAt, sealed := n.nameSealed } ::
        exportItems s n.id fuel (path ++ "/")

/-- The proleptic Gregorian date of a day count since 1970-01-01. -/
def civil (days : Nat) : Nat × Nat × Nat :=
  let z := days + 719468
  let era := z / 146097
  let doe := z - era * 146097
  let yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp := (5 * doy + 2) / 153
  let d := doy - (153 * mp + 2) / 5 + 1
  let m := if mp < 10 then mp + 3 else mp - 9
  (yoe + era * 400 + (if m ≤ 2 then 1 else 0), m, d)

/-- MS-DOS date and time in UTC; 1980 to 2107, earlier times its first
moment, later ones its last. -/
def dosTime (ms : Nat) : Nat × Nat :=
  let secs := ms / 1000
  let (y, m, d) := civil (secs / 86400)
  if y < 1980 then ((1 <<< 5) ||| 1, 0)
  else if y > 2107 then ((127 <<< 9) ||| (12 <<< 5) ||| 31, (23 <<< 11) ||| (59 <<< 5) ||| 29)
  else
    let t := secs % 86400
    (((y - 1980) <<< 9) ||| (m <<< 5) ||| d, ((t / 3600) <<< 11) ||| ((t / 60 % 60) <<< 5) ||| (t % 60 / 2))

def zipEntryJson (e : Exported) : Json :=
  let c := utf8 (e.content.getD "")
  let (date, time) := dosTime e.time
  Json.mkObj [("name", toJson (if e.folder then e.path ++ "/" else e.path)), ("folder", toJson e.folder),
    ("size", toJson c.length), ("crc32", toJson (crc32 c)), ("dos_date", toJson date), ("dos_time", toJson time),
    ("unix_time", toJson (e.time / 1000 % 2 ^ 32))]

def sqlarEntryJson (e : Exported) : Json :=
  Json.mkObj [("name", toJson e.path), ("folder", toJson e.folder),
    ("size", if e.folder then Json.null else toJson (utf8 (e.content.getD "")).length),
    ("mtime", toJson (e.time / 1000))]

/-- What importing an export gives: a folder's in the order SPECIFICATION 2.13 gives
for folders, an SQLite Archive's by name. -/
def importedItems (fmt : String) (es : List Exported) : List Item :=
  let items := es.map fun e => { path := e.path, dir := e.folder, content := e.content.getD "" : Item }
  if fmt == "sqlar" then (items.toArray.qsort fun a b => bytesLt (utf8 a.path) (utf8 b.path)).toList else items

/-! #### Portable names (folder export) -/

/-- The simple lowercase mapping (UnicodeData.txt field 13) of the characters
the cases use; `none` for one this table lacks, which fails the generator. -/
def simpleLower (c : Char) : Option Char :=
  if c.toNat < 128 then some c.toLower
  else match c.toNat with
    | 0x130 => some 'i'
    | 0x212A => some 'k'
    | 0xC4 => some 'ä'
    | 0xDC => some 'ü'
    | 0xE4 | 0xE9 | 0xEF | 0xF6 | 0xFC | 0x3C3 | 0x3C2 | 0x2713 => some c
    | 0x3A3 => some 'σ'
    | _ => none

def lowerName (s : String) : Except String String :=
  String.ofList <$> s.toList.mapM fun c => match simpleLower c with
    | some l => Except.ok l
    | none => Except.error s!"simpleLower lacks U+{String.ofList (Nat.toDigits 16 c.toNat)}"

def reservedNames : List String :=
  ["con", "prn", "aux", "nul"] ++ (List.range 9).flatMap fun i => [s!"com{i + 1}", s!"lpt{i + 1}"]

def portable (name : String) : Bool :=
  !name.toList.any ("\\:*?\"<>|".toList.contains ·) && !name.endsWith "." && !name.endsWith " " &&
    !reservedNames.contains (((name.splitOn ".").headD "").map Char.toLower)

/-- Whether a folder export refuses the names: one not portable, or two in
one folder that differ only in case. -/
def unportable (es : List Exported) : Except String Bool := do
  let mut seen : List String := []
  for e in es do
    let name := (e.path.splitOn "/").getLast!
    unless portable name do return true
    let key ← lowerName e.path
    if seen.contains key then return true
    seen := key :: seen
  return false

/-! ### Cases -/

/-- What a hand-made folder for a folder import holds at a path. -/
inductive FsKind where
  | file (content : String)
  | folder
  /-- A symbolic link to `target`; an import skips it. -/
  | link (target : String)

structure FsEntry where
  path : String
  kind : FsKind

/-- The parent path of a path (`""` at the top). -/
def parentPath (path : String) : String := "/".intercalate (path.splitOn "/").dropLast

/-- The entries a folder import reads, in its order (SPECIFICATION 2.13): each
folder before what is inside it, a folder's entries by the bytes of their
names; links are skipped. -/
def fsItems (es : List FsEntry) : Nat → String → List Item
  | 0, _ => []
  | fuel + 1, pre =>
    let here := (es.filter (parentPath ·.path == pre)).toArray.qsort
      (fun a b => bytesLt (utf8 a.path) (utf8 b.path)) |>.toList
    here.flatMap fun e => match e.kind with
      | .file content => [{ path := e.path, content : Item }]
      | .folder => { path := e.path, dir := true : Item } :: fsItems es fuel e.path
      | .link _ => []

def fsEntryJson (e : FsEntry) : Json :=
  match e.kind with
  | .file content => Json.mkObj [("path", toJson e.path), ("content", toJson content)]
  | .folder => Json.mkObj [("path", toJson e.path), ("folder", toJson true)]
  | .link target => Json.mkObj [("path", toJson e.path), ("link", toJson target)]

/-- The code the runners report when an export would need ZIP64. -/
def tooLargeCode : String := "TOO_LARGE_FOR_ZIP"

/-- The size a ZIP file cannot hold without ZIP64: 0xFFFFFFFF marks ZIP64. -/
def zipMaxSize : Nat := 0xFFFFFFFF

inductive Step where
  /-- An operation of the model; it must succeed. -/
  | op (f : Time → Op)
  /-- Import a ZIP file into `into` with the options `o`. -/
  | zip (into : Id) (bytes : Bytes) (items : List Item) (directory whole : Bool) (o : ImportOpts := {})
  /-- Import an SQLite Archive made with these SQL statements. -/
  | sqlar (into : Id) (sql : List String) (items : List Item) (directory : Bool) (o : ImportOpts := {})
  /-- Import a folder of the file system that holds these entries. -/
  | folderImport (into : Id) (entries : List FsEntry) (o : ImportOpts := {})
  /-- Export `src` to a new archive of this format. -/
  | exp (fmt : String) (src : Id)
  /-- Import what the last export wrote. -/
  | importLast (into : Id) (o : ImportOpts := {})
  /-- Change the file behind the library's back, as another program could:
  every blob claims `size` bytes; `none` sets the true sizes again. -/
  | claimSize (size : Option Nat)

structure Case where
  name : String
  kind : String
  steps : List Step
  chunkSize : Nat := defaultChunkSize

def created : Time := 1700000000000

structure Out where
  steps : Array Json := #[]
  codes : List String := []

def idsJson (ids : List Id) : Json := Json.arr (ids.map (toJson ∘ uuid)).toArray

/-- How many IDs an import may take at most: two per file, one per folder. -/
def idBudget (items : List Item) : Nat :=
  items.foldl (fun n i => n + (i.path.splitOn "/").length + 2) 0

/-- The fields of an import's options that differ from the defaults. -/
def optsJson (o : ImportOpts) : List (String × Json) :=
  (if o.sealed then [("sealed", toJson true)] else []) ++
  (if o.updateExisting then [("update_existing", toJson true)] else []) ++
  (if o.sealing != .likeCurrent then [("sealing", sealingJson o.sealing)] else []) ++
  (o.comment.map fun c => ("comment", toJson c)).toList ++
  (o.createdBy.map fun c => ("created_by", toJson c)).toList ++
  (o.mediaType.map fun m => ("media_type", toJson m)).toList

def importStep (s : State) (fmt : String) (archive : Json) (into now : Nat) (items : List Item)
    (directory whole : Bool) (o : ImportOpts) (out : Out) : State × Out :=
  let base := s.nodes.foldl (fun m n => max m n.id) (s.versions.foldl (fun m v => max m v.id) 1000) + 1
  let ids := (List.range (idBudget items)).map (base + ·)
  let fields := [("op", toJson "import"), ("format", toJson fmt), ("archive", archive), ("into", toJson (uuid into)),
    ("new_ids", idsJson ids), ("now", toJson now)] ++ optsJson o
  match runImport s into now ids items directory whole o with
  | .ok (s', files) =>
    (s', { out with steps := out.steps.push (Json.mkObj (fields ++ [("expect", toJson "ok"), ("files", toJson files)])) })
  | .error code =>
    (s, { steps := out.steps.push (Json.mkObj (fields ++ [("expect", toJson code)])), codes := code :: out.codes })

def runCase (c : Case) :
    Except String (Json × List String) := do
  let mut s := State.empty created c.chunkSize
  let mut out : Out := {}
  let mut now := created
  let mut last : Option (String × List Exported) := none
  let mut claimed : Option Nat := none
  for step in c.steps do
    now := now + 1000
    match step with
    | .op f =>
      let op := f now
      match op.apply s with
      | .ok s' =>
        unless s'.wellFormed do throw s!"invariant broken in '{c.name}'"
        out := { out with steps := out.steps.push (Json.mkObj (opJson s op ++ [("expect", toJson "ok")])) }
        s := s'
      | .error e => throw s!"setup step fails in '{c.name}': {e.code}"
    | .zip into bytes items directory whole o =>
      (s, out) := importStep s "zip" (toJson (hexBytes bytes)) into now items directory whole o out
    | .sqlar into sql items directory o =>
      (s, out) := importStep s "sqlar" (Json.arr (sql.map toJson).toArray) into now items directory false o out
    | .folderImport into entries o =>
      (s, out) := importStep s "folder" (Json.arr (entries.map fsEntryJson).toArray) into now
        (fsItems entries 300 "") false false o out
    | .importLast into o =>
      let some (fmt, es) := last | throw s!"nothing exported before '{c.name}' imports it"
      (s, out) := importStep s fmt Json.null into now (importedItems fmt es) false false o out
    | .claimSize size =>
      claimed := size
      let sql := match size with
        | some n => s!"UPDATE blobs SET size = {n}"
        | none => "UPDATE blobs SET size = (SELECT coalesce(sum(size), 0) FROM blob_chunks WHERE blob_hash = hash)"
      out := { out with steps := out.steps.push (Json.mkObj [("op", toJson "sql"), ("sql", toJson sql),
        ("expect", toJson "ok")]) }
    | .exp fmt fromId =>
      let fields := [("op", toJson "export"), ("format", toJson fmt), ("from", toJson (uuid fromId))]
      let fail (code : String) : Out :=
        { steps := out.steps.push (Json.mkObj (fields ++ [("expect", toJson code)])), codes := code :: out.codes }
      match s.find? fromId with
      | none => out := fail Error.notFound.code
      | some n =>
        if n.kind == .file then out := fail Error.notAFolder.code
        else if s.inTrash fromId then out := fail Error.inTrash.code
        else
          let es := exportItems s fromId 300 ""
          let tooLarge := fmt == "zip" && (claimed.getD 0) ≥ zipMaxSize && es.any (·.content.isSome)
          if !s.unlocked && es.any (·.sealed) then out := fail Error.locked.code
          else if fmt == "folder" && (← unportable es) then out := fail unportableCode
          else if tooLarge then out := fail tooLargeCode
          else
            let entries := if fmt == "zip" then Json.arr (es.map zipEntryJson).toArray
              else if fmt == "sqlar" then Json.arr (es.map sqlarEntryJson).toArray else Json.null
            let files := (es.filter (!·.folder)).length
            out := { out with steps := out.steps.push (Json.mkObj (fields ++
              [("expect", toJson "ok"), ("files", toJson files), ("entries", entries)])) }
            last := some (fmt, es)
    unless s.wellFormed do throw s!"invariant broken in '{c.name}'"
  return (Json.mkObj [("name", toJson c.name), ("kind", toJson c.kind), ("created_at", toJson created),
    ("chunk_size", toJson c.chunkSize), ("steps", Json.arr out.steps), ("final", stateJson s)], out.codes)

/-! ### Scenarios -/

def at_ (f : Time → Op) : Step := .op f
def folder (id parent : Id) (name : String) : Step := .op (.createFolder id parent name)
def file (id parent : Id) (name : String) : Step := .op (.createFile id parent name)
def put (fileId vid : Id) (content : String) (time : Option Time := none) : Step :=
  .op fun now => .write fileId vid content "text/plain" none none .likeCurrent (time.getD now)

def item (path content : String) : Item := { path, content }
def dirItem (path : String) : Item := { path, dir := true }
def bad (path : String) : Item := { path, damaged := true }

/-- An import into the root of a ZIP file whose entries all succeed. -/
def zipOk (name : String) (es : List Entry) (items : List Item) (l : Layout := {}) (pre : List Step := [])
    (into : Id := rootId) (chunkSize := defaultChunkSize) : Case :=
  { name, kind := "zip", steps := pre ++ [.zip into (zipFile es l) items false false], chunkSize }

def zipDirectoryDamaged (name : String) (es : List Entry) (l : Layout := {}) (into : Id := rootId) : Case :=
  { name, kind := "zip", steps := [.zip into (zipFile es l) [] true false] }

def zipWholeDamaged (name : String) (es : List Entry) (l : Layout := {}) (pre : List Step := [])
    (into : Id := rootId) : Case :=
  { name, kind := "zip", steps := pre ++ [.zip into (zipFile es l) [] false true] }

/-- An extended timestamp extra field (0x5455). -/
def timestampExtra : Bytes := u16 0x5455 ++ u16 5 ++ [1] ++ u32 1700000000

/-- `hello` deflated, with the data-descriptor flag, zeros in its local
header, and `descriptor` after its data. -/
def described (descriptor : Bytes) : Entry :=
  { deflated "d.txt" "hello" (fixedBlock true (lits "hello")) with
    flags := 8, localCrc := some 0, localCsize := some 0, localUsize := some 0, after := descriptor }

def helloStream : Bytes := fixedBlock true (lits "hello")
def helloDescriptor : Bytes := u32 (crc32 (utf8 "hello")) ++ u32 helloStream.length ++ u32 5

def hello : Entry := stored "hello.txt" "hello"
def helloItem : Item := item "hello.txt" "hello"

def repeated : String := "abcabcabcabcabcabcabcabcabc"
def repeatedSyms : List Sym := lits "abc" ++ [.copy 10 3, .copy 10 3, .copy 4 3]

/-- A file `a.txt` whose stored content holds the local header and data of a
second entry `b.txt`, which the directory lists too: overlapping entries,
each of them valid on its own. -/
def overlapZip : Bytes :=
  let inner := u32 0x04034b50 ++ u16 20 ++ u16 0 ++ u16 0 ++ u16 0 ++ u16 dosDay ++ u32 (crc32 (utf8 "hi")) ++
    u32 2 ++ u32 2 ++ u16 5 ++ u16 0 ++ utf8 "b.txt" ++ utf8 "hi"
  -- b's local header starts 30 + 5 bytes into the file, inside a's data
  zipFile [storedBytes (utf8 "a.txt") inner, { stored "b.txt" "hi" with sharesWith := some 0, offsetDelta := 35 }]

def zipCases : List Case := [
  zipOk "an empty ZIP file" [] [],
  zipOk "stored entries" [hello, stored "b.txt" "", stored "Docs/c.md" "# c"]
    [helloItem, item "b.txt" "", item "Docs/c.md" "# c"],
  zipOk "deflated with a stored block"
    [deflated "s.txt" "stored in deflate" (storedBlock true (utf8 "stored in deflate"))]
    [item "s.txt" "stored in deflate"],
  zipOk "deflated with fixed Huffman codes"
    [deflated "f.txt" "hello" (fixedBlock true (lits "hello")),
     deflated "r.txt" repeated (fixedBlock true repeatedSyms)]
    [item "f.txt" "hello", item "r.txt" repeated],
  zipOk "deflated in two blocks"
    [deflated "two.txt" "hello, world" (storedBlock false (utf8 "hello, ") ++ fixedBlock true (lits "world"))]
    [item "two.txt" "hello, world"],
  zipOk "deflated empty content" [deflated "e.txt" "" (fixedBlock true [])] [item "e.txt" ""],
  zipOk "content larger than a chunk"
    [deflated "r.txt" repeated (fixedBlock true repeatedSyms), stored "h.txt" "hello"]
    [item "r.txt" repeated, item "h.txt" "hello"] (chunkSize := 4),
  zipOk "directory entries, also implied ones and repeated ones"
    [dirEntry "Docs/", dirEntry "Docs/Empty/", stored "Docs/a.txt" "a", stored "Other/Deep/b.txt" "b",
     dirEntry "Docs/", dirEntry "Other/"]
    [dirItem "Docs", dirItem "Docs/Empty", item "Docs/a.txt" "a", item "Other/Deep/b.txt" "b", dirItem "Docs",
     dirItem "Other"],
  zipOk "a file before the directory entry of its folder"
    [stored "Docs/a.txt" "a", dirEntry "Docs/"] [item "Docs/a.txt" "a", dirItem "Docs"],
  zipOk "existing folders are reused"
    [stored "Docs/a.txt" "a", dirEntry "Docs/Sub/"] [item "Docs/a.txt" "a", dirItem "Docs/Sub"]
    (pre := [folder 1 0 "Docs", file 2 1 "x.txt", put 2 3 "x"]),
  zipOk "a folder in the trash is not reused"
    [stored "Docs/a.txt" "a"] [item "Docs/a.txt" "a"]
    (pre := [folder 1 0 "Docs", at_ (.softDelete 1)]),
  zipOk "into a folder" [stored "a/b.txt" "b", hello] [item "a/b.txt" "b", helloItem]
    (pre := [folder 1 0 "Target"]) (into := 1),
  zipOk "one leading slash names the target"
    [dirEntry "/", stored "/a.txt" "a", stored "/Docs/b.txt" "b"]
    [dirItem "", item "/a.txt" "a", item "/Docs/b.txt" "b"] (pre := [folder 1 0 "Target"]) (into := 1),
  zipOk "UTF-8 names with and without the flag"
    [{ stored "ünï ✓.txt" "u" with flags := 0x800 }, stored "ö.txt" "o"]
    [item "ünï ✓.txt" "u", item "ö.txt" "o"],
  zipOk "a name that is not UTF-8 without the flag is Latin-1"
    [storedBytes [0x63, 0x61, 0x66, 0xE9, 0x2E, 0x74, 0x78, 0x74] (utf8 "c"),
     storedBytes [0x85, 0xA0, 0xFF] (utf8 "d")]
    [item "café.txt" "c", item (String.ofList [Char.ofNat 0x85, Char.ofNat 0xA0, Char.ofNat 0xFF]) "d"],
  zipOk "names differ in case" [stored "A.txt" "upper", stored "a.txt" "lower", stored "İ" "1", stored "i" "2"]
    [item "A.txt" "upper", item "a.txt" "lower", item "İ" "1", item "i" "2"],
  zipOk "a backslash is part of a name" [stored "a\\b.txt" "x"] [item "a\\b.txt" "x"],
  zipOk "a name of 255 bytes" [stored (String.ofList (List.replicate 255 'n')) "x"]
    [item (String.ofList (List.replicate 255 'n')) "x"],
  zipOk "a data descriptor" [described (u32 0x08074b50 ++ helloDescriptor), hello]
    [item "d.txt" "hello", helloItem],
  zipOk "a data descriptor without its signature" [described helloDescriptor, hello]
    [item "d.txt" "hello", helloItem],
  zipOk "a data descriptor at the end of the data" [hello, described helloDescriptor]
    [helloItem, item "d.txt" "hello"],
  zipOk "a folder entry deflated, with no data" [{ dirEntry "d/" with method := 8 }] [dirItem "d"],
  zipOk "a comment after the end record" [hello] [helloItem] { comment := utf8 "a comment" },
  zipOk "extra fields" [{ hello with localExtra := timestampExtra, centralExtra := timestampExtra }] [helloItem],
  zipOk "a directory entry into a folder in the trash reuses what is there"
    [dirEntry "/", dirEntry "Sub/"] [dirItem "", dirItem "Sub"]
    (pre := [folder 1 0 "Old", folder 2 1 "Sub", at_ (.softDelete 1)]) (into := 1),
  zipOk "an empty archive into a folder in the trash" [] [] (pre := [folder 1 0 "Old", at_ (.softDelete 1)])
    (into := 1),
  zipOk "254 folders deep" [stored (String.join (List.replicate 254 "d/") ++ "f") "deep"]
    [item (String.join (List.replicate 254 "d/") ++ "f") "deep"],
  -- errors of the entries, by the checks of create_folder and create_file
  zipOk "255 folders deep is too deep" [stored (String.join (List.replicate 255 "d/") ++ "f") "deep"]
    [item (String.join (List.replicate 255 "d/") ++ "f") "deep"],
  zipOk "a name of 256 bytes" [hello, stored (String.ofList (List.replicate 256 'n')) "x"]
    [helloItem, item (String.ofList (List.replicate 256 'n')) "x"],
  zipOk "a part of 256 bytes in a folder" [stored (String.ofList (List.replicate 256 'n') ++ "/x") "x"]
    [item (String.ofList (List.replicate 256 'n') ++ "/x") "x"],
  zipOk "dot-dot" [hello, stored "../x.txt" "x"] [helloItem, item "../x.txt" "x"],
  zipOk "dot-dot inside a path" [stored "a/../x.txt" "x"] [item "a/../x.txt" "x"],
  zipOk "dot" [stored "./x.txt" "x"] [item "./x.txt" "x"],
  zipOk "an empty part" [stored "a//b.txt" "x"] [item "a//b.txt" "x"],
  zipOk "two leading slashes" [stored "//b.txt" "x"] [item "//b.txt" "x"],
  zipOk "an empty part in a directory entry" [dirEntry "a//"] [dirItem "a/"],
  zipOk "an empty name" [stored "" "x"] [item "" "x"],
  zipOk "a control character" [stored "a\tb.txt" "x"] [item "a\tb.txt" "x"],
  zipOk "a file twice" [hello, stored "hello.txt" "again"] [helloItem, item "hello.txt" "again"],
  zipOk "a file and a folder of one name" [stored "a" "x", stored "a/b.txt" "b"] [item "a" "x", item "a/b.txt" "b"],
  zipOk "a folder where a file is" [dirEntry "x.txt/"] [dirItem "x.txt"] (pre := [file 1 0 "x.txt"]),
  zipOk "a name taken in the target" [hello] [helloItem] (pre := [file 1 0 "hello.txt"]),
  zipOk "a target in the trash" [hello] [helloItem] (pre := [folder 1 0 "Old", at_ (.softDelete 1)]) (into := 1),
  zipOk "a target inside a folder in the trash" [dirEntry "New/"] [dirItem "New"]
    (pre := [folder 1 0 "Old", folder 2 1 "In", at_ (.softDelete 1)]) (into := 2),
  zipOk "a target that does not exist" [hello] [helloItem] (into := 99),
  zipOk "a purged target" [hello] [helloItem] (pre := [folder 1 0 "Gone", .op fun _ => .purge 1]) (into := 1),
  zipOk "a target that is a file" [hello] [helloItem] (pre := [file 1 0 "f"]) (into := 1),
  -- damage the content shows, at its entry
  zipOk "a CRC-32 that does not match" [hello, { stored "b.txt" "b" with crc := crc32 (utf8 "c") }]
    [helloItem, bad "b.txt"],
  zipOk "a deflated CRC-32 that does not match"
    [{ deflated "f.txt" "hello" (fixedBlock true (lits "hello")) with crc := crc32 (utf8 "hellp") }] [bad "f.txt"],
  zipOk "a declared size larger than the content"
    [{ deflated "f.txt" "hello" (fixedBlock true (lits "hello")) with usize := 6 }] [bad "f.txt"],
  zipOk "a declared size smaller than the content"
    [{ deflated "f.txt" "hello" (fixedBlock true (lits "hello")) with usize := 4, crc := crc32 (utf8 "hell") }]
    [bad "f.txt"],
  zipOk "a huge declared size"
    [{ deflated "f.txt" "hello" (fixedBlock true (lits "hello")) with usize := 0xFFFFFFF0 }] [bad "f.txt"],
  zipOk "a huge declared size, chunked"
    [{ deflated "f.txt" "hello" (fixedBlock true (lits "hello")) with usize := 0xFFFFFFF0 }] [bad "f.txt"]
    (chunkSize := 4),
  zipOk "deflate cut short after all content: stored block not final"
    [deflated "f.txt" "hello" (storedBlock false (utf8 "hello"))] [bad "f.txt"],
  zipOk "deflate cut short after all content: no end-of-block code"
    [deflated "f.txt" "hello" (fixedBlock true (lits "hello") (eob := false))] [bad "f.txt"],
  zipOk "deflate cut short in a stored block"
    [deflated "f.txt" "hello" ((storedBlock true (utf8 "hello")).take 7)] [bad "f.txt"],
  zipOk "data after the end of the deflate stream"
    [deflated "f.txt" "hello" (fixedBlock true (lits "hello") ++ [0])] [bad "f.txt"],
  zipOk "data after the end of a stored deflate block"
    [deflated "f.txt" "hello" (storedBlock true (utf8 "hello") ++ utf8 "junk")] [bad "f.txt"],
  zipOk "a deflate block of the reserved type" [deflated "f.txt" "hello" ([0x07] ++ utf8 "hello")] [bad "f.txt"],
  zipOk "a stored deflate block whose length check fails"
    [deflated "f.txt" "hello" ([1] ++ u16 5 ++ u16 5 ++ utf8 "hello")] [bad "f.txt"],
  zipOk "a deflated entry of one byte" [deflated "f.txt" "" [0x03]] [bad "f.txt"],
  zipOk "a deflated entry of no bytes" [deflated "f.txt" "" []] [bad "f.txt"],
  -- the check order between entries
  zipOk "an invalid name before damaged content" [stored "../x" "x", { stored "b.txt" "b" with crc := 1 }]
    [item "../x" "x", bad "b.txt"],
  zipOk "damaged content before an invalid name" [{ stored "b.txt" "b" with crc := 1 }, stored "../x" "x"]
    [bad "b.txt", item "../x" "x"],
  zipOk "a name taken before damaged content of the same entry" [{ stored "f.txt" "b" with crc := 1 }]
    [bad "f.txt"] (pre := [file 1 0 "f.txt"]),
  -- what the archive declares as a whole: after the target
  zipWholeDamaged "a CRC-32 of 0 on content" [hello, { stored "b.txt" "b" with crc := 0 }],
  zipWholeDamaged "a CRC-32 of 0 on content, target missing" [{ stored "b.txt" "b" with crc := 0 }]
    (into := 99),
  zipWholeDamaged "a CRC-32 of 0 on content, target a file" [{ stored "b.txt" "b" with crc := 0 }]
    (pre := [file 1 0 "f"]) (into := 1),
  zipWholeDamaged "a stored entry whose sizes differ" [{ hello with usize := 4, crc := crc32 (utf8 "hell") }],
  zipWholeDamaged "a stored entry whose sizes differ, after an invalid name"
    [stored "../x" "x", { hello with usize := 4, crc := crc32 (utf8 "hell") }],
  zipWholeDamaged "data that reaches into the directory" [{ hello with csize := 6, usize := 6 }],
  zipWholeDamaged "a local header extra field that reaches into the next entry"
    [{ hello with localExtraLength := some 40 }, stored "b.txt" "b"],
  zipWholeDamaged "a local header that is not there" [hello, { stored "b.txt" "b" with offsetDelta := 1 }],
  zipWholeDamaged "two entries share one local header" [hello, { hello with name := utf8 "copy.txt", sharesWith := some 0 }],
  zipWholeDamaged "two entries share one local header, target missing"
    [hello, { hello with name := utf8 "copy.txt", sharesWith := some 0 }] (into := 99),
  -- local headers and data descriptors that do not repeat the directory
  zipWholeDamaged "a local header with another name" [hello, { stored "b.txt" "b" with localName := some (utf8 "c.txt") }],
  zipWholeDamaged "a local header with another name, target missing"
    [{ hello with localName := some (utf8 "c.txt") }] (into := 99),
  zipWholeDamaged "a local header with another name, target a file"
    [{ hello with localName := some (utf8 "c.txt") }] (pre := [file 1 0 "f"]) (into := 1),
  zipWholeDamaged "a local header with another name, after an invalid name"
    [stored "../x" "x", { hello with localName := some (utf8 "c.txt") }],
  zipWholeDamaged "a local header with another method"
    [{ deflated "s.txt" "abc" (storedBlock true (utf8 "abc")) with localMethod := some 0 }],
  zipWholeDamaged "a local header without the UTF-8 flag" [{ stored "ü.txt" "u" with flags := 0x800, localFlags := some 0 }],
  zipWholeDamaged "a local header with the data-descriptor flag" [{ hello with localFlags := some 8 }],
  zipWholeDamaged "a local header with another CRC-32" [{ hello with localCrc := some 1 }],
  zipWholeDamaged "a local header with another compressed size"
    [{ deflated "f.txt" "hello" helloStream with localCsize := some 0 }],
  zipWholeDamaged "a local header with another size" [{ deflated "f.txt" "hello" helloStream with localUsize := some 0 }],
  zipWholeDamaged "a local header with zero sizes and no data-descriptor flag"
    [{ hello with localCrc := some 0, localCsize := some 0, localUsize := some 0 }],
  zipWholeDamaged "a folder entry's local header with another name" [{ dirEntry "d/" with localName := some (utf8 "e/") }],
  zipWholeDamaged "the data-descriptor flag without a descriptor" [described [], hello],
  zipWholeDamaged "the data-descriptor flag without a descriptor at the end of the data" [hello, described []],
  zipWholeDamaged "a data descriptor with another CRC-32"
    [described (u32 0x08074b50 ++ u32 1 ++ u32 helloStream.length ++ u32 5), hello],
  zipWholeDamaged "a data descriptor with another size" [described (u32 (crc32 (utf8 "hello")) ++ u32 helloStream.length ++ u32 6)],
  zipWholeDamaged "a data descriptor with another size, target missing"
    [described (u32 (crc32 (utf8 "hello")) ++ u32 helloStream.length ++ u32 6)] (into := 99),
  -- the archive and its directory: before the target
  zipDirectoryDamaged "bytes between directory records" [hello, stored "b.txt" "b"] { centralJunk := [(0, utf8 "junk")] },
  zipDirectoryDamaged "bytes after the last directory record" [hello] { centralJunk := [(0, utf8 "junk")] },
  zipDirectoryDamaged "bytes after the last directory record, target missing" [hello]
    { centralJunk := [(0, utf8 "junk")] } (into := 99),
  zipDirectoryDamaged "bytes after the last directory record that look like one" [hello]
    { centralJunk := [(0, u32 0x02014b50)] },
  zipDirectoryDamaged "a folder entry with data" [{ storedBytes (utf8 "d/") (utf8 "hello") with crc := crc32 (utf8 "hello") }],
  zipDirectoryDamaged "a folder entry with data, target missing"
    [{ storedBytes (utf8 "d/") (utf8 "hello") with crc := crc32 (utf8 "hello") }] (into := 99),
  zipDirectoryDamaged "a folder entry with a size but no data" [{ dirEntry "d/" with usize := 5 }],
  zipDirectoryDamaged "a folder entry with deflated data" [{ dirEntry "d/" with method := 8, data := [3, 0], csize := 2 }],
  zipDirectoryDamaged "a folder entry with an unknown method" [{ dirEntry "d/" with method := 12 }],
  zipDirectoryDamaged "a folder entry with an unknown method, target missing" [{ dirEntry "d/" with method := 12 }]
    (into := 99),
  zipDirectoryDamaged "an empty file" [] { cut := 22 },
  zipDirectoryDamaged "no end record" [hello] { cut := 22 },
  zipDirectoryDamaged "a truncated end record" [hello] { cut := 1 },
  zipDirectoryDamaged "a truncated end record, target missing" [hello] { cut := 1 } (into := 99),
  zipDirectoryDamaged "a comment longer than the file" [hello] { comment := utf8 "abc", commentLength := some 4 },
  zipDirectoryDamaged "data after the end record" [hello] { after := utf8 "junk" },
  zipDirectoryDamaged "data before the first entry" [hello] { before := utf8 "MZ" },
  zipDirectoryDamaged "data between the directory and the end record" [hello] { between := utf8 "junk" },
  zipDirectoryDamaged "the end record counts fewer entries" [hello, stored "b.txt" "b"] { count := some 1 },
  zipDirectoryDamaged "the end record counts more entries" [hello] { count := some 2 },
  zipDirectoryDamaged "an encrypted entry" [hello, { stored "b.txt" "b" with flags := 1 }],
  zipDirectoryDamaged "an encrypted entry, target missing" [{ stored "b.txt" "b" with flags := 1 }] (into := 99),
  zipDirectoryDamaged "an encrypted directory entry" [{ dirEntry "d/" with flags := 1 }],
  zipDirectoryDamaged "an unknown compression method" [{ hello with method := 12 }],
  zipDirectoryDamaged "an unknown compression method, target missing" [{ hello with method := 12 }] (into := 99),
  zipDirectoryDamaged "ZIP64 sizes" [{ hello with usize := 0xFFFFFFFF }],
  zipDirectoryDamaged "a ZIP64 extra field" [{ hello with centralExtra := u16 1 ++ u16 8 ++ u32 5 ++ u32 0 }],
  zipDirectoryDamaged "a name that is not UTF-8 despite its flag"
    [{ storedBytes [0x63, 0x61, 0x66, 0xE9] (utf8 "c") with flags := 0x800 }],
  zipDirectoryDamaged "a name that is not UTF-8 despite its flag, target missing"
    [{ storedBytes [0x63, 0x61, 0x66, 0xE9] (utf8 "c") with flags := 0x800 }] (into := 99),
  { name := "an entry inside another's data", kind := "zip", steps := [.zip rootId overlapZip [] false true] },
  { name := "an entry inside another's data, target missing", kind := "zip",
    steps := [.zip 99 overlapZip [] false true] }]

/-! #### SQLite Archives -/

def sqlarTable : String := "CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)"

/-- A row of `sqlar`: every value but the name an SQL literal; the content an
import expects, and whether reading it fails. -/
structure Row where
  name : Bytes
  nameSql : Option String := none
  mode : String := "33188"
  mtime : String := "1700000000"
  sz : String := "0"
  data : String := "NULL"
  content : String := ""
  damaged : Bool := false

def blobSql (b : Bytes) : String := s!"x'{hexBytes b}'"

def Row.sql (r : Row) : String :=
  s!"INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES ({r.nameSql.getD s!"CAST({blobSql r.name} AS TEXT)"}, " ++
    s!"{r.mode}, {r.mtime}, {r.sz}, {r.data})"

/-- The parts of a path, split at `/`. -/
def splitSlash (b : Bytes) : List Bytes :=
  let (cur, acc) := b.foldl (fun (cur, acc) x => if x == 0x2F then ([], acc ++ [cur.reverse]) else (x :: cur, acc))
    (([] : Bytes), ([] : List Bytes))
  acc ++ [cur.reverse]

/-- A part that is not UTF-8 stands for a name that is not valid: `.`. -/
def decodePart (b : Bytes) : String := (String.fromUTF8? (ByteArray.mk b.toArray)).getD "."

def decodePath (b : Bytes) : String := "/".intercalate ((splitSlash b).map decodePart)

/-- What an import makes of a row: a folder, a file, or nothing (a link). -/
def Row.item? (r : Row) : Option Item :=
  match r.mode.toNat? with
  | some m =>
    if m &&& 0xF000 == 0x4000 then some { path := decodePath r.name, dir := true }
    else if m &&& 0xF000 == 0x8000 then some { path := decodePath r.name, content := r.content, damaged := r.damaged }
    else none
  | none => none

/-- A file stored as it is. -/
def rowStored (name content : String) : Row :=
  { name := utf8 name, sz := toString (utf8 content).length, data := blobSql (utf8 content), content }

/-- A file whose data is the zlib stream `z` of `content`. -/
def rowZlib (name content : String) (z : Bytes) : Row :=
  { name := utf8 name, sz := toString (utf8 content).length, data := blobSql z, content }

def rowDir (name : String) : Row := { name := utf8 name, mode := "16877" }

def broken (r : Row) : Row := { r with damaged := true }

def zOf (content : String) : Bytes := zlibOf (fixedBlock true (lits content)) (utf8 content)

/-- The rows as `sqlite3 -A` lists them: by the bytes of their names. -/
def sortRows (rows : List Row) : List Row :=
  (rows.toArray.qsort fun a b => bytesLt a.name b.name).toList

def sqlarCase (name : String) (rows : List Row) (directory := false) (pre : List Step := [])
    (into : Id := rootId) (table := sqlarTable) (chunkSize := defaultChunkSize) : Case :=
  let rows := sortRows rows
  { name, kind := "sqlar", chunkSize,
    steps := pre ++ [.sqlar into (table :: rows.map Row.sql) (if directory then [] else rows.filterMap Row.item?)
      directory] }

def sqlarCases : List Case := [
  sqlarCase "an empty SQLite Archive" [],
  sqlarCase "stored and zlib content" [rowStored "s.txt" "stored", rowZlib "z.txt" "hello" (zOf "hello"),
      rowZlib "r.txt" repeated (zlibOf (fixedBlock true repeatedSyms) (utf8 repeated)),
      rowZlib "b.txt" "two blocks" (zlibOf (storedBlock false (utf8 "two ") ++ fixedBlock true (lits "blocks"))
        (utf8 "two blocks"))],
  sqlarCase "content larger than a chunk" [rowZlib "r.txt" repeated (zlibOf (fixedBlock true repeatedSyms)
      (utf8 repeated)), rowStored "s.txt" "stored"] (chunkSize := 4),
  sqlarCase "empty files: no data, an empty BLOB" [{ name := utf8 "n.txt" }, rowStored "e.txt" ""],
  sqlarCase "folders, in the order of their names"
    [rowStored "a/b.txt" "b", rowDir "a", rowDir "a b", rowStored "a b/c.txt" "c", rowDir "z/y"],
  sqlarCase "modes: executable file, plain type bits, symbolic links are skipped"
    [{ rowStored "x.sh" "#!" with mode := "33261" }, { rowStored "p.txt" "p" with mode := "32768" },
     { rowStored "link" "x.sh" with mode := "41471" }, { rowStored "../link" "x.sh" with mode := "41471" }],
  sqlarCase "other modes are skipped: none, FIFO, devices, socket"
    [{ rowStored "none" "x" with mode := "0" }, { rowStored "fifo" "x" with mode := "4516" },
     { rowStored "char" "x" with mode := "8612" }, { rowStored "block" "x" with mode := "24996" },
     { rowStored "socket" "x" with mode := "49572" }, { rowStored "../bad" "x" with mode := "4516" },
     rowStored "kept.txt" "k"],
  sqlarCase "a leading slash" [rowDir "/", rowStored "/a.txt" "a"] (pre := [folder 1 0 "Target"]) (into := 1),
  sqlarCase "existing folders are reused" [rowStored "Docs/a.txt" "a"] (pre := [folder 1 0 "Docs"]),
  sqlarCase "a table without rowid" [rowStored "b.txt" "b", rowZlib "a.txt" "hello" (zOf "hello")]
    (table := sqlarTable ++ " WITHOUT ROWID"),
  -- the entries come in the order of their names' bytes, whatever collation the table declares: the IDs follow it
  sqlarCase "a name column with a collation of its own" [rowStored "a.txt" "a", rowStored "B.txt" "b"]
    (table := "CREATE TABLE sqlar(name TEXT COLLATE NOCASE PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)"),
  sqlarCase "times at the limits" [{ rowStored "old.txt" "o" with mtime := "-8640000000000" },
      { rowStored "new.txt" "n" with mtime := "8640000000000" }],
  -- errors of the entries
  sqlarCase "a name that is not UTF-8" [rowStored "a.txt" "a", { rowStored "b" "b" with name := [0x62, 0xFF] }],
  sqlarCase "a folder name that is not UTF-8" [{ rowStored "x" "x" with name := [0x64, 0xFF, 0x2F, 0x78] }],
  sqlarCase "dot-dot" [rowStored "../x" "x"],
  sqlarCase "an empty part" [rowStored "a//b" "x"],
  sqlarCase "a file name that ends with a slash" [rowStored "a/" "x"],
  sqlarCase "a folder name that ends with a slash" [rowDir "d/"],
  sqlarCase "a name taken" [rowStored "a.txt" "a"] (pre := [file 1 0 "a.txt"]),
  sqlarCase "two rows of one name" [rowStored "a.txt" "a", rowStored "a.txt" "b"]
    (table := "CREATE TABLE sqlar(name TEXT, mode INT, mtime INT, sz INT, data BLOB)"),
  sqlarCase "a target in the trash" [rowStored "a.txt" "a"] (pre := [folder 1 0 "Old", at_ (.softDelete 1)])
    (into := 1),
  sqlarCase "a target that does not exist" [rowStored "a.txt" "a"] (into := 99),
  sqlarCase "a target that is a file" [rowStored "a.txt" "a"] (pre := [file 1 0 "f"]) (into := 1),
  -- damaged content, at its entry
  sqlarCase "sz larger than the content"
    [rowStored "a.txt" "a", broken { rowZlib "z.txt" "hello" (zOf "hello") with sz := "6" }],
  sqlarCase "sz smaller than the content" [broken { rowZlib "z.txt" "hello" (zOf "hello") with sz := "4" }],
  sqlarCase "stored data shorter than sz" [broken { rowStored "s.txt" "hello" with sz := "9" }],
  sqlarCase "no data but a size" [broken { name := utf8 "n.txt", sz := "5" }],
  sqlarCase "zlib cut short" [broken (rowZlib "z.txt" "hello" ((zOf "hello").dropLast.dropLast))],
  sqlarCase "zlib cut short after all content"
    [broken (rowZlib "z.txt" "hello" ([0x78, 0x01] ++ storedBlock false (utf8 "hello")))],
  sqlarCase "data after the end of the zlib stream" [broken (rowZlib "z.txt" "hello" (zOf "hello" ++ [0]))],
  sqlarCase "a wrong Adler-32"
    [broken (rowZlib "z.txt" "hello" ((zOf "hello").dropLast ++ [(zOf "hello").getLast! + 1]))],
  sqlarCase "a wrong zlib header" [broken (rowZlib "z.txt" "hello" ([0x78, 0x02] ++ (zOf "hello").drop 2))],
  sqlarCase "raw deflate without zlib" [broken (rowZlib "z.txt" "hello" (fixedBlock true (lits "hello")))],
  sqlarCase "damaged content before an invalid name"
    [broken { rowZlib "a.txt" "hello" (zOf "hello") with sz := "6" }, rowStored "b/../c" "x"],
  sqlarCase "an invalid name before damaged content"
    [rowStored "a/../c" "x", broken { rowZlib "b.txt" "hello" (zOf "hello") with sz := "6" }],
  -- the archive itself
  sqlarCase "no sqlar table" [] (directory := true) (table := "CREATE TABLE other(x)"),
  sqlarCase "no sqlar table, target missing" [] (directory := true) (table := "CREATE TABLE other(x)") (into := 99),
  sqlarCase "sqlar is a view" [] (directory := true)
    (table := "CREATE VIEW sqlar(name, mode, mtime, sz, data) AS SELECT 'a', 33188, 0, 0, NULL"),
  sqlarCase "a mode that is text" [{ rowStored "a.txt" "a" with mode := "'rw'" }] (directory := true),
  sqlarCase "a mode that is text, target missing" [{ rowStored "a.txt" "a" with mode := "'rw'" }]
    (directory := true) (into := 99),
  sqlarCase "a mode that is text after an invalid name"
    [rowStored "../a" "a", { rowStored "b.txt" "b" with mode := "'rw'" }] (directory := true),
  sqlarCase "an mtime that is text" [{ rowStored "a.txt" "a" with mtime := "'now'" }] (directory := true),
  sqlarCase "an mtime that is a real number" [{ rowStored "a.txt" "a" with mtime := "1.5" }] (directory := true),
  sqlarCase "an sz that is text" [{ rowStored "a.txt" "a" with sz := "'one'" }] (directory := true),
  sqlarCase "a name that is a BLOB" [{ rowStored "a.txt" "a" with nameSql := some (blobSql (utf8 "a.txt")) }]
    (directory := true),
  sqlarCase "an mtime out of range" [{ rowStored "a.txt" "a" with mtime := "8640000000001" }] (directory := true),
  sqlarCase "an mtime out of range below" [{ rowStored "a.txt" "a" with mtime := "-8640000000001" }]
    (directory := true),
  sqlarCase "a negative sz" [{ rowStored "a.txt" "a" with sz := "-1" }] (directory := true),
  sqlarCase "data that is text" [{ rowStored "a.txt" "a" with data := "'a'" }] (directory := true)]

/-! #### Export -/

/-- A tree with what an export leaves out (the trash) and times at the
edges of MS-DOS time: 1970, 1980 with an odd second, the last day of 2107,
2108, a time past 2^32 seconds. -/
def exportTree : List Step := [
  folder 1 0 "Docs", file 2 1 "a.txt", put 2 3 "alpha" (some 1000),
  file 4 1 "empty.txt", folder 5 1 "Sub",
  file 6 0 "Ünï ✓.txt", put 6 7 "unicode" (some (315532800000 + 3 * 3600000 + 25 * 60000 + 7999)),
  file 8 0 "big.txt", put 8 9 repeated (some 4354819199999),
  file 10 0 "late.txt", put 10 11 "late" (some (4354819200000 + 86400000)),
  file 12 0 "now.txt", put 12 13 "now" (some 1700000000123),
  file 14 0 "old.txt", put 14 15 "old", at_ (.softDelete 14),
  folder 16 0 "Trash", file 17 16 "in.txt", put 17 18 "in", at_ (.softDelete 16),
  file 19 1 "b.txt", put 19 20 "first", put 19 21 "second" (some 1999)]

def exportCase (name fmt : String) (fromId : Id := rootId) (pre := exportTree) (roundTrip := true) : Case :=
  { name, kind := "export",
    steps := pre ++ [.exp fmt fromId] ++ (if roundTrip then [folder 900 0 "Back", .importLast 900] else []) }

def folderTree (names : List String) : List Step :=
  (List.range names.length).flatMap fun i => [file (i + 1) 0 names[i]!, put (i + 1) (i + 101) s!"{i}"]

def exportCases : List Case := [
  exportCase "to ZIP, and back" "zip",
  exportCase "to an SQLite Archive, and back" "sqlar",
  exportCase "a folder to ZIP" "zip" (fromId := 1),
  exportCase "a folder to an SQLite Archive" "sqlar" (fromId := 1),
  exportCase "an empty folder to ZIP" "zip" (fromId := 5),
  exportCase "to a folder, and back" "folder",
  exportCase "a folder in the trash" "zip" (fromId := 16) (roundTrip := false),
  exportCase "a file" "sqlar" (fromId := 2) (roundTrip := false),
  exportCase "a node that does not exist" "zip" (fromId := 99) (roundTrip := false),
  exportCase "names in different folders may differ only in case" "folder"
    (pre := [folder 1 0 "a", folder 2 0 "b", file 3 1 "X.txt", file 4 2 "x.txt"]),
  exportCase "a colon" "folder" (pre := folderTree ["a:b.txt"]) (roundTrip := false),
  exportCase "a backslash" "folder" (pre := folderTree ["a\\b.txt"]) (roundTrip := false),
  exportCase "a question mark" "folder" (pre := folderTree ["why?"]) (roundTrip := false),
  exportCase "a trailing dot" "folder" (pre := folderTree ["x."]) (roundTrip := false),
  exportCase "a trailing space" "folder" (pre := folderTree ["x "]) (roundTrip := false),
  exportCase "CON" "folder" (pre := folderTree ["CON"]) (roundTrip := false),
  exportCase "nul.txt" "folder" (pre := folderTree ["ok.txt", "nul.txt"]) (roundTrip := false),
  exportCase "Lpt9.tar.gz" "folder" (pre := folderTree ["Lpt9.tar.gz"]) (roundTrip := false),
  exportCase "a reserved name in a subfolder" "folder" (pre := [folder 1 0 "Docs", file 2 1 "aux"])
    (roundTrip := false),
  exportCase "names that differ only in ASCII case" "folder" (pre := folderTree ["Read.me", "READ.ME"])
    (roundTrip := false),
  exportCase "İ is i in simple lowercase" "folder" (pre := folderTree ["İ.txt", "i.txt"]) (roundTrip := false),
  exportCase "the Kelvin sign is k in simple lowercase" "folder" (pre := folderTree ["\u212A", "k"])
    (roundTrip := false),
  exportCase "Ä and ä" "folder" (pre := folderTree ["Ä", "ä"]) (roundTrip := false),
  exportCase "folders that differ only in case" "folder"
    (pre := [folder 1 0 "Docs", folder 2 0 "docs"]) (roundTrip := false)]

/-! #### Sealed exchange, folder import, too large for ZIP -/

def testDataKey : DataKey := ⟨(List.range 32).map (·.toUInt8), by simp⟩
/-- The first key: the password `pw`. -/
def addPw : Step := .op (.addKey 50 (.password "pw") none testDataKey 0xa1b2c3d4)
def lockStep : Step := .op fun _ => .lock
def unlockStep : Step := .op fun _ => .unlock (.password "pw")

def sealedOpts : ImportOpts := { sealed := true }

def helloZip : Bytes := zipFile [dirEntry "Empty/", stored "Docs/a.txt" "alpha", stored "b.txt" "beta"]
def helloZipItems : List Item := [dirItem "Empty", item "Docs/a.txt" "alpha", item "b.txt" "beta"]

/-- Sealed names and content, a plain name in a sealed folder, sealed content
with a plain name, and a plain folder. -/
def sealedTree : List Step := [
  addPw, .op (.createSealed .folder 1 0 "Secret"), file 2 1 "a.txt", put 2 3 "alpha",
  .op (.createSealed .file 4 0 "s.txt"), .op (.write 4 5 "sealed content" "text/plain" none none .sealed),
  file 6 0 "plain.txt", .op (.write 6 7 "sealed, plain name" "text/plain" none none .sealed),
  folder 8 0 "Plain", file 9 8 "p.txt", put 9 10 "plain", file 11 8 "empty.txt"]

/-- A hand-made folder: nested and empty folders, an empty file, names that
need care, a folder `a` that comes before `a.txt` although `a/` sorts after
it, and links, which an import skips. -/
def handMade : List FsEntry := [
  ⟨"Docs", .folder⟩, ⟨"Docs/a.txt", .file "alpha"⟩, ⟨"Docs/Empty", .folder⟩, ⟨"Docs/Empty/Deeper", .folder⟩,
  ⟨"b.txt", .file ""⟩, ⟨"C.txt", .file "upper case first"⟩, ⟨"Ünïcödé ✓.txt", .file "unicode"⟩,
  ⟨".hidden", .file "a leading dot"⟩, ⟨" leading space", .file "space"⟩, ⟨"a", .folder⟩,
  ⟨"a/inner.txt", .file "in a"⟩, ⟨"a.txt", .file "after the folder a"⟩, ⟨"a-b", .file "dash"⟩,
  ⟨"link.txt", .link "b.txt"⟩, ⟨"Docs/up", .link ".."⟩]

def folderCase (name : String) (entries : List FsEntry) (pre : List Step := []) (into : Id := rootId)
    (o : ImportOpts := {}) : Case :=
  { name, kind := "folder", steps := pre ++ [.folderImport into entries o] }

def moreCases : List Case := [
  { name := "sealed import of a ZIP file", kind := "zip",
    steps := [addPw, .zip rootId helloZip helloZipItems false false sealedOpts] },
  { name := "sealed import of an SQLite Archive", kind := "sqlar",
    steps := [addPw, .sqlar rootId (sqlarTable :: (sortRows [rowDir "Empty", rowStored "Docs/a.txt" "alpha",
      rowZlib "b.txt" "beta" (zOf "beta")]).map Row.sql) [item "Docs/a.txt" "alpha", dirItem "Empty",
      item "b.txt" "beta"] false sealedOpts] },
  { name := "sealed import into a sealed folder that exists", kind := "zip",
    steps := [addPw, .op (.createSealed .folder 1 0 "Docs"),
      .zip rootId helloZip helloZipItems false false sealedOpts] },
  { name := "sealed import while locked: the target first, then the key", kind := "zip",
    steps := [addPw, lockStep, .zip 99 helloZip helloZipItems false false sealedOpts,
      .zip rootId helloZip helloZipItems false false sealedOpts, unlockStep,
      .zip rootId helloZip helloZipItems false false sealedOpts] },
  { name := "sealed import without a key", kind := "zip",
    steps := [.zip rootId helloZip helloZipItems false false sealedOpts,
      .zip rootId helloZip helloZipItems false false] },
  folderCase "sealed import of a folder" handMade (pre := [addPw]) (o := sealedOpts),
  { name := "sealed names and content to ZIP, and back", kind := "export",
    steps := sealedTree ++ [.exp "zip" rootId, folder 900 0 "Back", .importLast 900, .importLast 1 sealedOpts] },
  { name := "sealed names and content to an SQLite Archive, and back", kind := "export",
    steps := sealedTree ++ [.exp "sqlar" rootId, folder 900 0 "Back", .importLast 900, .importLast 1 sealedOpts] },
  { name := "sealed names and content to a folder, and back", kind := "export",
    steps := sealedTree ++ [.exp "folder" rootId, folder 900 0 "Back", .importLast 900, .importLast 1 sealedOpts] },
  { name := "sealed names and content need the key", kind := "export",
    steps := sealedTree ++ [lockStep, .exp "zip" rootId, .exp "sqlar" rootId, .exp "folder" rootId,
      -- what is below a sealed name or beside sealed content can go
      .exp "zip" 1, .exp "sqlar" 8, .exp "folder" 8, .op (.softDelete 4), .op (.softDelete 6), .exp "zip" rootId,
      -- what is sealed in the trash stays behind
      .op (.softDelete 1), .exp "zip" rootId] },
  { name := "a hand-made folder, and back", kind := "folder",
    steps := [.folderImport rootId handMade, .exp "folder" rootId, folder 900 0 "Back", .importLast 900] },
  folderCase "into a folder that holds part of it" handMade
    (pre := [folder 1 0 "T", folder 2 1 "Docs", file 3 2 "old.txt", put 3 4 "old", folder 5 1 "a"]) (into := 1),
  folderCase "a file whose name is taken" [⟨"0.txt", .file "0"⟩, ⟨"a.txt", .file "a"⟩]
    (pre := [file 1 0 "a.txt"]),
  folderCase "an invalid name" [⟨"ok.txt", .file "ok"⟩, ⟨"tab\there.txt", .file "tab"⟩],
  folderCase "an empty folder" [],
  folderCase "into a file" handMade (pre := [file 1 0 "f"]) (into := 1),
  folderCase "into a folder that does not exist" handMade (into := 99),
  folderCase "into a folder in the trash" handMade (pre := [folder 1 0 "T", at_ (.softDelete 1)]) (into := 1),
  { name := "content a ZIP file cannot hold", kind := "export",
    steps := [file 1 0 "big.bin", put 1 2 "x", folder 3 0 "Empty", file 4 3 "empty.txt",
      -- a crafted file: the blob claims 0xFFFFFFFF bytes, which needs ZIP64
      .claimSize (some zipMaxSize), .exp "zip" rootId, .exp "zip" 3,
      .claimSize (some (zipMaxSize + 1)), .exp "zip" rootId,
      .claimSize none, .exp "zip" rootId, folder 900 0 "Back", .importLast 900] }]

/-! #### Imports that give existing files a new version -/

def upd : ImportOpts := { updateExisting := true }

/-- An import of a ZIP file of stored entries, each a path and its content. -/
def zipImport (into : Id) (files : List (String × String)) (o : ImportOpts := upd) : Step :=
  .zip into (zipFile (files.map fun (n, c) => stored n c)) (files.map fun (n, c) => item n c) false false o

/-- An import of an SQLite Archive of these rows. -/
def sqlarImport (into : Id) (rows : List Row) (o : ImportOpts := upd) : Step :=
  let rows := sortRows rows
  .sqlar into (sqlarTable :: rows.map Row.sql) (rows.filterMap Row.item?) false o

/-- A file `a.txt` at its `keep_copies` limit of 3: its head and the three
versions above it. The next write prunes version `1` (ID 2). -/
def atLimit : List Step := [file 1 0 "a.txt", put 1 2 "v1", put 1 3 "v2", put 1 4 "v3", put 1 5 "v4"]

def tinyPng : List UInt8 := [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] ++ utf8 "IHDR 1"

def longAuthor : String := String.ofList (List.replicate maxCreatedByBytes 'x')

def updateCases : List Case := [
  { name := "update_existing: a taken file name gets a new version, without it NAME_TAKEN", kind := "zip",
    steps := [file 1 0 "a.txt", put 1 2 "old",
      zipImport rootId [("b.txt", "b"), ("a.txt", "new")] {},
      zipImport rootId [("b.txt", "b"), ("a.txt", "new")]] },
  { name := "update_existing: a file at its keep_copies limit loses its oldest version", kind := "zip",
    steps := atLimit ++ [file 6 0 "all.txt", .op (.setKeepCopies 6 none), put 6 7 "w1", put 6 8 "w2", put 6 9 "w3",
      put 6 10 "w4", zipImport rootId [("a.txt", "v5"), ("all.txt", "w5")]] },
  { name := "update_existing: a later entry fails, and the pruned version stays", kind := "zip",
    steps := atLimit ++ [zipImport rootId [("a.txt", "v5"), ("../x", "x")]] },
  { name := "update_existing: damaged content after an update", kind := "zip",
    steps := atLimit ++ [.zip rootId (zipFile [stored "a.txt" "v5", { stored "b.txt" "b" with crc := 1 }])
      [item "a.txt" "v5", bad "b.txt"] false false upd] },
  { name := "update_existing: damaged content of an update", kind := "zip",
    steps := atLimit ++ [.zip rootId (zipFile [{ stored "a.txt" "v5" with crc := 1 }]) [bad "a.txt"] false false upd] },
  { name := "update_existing: updates and new files in nested folders", kind := "zip",
    steps := [folder 1 0 "Docs", file 2 1 "a.txt", put 2 3 "a", file 4 0 "top.txt", put 4 5 "t",
      file 6 1 "empty.txt",
      zipImport rootId [("Docs/a.txt", "a2"), ("Docs/new.txt", "n"), ("top.txt", "t2"), ("Docs/empty.txt", "e"),
        ("New/x.txt", "x")]] },
  { name := "update_existing: a file entry twice, the second updates the first", kind := "zip",
    steps := [zipImport rootId [("hello.txt", "hello"), ("hello.txt", "again")]] },
  { name := "update_existing: the same content again is a new version", kind := "zip",
    steps := [file 1 0 "a.txt", put 1 2 "same", zipImport rootId [("a.txt", "same")]] },
  { name := "update_existing: a file in the trash is not updated", kind := "zip",
    steps := [file 1 0 "a.txt", put 1 2 "old", at_ (.softDelete 1), zipImport rootId [("a.txt", "new")]] },
  { name := "update_existing: a file entry where a folder is", kind := "zip",
    steps := [folder 1 0 "a.txt", zipImport rootId [("b.txt", "b"), ("a.txt", "x")]] },
  { name := "update_existing: a folder entry where a file is", kind := "zip",
    steps := [file 1 0 "x", put 1 2 "x", .zip rootId (zipFile [dirEntry "x/"]) [dirItem "x"] false false upd,
      zipImport rootId [("x/b.txt", "b")]] },
  { name := "update_existing: a file that is not writable", kind := "zip",
    steps := [file 1 0 "a.txt", put 1 2 "old", at_ (.setWritable 1 false),
      zipImport rootId [("0.txt", "0"), ("a.txt", "new")]] },
  { name := "update_existing: into a folder in the trash", kind := "zip",
    steps := [folder 1 0 "Old", file 2 1 "a.txt", put 2 3 "old", at_ (.softDelete 1),
      zipImport 1 [("a.txt", "new")]] },
  { name := "update_existing: comment and author on new and updated versions", kind := "zip",
    steps := [file 1 0 "a.txt", put 1 2 "old",
      zipImport rootId [("a.txt", "new"), ("b.txt", "b")]
        { upd with comment := some "imported", createdBy := some "me" },
      -- the write's limits: an author of 1 KiB, an empty comment is none
      zipImport rootId [("a.txt", "newer")] { upd with comment := some "", createdBy := some longAuthor },
      -- an author over 1 KiB fails at the first version the import writes, an update or a new file
      zipImport rootId [("a.txt", "x")] { upd with createdBy := some (longAuthor ++ "x") },
      zipImport rootId [("c.txt", "c")] { upd with createdBy := some (longAuthor ++ "x") },
      -- an import that writes no version checks no author
      .zip rootId (zipFile [dirEntry "Empty/"]) [dirItem "Empty"] false false
        { upd with createdBy := some (longAuthor ++ "x") }] },
  { name := "update_existing: the media type the app gives", kind := "zip",
    steps := [file 1 0 "a.md", put 1 2 "old",
      zipImport rootId [("a.md", "# new"), ("b.md", "# b")] { upd with mediaType := some "text/markdown" }] },
  -- sealing
  { name := "update_existing: content sealed, names plain", kind := "zip",
    steps := [addPw, file 1 0 "a.txt", put 1 2 "old", .op (.setPreview 1 tinyPng 64),
      zipImport rootId [("a.txt", "new"), ("Docs/b.txt", "b")]
        { upd with sealing := .sealed, comment := some "sealed too" }] },
  { name := "update_existing: sealed names and content, over a file with a plain name", kind := "zip",
    steps := [addPw, file 1 0 "a.txt", put 1 2 "old",
      zipImport rootId [("a.txt", "new"), ("b.txt", "b")] { upd with sealed := true }] },
  { name := "update_existing: like the current version, over plain and sealed content", kind := "zip",
    steps := [addPw, file 1 0 "p.txt", put 1 2 "plain", file 3 0 "s.txt",
      .op (.write 3 4 "sealed" "text/plain" none none .sealed),
      zipImport rootId [("p.txt", "p2"), ("s.txt", "s2")],
      lockStep,
      -- the sealed current version needs the key, after p.txt was updated
      zipImport rootId [("p.txt", "p3"), ("s.txt", "s3")],
      -- plain also over sealed content, without the key
      zipImport rootId [("p.txt", "p3"), ("s.txt", "s3")] { upd with sealing := .plain },
      -- sealing needs the key
      zipImport rootId [("p.txt", "p4")] { upd with sealing := .sealed }] },
  { name := "update_existing: content sealing without a key", kind := "zip",
    steps := [file 1 0 "a.txt", put 1 2 "old",
      zipImport rootId [("a.txt", "new")] { upd with sealing := .sealed },
      zipImport rootId [("n.txt", "new")] { upd with sealing := .sealed },
      zipImport rootId [("n.txt", "new")] { sealing := .sealed }] },
  { name := "update_existing: a sealed name is found only with the key", kind := "zip",
    steps := [addPw, .op (.createSealed .file 1 0 "s.txt"), .op (.write 1 2 "sealed" "text/plain" none none .sealed),
      lockStep, zipImport rootId [("s.txt", "plain")] { upd with sealing := .plain },
      unlockStep, zipImport rootId [("s.txt", "plain")] { upd with sealing := .plain }] },
  -- the other kinds of archive
  { name := "update_existing: an SQLite Archive", kind := "sqlar",
    steps := [folder 1 0 "Docs", file 2 1 "a.txt", put 2 3 "a", file 4 0 "z.txt", put 4 5 "z",
      sqlarImport rootId [rowStored "Docs/a.txt" "a2", rowZlib "z.txt" "hello" (zOf "hello"), rowDir "Docs",
        rowStored "n.txt" "n"]] },
  { name := "update_existing: an SQLite Archive whose later row fails", kind := "sqlar",
    steps := atLimit ++ [sqlarImport rootId [rowStored "a.txt" "v5", rowStored "b/../c" "x"]] },
  { name := "update_existing: sealed content from an SQLite Archive", kind := "sqlar",
    steps := [addPw, file 1 0 "a.txt", put 1 2 "old",
      sqlarImport rootId [rowStored "a.txt" "new", rowDir "Docs"] { upd with sealing := .sealed }] },
  folderCase "update_existing: into a folder that holds part of it" handMade
    (pre := [folder 1 0 "T", folder 2 1 "Docs", file 3 2 "a.txt", put 3 4 "old", file 5 1 "b.txt", put 5 6 "b",
      folder 7 1 "a", file 8 7 "inner.txt"]) (into := 1) (o := upd),
  folderCase "update_existing: a folder where a file is" [⟨"Docs", .folder⟩, ⟨"Docs/a.txt", .file "a"⟩]
    (pre := [file 1 0 "Docs"]) (o := upd),
  { name := "update_existing: an export imported over what it came from", kind := "export",
    steps := exportTree ++ [.exp "zip" rootId, .importLast rootId upd] },
  { name := "update_existing: a sealed export imported sealed over what it came from", kind := "export",
    steps := sealedTree ++ [.exp "sqlar" rootId, .importLast rootId { upd with sealed := true }] }]

/-- Every code the cases must produce. -/
def codes : List String :=
  [damagedCode, unportableCode, tooLargeCode] ++
  [.notFound, .notAFolder, .invalidName, .nameTaken, .inTrash, .nestedTooDeep, .locked, .notEncrypted, .notWritable,
    .invalidText].map Error.code

/-- Self-checks of the checksums and of the hand-written deflate. -/
def selfCheck : Except String Unit := do
  unless crc32 (utf8 "123456789") == 0xCBF43926 do throw "CRC-32 does not match its check value"
  unless adler32 (utf8 "Wikipedia") == 0x11E60398 do throw "Adler-32 does not match its check value"
  -- RFC 1951's fixed code of the empty block: 03 00
  unless fixedBlock true [] == [0x03, 0x00] do throw "the empty fixed block is not 03 00"
  unless (dosTime 315532800000) == (0x21, 0) do throw "MS-DOS time of 1980-01-01 is wrong"
  unless civil 0 == (1970, 1, 1) && civil 11016 == (2000, 2, 29) do throw "the calendar is wrong"

def generate (dir : String) : IO Bool := do
  if let .error msg := selfCheck then
    IO.eprintln msg
    return false
  let mut out : Array Json := #[]
  let mut seen : List String := []
  let mut steps := 0
  let all := zipCases ++ sqlarCases ++ exportCases ++ moreCases ++ updateCases
  for c in all do
    match runCase c with
    | .error msg =>
      IO.eprintln msg
      return false
    | .ok (json, errs) =>
      out := out.push json
      seen := seen ++ errs
      steps := steps + c.steps.length
  let missing := codes.filter (!seen.contains ·)
  unless missing.isEmpty do
    IO.eprintln s!"exchange: no test produces these codes: {missing}"
    return false
  let doc := Json.mkObj [
    ("format", toJson "amqhora-conformance/1"),
    ("slice", toJson "exchange"),
    ("generated_by", toJson s!"spec/ExchangeVectors.lean, Lean {Lean.versionString}"),
    ("license", toJson "CC0-1.0"),
    ("cases", Json.arr out)]
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir ++ "/exchange.json") (doc.pretty ++ "\n")
  let count (k : String) := (all.filter (·.kind == k)).length
  IO.println (s!"exchange.json: {out.size} cases ({count "zip"} ZIP imports, {count "sqlar"} SQLite Archive " ++
    s!"imports, {count "folder"} folder imports, {count "export"} exports), {steps} steps, " ++
    s!"{seen.length} fail as expected")
  IO.println s!"  errors: {", ".intercalate (codes.map fun c => s!"{c} {seen.count c}")}"
  return true

end ExchangeVectors
