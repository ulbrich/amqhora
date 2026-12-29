/-
The encryption slice (`encryption.json`).
-/
import Vectors.Signatures

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Encryption -/

def pw (wid : Id) (text : String) (label : Option String := none) : Time → Op :=
  .addKey wid (.password text) label testData testKeyId
def rawKey (n : Nat) : List UInt8 := (List.range 32).map fun i => (255 - i - n).toUInt8
def raw (wid : Id) (key : List UInt8) : Time → Op := .addKey wid (.raw key) none testData testKeyId
def unlockPw (text : String) : Time → Op := fun _ => .unlock (.password text)
def unlockRaw (key : List UInt8) : Time → Op := fun _ => .unlock (.raw key)
def lockAt : Time → Op := fun _ => .lock
def removeKeyAt (wid : Id) : Time → Op := fun _ => .removeKey wid
def sealedFolder (id parent : Id) (name : String) : Time → Op := .createSealed .folder id parent name
def sealedFile (id parent : Id) (name : String) : Time → Op := .createSealed .file id parent name
def ws (file vid : Id) (content : String) (comment createdBy : Option String := none) : Time → Op :=
  .write file vid content txt comment createdBy .sealed

/-- A plain write, also over sealed content. -/
def wplain (file vid : Id) (content : String) : Time → Op := w file vid content (sealing := .plain)

/-- The data key and `key_id` of a new data key (`rekey`). -/
def newDataKey (wid : Id) : DataKey := ⟨(List.range 32).map fun i => (i + wid).toUInt8, by simp⟩
def newKeyId (wid : Id) : Id := 0xb2c3d4e5 + wid

def sealAt (id : Id) : Time → Op := fun _ => .sealNode id
def rekeyPw (wid : Id) (text : String) (label : Option String := none) : Time → Op :=
  .rekey wid (.password text) label (newDataKey wid) (newKeyId wid)

def encryptionScenarios : List (String × List (Time → Op)) := [
  ("passwords and keys", [
    unlockPw "pw", sealedFile 1 0 "s", pw 10 "", pw 10 (chars 1025 'p'),
    raw 10 ((rawKey 0).take 31), pw 10 "pw" (some tooLongAuthor), pw 10 "pw" (some "main password"),
    pw 10 "other", raw 11 (rawKey 0), pw 12 (chars 1024 'p') (some ""), lockAt, pw 13 "x", removeKeyAt 10,
    unlockPw "wrong", unlockRaw (rawKey 1), unlockPw "pw", unlockPw "pw", removeKeyAt 99,
    removeKeyAt 10, removeKeyAt 12, removeKeyAt 11, lockAt, unlockPw "pw", unlockRaw (rawKey 0),
    .createFile 11 0 "x", .createFile 10 0 "x", lockAt, lockAt]),
  ("sealed names", [
    pw 10 "pw", sealedFolder 1 0 "Secret", .createFile 2 0 "Secret", sealedFile 2 0 "Secret",
    sealedFile 3 1 "a.txt", .createFile 4 1 "b.txt", sealedFile 5 1 "b.txt", lockAt,
    .createFile 5 1 "c.txt", .createFile 5 0 "c.txt", sealedFile 5 1 "d", .rename 3 "b",
    .rename 4 "x", .softDelete 3, .restore 3 none, unlockPw "pw", .restore 3 none, .rename 3 "b.txt",
    .rename 3 "e.txt", .rename 3 "e.txt", .move 4 0, sealedFolder 6 0 "Other", sealedFile 7 6 "e.txt",
    lockAt, .move 3 6, .move 7 1, .softDelete 7, .rename 7 "z", .move 7 1, unlockPw "pw",
    .rename 7 "z"]),
  ("move_as with sealed names", [
    pw 10 "pw", sealedFolder 1 0 "S", sealedFile 2 1 "s.txt", sealedFile 8 1 "t.txt",
    .createFolder 3 0 "P", .createFile 4 3 "p.txt", .createFolder 5 0 "Q", .createFile 6 5 "q.txt",
    .createFolder 7 0 "E", .createFolder 9 0 "T", .softDelete 9, lockAt,
    -- a sealed node's new name is sealed: the key even to keep the name, which move does not need
    .moveAs 2 7 "s.txt", .move 2 7, .moveAs 2 1 "s.txt",
    -- a plain name among sealed ones needs the key; among plain ones it does not
    .moveAs 4 1 "x", .moveAs 4 5 "x", .moveAs 4 5 "x2",
    -- the checks before the key
    .moveAs 2 1 "", .moveAs 2 9 "s", .moveAs 1 1 "x",
    -- a soft-deleted sealed node too
    .softDelete 8, .moveAs 8 5 "q.txt", unlockPw "pw", .moveAs 8 5 "q.txt",
    .moveAs 2 5 "q.txt", .moveAs 2 5 "new.txt", .moveAs 2 5 "new.txt", .moveAs 2 1 "new.txt"]),
  ("checks before the key", [
    pw 10 "pw", .createFolder 1 0 "F", .softDelete 1, lockAt, sealedFile 2 0 "", sealedFile 2 9 "a",
    sealedFile 2 1 "a", sealedFile 10 0 "a", sealedFile 2 0 "a", unlockPw "pw", sealedFile 2 0 "a",
    .createFile 3 0 "a", lockAt, .createFile 3 0 "a"]),
  ("sealing needs a key", [
    .createFile 1 0 "a.txt", sealedFile 2 0 "b", ws 1 101 "x", .createFolder 3 0 "F",
    w 1 100 "plain", .revert 1 100 102 none none .sealed, .revert 1 100 102 none none .likeCurrent,
    -- each step fails two neighbouring checks and expects the first one's code
    .setWritable 1 false, ws 1 103 "x", .revert 1 100 103 none none .sealed, .setWritable 1 true,
    pw 10 "pw", ws 1 101 "secret"]),
  ("sealed content", [
    pw 10 "pw", .createFile 1 0 "a.txt", keepAll 1, .setPreview 1 (png 1) 64,
    ws 1 101 "secret" (some "A comment") (some "Jane"), wplain 1 102 "plain", .revert 1 101 103 none none .likeCurrent,
    .setPreview 1 (png 2) 128, .createFile 2 0 "b.txt", keepAll 2, ws 2 104 "secret", wplain 2 105 "secret",
    lockAt, .revert 1 101 106 none none .likeCurrent, ws 1 106 "more", wplain 1 106 "plain again",
    .revert 1 102 107 none none .likeCurrent, .setPreview 1 (png 3) 64, .setPreview 2 (png 3) 64,
    .signVersion 1 101 201 none (pk 0), .signVersion 1 102 201 none (pk 0),
    .signVersion 2 104 202 none (pk 0), verifyAt 202, unlockPw "pw", .signVersion 1 101 203 none (pk 0),
    lockAt, verifyAt 203, verifyAt 201, .useAsContainerPreview 1, .useAsContainerPreview 2,
    unlockPw "pw", .useAsContainerPreview 1, .useAsContainerPreview 1, verifyAt 203]),
  -- ends locked with sealed and plain previews, so that the reads of the
  -- final state include `get_preview` failing with LOCKED
  ("sealed previews while locked", [
    pw 10 "pw", .createFile 1 0 "a.txt", ws 1 101 "secret", .setPreview 1 (png 1) 64,
    .setPreview 1 (png 2) 256, .createFile 2 0 "b.txt", .setPreview 2 (png 3) 64, lockAt]),
  ("sealing is sticky", [
    pw 10 "pw", .createFile 1 0 "a.txt", keepAll 1, ws 1 101 "secret" (some "c") (some "a"),
    -- by default a write is sealed like the current version, so it needs the key
    w 1 102 "more", lockAt, w 1 103 "x",
    -- plain on request, also over sealed content; then like the plain head
    wplain 1 103 "x", w 1 104 "y",
    -- reading the sealed version needs the key, whatever the copy becomes
    .revert 1 101 105 none none .likeCurrent, .revert 1 101 105 none none .plain,
    .revert 1 103 105 none none .sealed, .revert 1 103 105 none none .likeCurrent, unlockPw "pw",
    -- a plain copy of sealed content, a sealed copy of plain content
    .revert 1 101 106 (some "unsealed") none .plain, .revert 1 103 107 none none .likeCurrent,
    .revert 1 103 108 none (some "b") .sealed,
    -- like the current version: sealed if the head or the old version is
    .revert 1 104 109 none none .likeCurrent, w 1 110 "z", .setHead 1 104, w 1 111 "branch",
    .revert 1 101 112 none none .likeCurrent, .revert 1 106 113 none none .likeCurrent,
    .revert 1 101 114 none none .sealed,
    -- a file without content is written plain
    .createFile 2 0 "b.txt", keepAll 2, w 2 115 "new", w 2 116 "sealed" (sealing := .sealed), w 2 117 "again",
    wplain 2 118 "plain", lockAt, w 2 119 "still plain", w 2 120 "x" (sealing := .sealed),
    .revert 2 116 120 none none .plain, .revert 2 115 120 none none .likeCurrent]),
  ("the first failing check wins for sealed content", [
    pw 10 "pw", .createFile 1 0 "a.txt", ws 1 101 "x", lockAt, ws 1 101 "y", ws 1 102 "y" none (some tooLongAuthor),
    ws 9 102 "y", .setWritable 1 false, ws 1 102 "y", .revert 1 101 102 none none .likeCurrent,
    .setWritable 1 true, ws 1 102 "y", .softDelete 1, ws 1 102 "y"]),
  ("removing a node keeps the key", [
    pw 10 "pw", sealedFolder 1 0 "S", sealedFile 2 1 "f", ws 2 101 "x", purgeAt 1, gcBlobsAt,
    lockAt, .createFile 3 0 "plain", unlockRaw (rawKey 0), unlockPw "pw", raw 11 (rawKey 0),
    removeKeyAt 10, lockAt, unlockPw "pw", unlockRaw (rawKey 0)]),
  ("sealing what is there", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", keepAll 2, .write 2 101 "x" txt (some "c") none .likeCurrent,
    w 2 102 "y", .setPreview 2 (png 1) 64, .setPreview 1 (png 2) 32, .createFile 3 0 "b", w 3 103 "x",
    sealAt 1, pw 10 "pw", sealAt 9, sealAt 1, sealAt 1, lockAt, sealAt 1, sealAt 3, unlockPw "pw",
    .signVersion 3 103 201 none (pk 0), sealAt 0, .createFile 4 1 "c", w 4 104 "y", sealAt 4,
    .softDelete 4, .createFile 5 0 "d", w 5 105 "z", .signVersion 5 105 202 none (pk 0), sealAt 1,
    wplain 2 106 "plain again", .setPreview 2 (png 3) 128, sealAt 2]),
  ("create with content, sealed", [
    .createFileWithContent 1 0 "a" true 101 "x" txt none none .likeCurrent,
    .createFileWithContent 1 0 "a" false 101 "x" txt none none .sealed,
    .createFileWithContent 1 0 "a" false 101 "x" txt none none .likeCurrent, pw 10 "pw",
    .createFileWithContent 2 0 "s" true 102 "secret" txt (some "c") (some "a") .sealed,
    .createFileWithContent 3 0 "n" true 103 "plain" txt none none .likeCurrent,
    .createFolder 4 0 "P", .createFileWithContent 5 4 "c" false 105 "secret" md (some "c") none .sealed,
    .createFileWithContent 6 4 "d" false 106 "secret" txt none none .likeCurrent, lockAt,
    -- the create checks first: the sealed name needs the key, before the name is compared
    .createFileWithContent 7 0 "s" true 107 "x" "bad" none none .likeCurrent,
    .createFileWithContent 7 4 "c" true 107 "x" "bad" none none .sealed,
    -- a plain name among sealed ones needs the key
    .createFileWithContent 7 0 "z" false 107 "x" txt none none .likeCurrent,
    -- among plain names: the name is taken before the content needs the key
    .createFileWithContent 7 4 "c" false 107 "x" txt none none .sealed,
    -- the write checks: the arguments before the key
    .createFileWithContent 7 4 "e" false 107 "x" "bad" none none .sealed,
    .createFileWithContent 7 4 "e" false 107 "x" txt none (some tooLongAuthor) .sealed,
    .createFileWithContent 7 4 "e" false 107 "x" txt none none .sealed,
    .createFileWithContent 7 4 "e" false 107 "plain" txt none none .likeCurrent, unlockPw "pw",
    .createFileWithContent 8 4 "f" true 108 "secret" txt none (some "b") .sealed]),
  ("a new data key", [
    rekeyPw 20 "new", pw 10 "pw", raw 11 (rawKey 0), sealedFile 1 0 "s", ws 1 101 "secret" (some "c"),
    .createFile 2 0 "p", w 2 102 "plain", .signVersion 2 102 201 none (pk 0), lockAt, rekeyPw 20 "new",
    unlockPw "pw", rekeyPw 10 "new", rekeyPw 20 "", rekeyPw 20 "new" (some tooLongAuthor),
      rekeyPw 20 "new" (some (chars 1024 'a')), lockAt, unlockPw "pw", unlockRaw (rawKey 0), unlockPw "new",
    .signVersion 1 101 202 none (pk 0), rekeyPw 21 "newer", verifyAt 202, purgeAt 1, rekeyPw 1 "newer", rekeyPw 21 "newer",
    unlockPw "newer", rekeyPw 21 "again", rekeyPw 22 "again"]),
  ("scheme cms: a sealed version needs the key first", [
    pw 10 "pw", sealedFile 1 0 "s", ws 1 101 "secret" (some "c"), .signVersion 1 101 201 none .cms, lockAt,
    verifyAt 201, unlockPw "pw", verifyAt 201]),
  -- each step fails two neighbouring checks and expects the first one's code
  ("the first of two failing checks wins: keys", [
    .createFile 1 0 "gone", purgeAt 1, pw 1 "", raw 1 [1, 2],
    .addKey 2 (.password "") (some tooLongAuthor) testData testKeyId,
    .addKey 2 (.raw [1, 2]) (some tooLongAuthor) testData testKeyId, sealAt 99, rekeyPw 1 "",
    .rekey 2 (.password "") (some tooLongAuthor) (newDataKey 2) (newKeyId 2), rekeyPw 3 "pw" (some tooLongAuthor),
    .createFolder 5 0 "Gone", .softDelete 5, sealedFolder 6 5 "s", sealedFile 7 5 "s", pw 90 "pw", lockAt,
    pw 3 "other" (some tooLongAuthor), .addKey 3 (.raw (rawKey 1)) (some tooLongAuthor) testData testKeyId]),
  ("the first of two failing checks wins: sealed names", [
    pw 90 "pw", .createFolder 10 0 "F", sealedFile 1 0 "a", sealedFile 2 0 "b", sealedFile 3 10 "b",
    .createFile 4 0 "x", sealedFile 5 10 "x", sealedFile 6 0 "c", .softDelete 6, lockAt, .rename 1 "b",
    .move 4 10, .restore 6 (some "b"), .moveAs 1 10 "b"]),
  ("the version string limit comes after the key", longVersionChain ++ [
    pw 90 "pw", sealAt 1, lockAt, ws 1 2000 "x", .revert 1 1000 2001 none none .likeCurrent]),
  ("rekey: the key before signatures", [
    pw 90 "pw", sealedFile 1 0 "s", ws 1 101 "x", .signVersion 1 101 201 none (pk 0), lockAt, rekeyPw 91 "new"])
]

/-- Scenarios of the encryption slice with their chunk size. The order of the
random draws (conformance/README.md) shows only in the stored bytes, which
`make conformance-cross` compares across the implementations: rows are created
in another order than that of their IDs, content has several chunks, and
nodes and versions several previews, comments and authors. -/
def encryptionChunkScenarios : List (String × Nat × List (Time → Op)) := [
  ("the order of random draws", 4, [
    pw 10 "pw", .createFolder 7 0 "B", .createFolder 5 0 "A", .createFile 9 7 "z", .createFile 3 5 "y",
    .createFile 4 7 "x", keepAll 9, keepAll 3, .write 9 109 "content of nine" txt (some "c9") (some "a9") .likeCurrent,
    .write 3 103 "three" txt (some "c3") none .likeCurrent, .write 9 108 "nine again" txt none (some "b9") .likeCurrent,
    w 4 104 "four", .setPreview 9 (png 1) 128, .setPreview 9 (png 2) 32, .setPreview 3 (png 3) 64,
    .setPreview 7 (png 4) 16, .setPreview 0 (png 5) 256, sealAt 7, sealAt 0, .createFile 2 0 "q",
    .setPreview 2 (png 6) 64, .setPreview 2 (png 7) 16, ws 2 102 "sealed two" (some "c2") (some "a2"),
    sealedFile 1 0 "p", .setPreview 2 (png 8) 32, .revert 9 109 110 (some "rc") (some "ra") .likeCurrent,
    .copy 7 0 (some "B2") [20, 21, 121, 22, 122], .useAsContainerPreview 9, .rename 1 "p2",
    .softDelete 1, .restore 1 (some "p3"), rekeyPw 30 "new", raw 31 (rawKey 0), rekeyPw 32 "newer"])
]

def passwords : List Secret := [.password "pw", .password "other", .password "", .raw (rawKey 0), .raw [1, 2]]

/-- Random step of the encryption slice: keys, locking, sealed names and
content, with every other operation in between. -/
def randomEncryptionOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 450 then return randomSignatureOp s x
  let maxId := s.maxId
  let (r, x1) := roll x; x := x1
  let newId := if r < 50 && !s.keys.isEmpty then pick (s.keys.map (·.id)) x else maxId + 1
  let (_, x1) := roll x; x := x1
  let secret := pick passwords x
  let folders := (s.nodes.filter (·.kind != .file)).map (·.id)
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let (_, x1) := roll x; x := x1
  let parent := pick folders x
  let (_, x1) := roll x; x := x1
  let name := pick (validNames ++ ["", "a/b"]) x
  let (r, x1) := roll x; x := x1
  let file := if files.isEmpty || r < 50 then maxId + 5 else pick files x
  let (_, x1) := roll x; x := x1
  let content := pick contents x
  let (_, x1) := roll x; x := x1
  let note := pick notes x
  let (r, x1) := roll x; x := x1
  let toRemove := if s.keys.isEmpty || r < 100 then maxId + 9 else pick (s.keys.map (·.id)) x
  let op : Time → Op :=
    weighted kind [
      (520, .addKey newId secret none testData testKeyId),
      (80, fun _ => .unlock secret),
      (60, lockAt),
      (40, removeKeyAt toRemove),
      (80, .createSealed .folder newId parent name),
      (40, .createSealed .file newId parent name),
      (40, .createFileWithContent newId parent name (r % 2 == 0) (newId + 1) content txt note note
        (if kind % 2 == 0 then .sealed else .likeCurrent)),
      (80, .write file newId content txt note note (pick [Sealing.likeCurrent, .sealed, .plain] x)),
      (50, sealAt (pick (s.nodes.map (·.id)) x))]
      (rekeyPw newId (if r < 500 then "pw" else "other"))
  return (op, x)

def encryptionCodes : List String :=
  [.notEncrypted, .locked, .wrongKey, .lastKey, .invalidKey, .idTaken, .invalidText, .nameTaken, .notFound,
   .inTrash, .notWritable, .invalidName, .signed, .hardDeleted].map Error.code
