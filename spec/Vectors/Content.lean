/-
The content slice (`content.json`): writes, versions and content.
-/
import Vectors.Tree

open Lean (Json ToJson toJson)
open Amqhora

/-- Keep every version of a file (`keepCopies = none`); a new file keeps
`defaultKeepCopies` previous versions per branch. -/
def keepAll (file : Id) : Time → Op := .setKeepCopies file none

/-- Writes with no comment and no author, by default sealed like the file's
current version. -/
def w (file vid : Id) (content : String) (mediaType := txt) (sealing := Sealing.likeCurrent) : Time → Op :=
  .write file vid content mediaType none none sealing

/-- Version `"1" ++ ".1.1" * k` gets ID `1000 + 2k`, its sibling `…2` ID
`1001 + 2k`. Level 63 is 253 bytes long; the branch to level 64 would be 257
bytes and fails. -/
def longVersionChain : List (Time → Op) :=
  [.createFile 1 0 "a.txt", keepAll 1, w 1 1000 "x"] ++
  ((List.range 64).map fun k =>
    [w 1 (1001 + 2 * k) "sibling", .setHead 1 (1000 + 2 * k), w 1 (1002 + 2 * k) "deeper"]).flatten

/-- Create a file with content, plain, with no comment and no author. -/
def cw (id parent : Id) (name : String) (vid : Id) (content : String) (mediaType := txt) : Time → Op :=
  .createFileWithContent id parent name false vid content mediaType none none .likeCurrent

/-- Content scenarios and their chunk size. -/
def contentScenarios : List (String × Nat × List (Time → Op)) := [
  ("write versions", defaultChunkSize, [
    .createFile 1 0 "a.md", keepAll 1, w 1 101 "# Hello" md, w 1 102 "# Hello, world" md,
    .write 1 103 "# Hello, world!" md (some "Punctuation") (some "Jane Doe <jane@example.com>") .likeCurrent]),
  ("version strings branch", defaultChunkSize, [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", w 1 102 "two", w 1 103 "three",
    .setHead 1 101, w 1 104 "one, branch 1", w 1 105 "one, branch 1 again",
    .setHead 1 101, w 1 106 "one, branch 2", .setHead 1 102, w 1 107 "two, branch 1",
    .setHead 1 103, w 1 108 "four", .setHead 1 104, w 1 109 "branch of a branch",
    .setHead 1 108, .setHead 1 108]),
  ("identical content is stored once", defaultChunkSize, [
    .createFile 1 0 "a.txt", .createFile 2 0 "b.txt", keepAll 1, keepAll 2, w 1 101 "same", w 2 102 "same",
    w 1 103 "other", w 1 104 "same", w 2 105 ""]),
  ("content is split into chunks", 4, [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "abcd", w 1 102 "abcdefghij", w 1 103 "",
    w 1 104 "äöü", w 1 105 "x"]),
  ("revert copies an old version", defaultChunkSize, [
    .createFile 1 0 "avatar", keepAll 1, w 1 101 "jpeg bytes" "image/jpeg", w 1 102 "png bytes" "image/png",
    .revert 1 101 103 (some "Back to the JPEG") none .likeCurrent, .revert 1 102 104 none none .likeCurrent,
    .revert 1 999 105 none none .likeCurrent]),
  ("only files have content", defaultChunkSize, [
    .createFolder 1 0 "F", w 1 101 "x", w 0 102 "x", w 7 103 "x", .setHead 0 101,
    .createFile 2 1 "a.txt", w 2 104 "x", .setHead 1 104, .revert 1 104 105 none none .likeCurrent]),
  ("versions must belong to the file", defaultChunkSize, [
    .createFile 1 0 "a.txt", .createFile 2 0 "b.txt", w 1 101 "a", w 2 102 "b",
    .setHead 1 102, .setHead 1 999, .revert 1 102 103 none none .likeCurrent, .setHead 1 101]),
  ("read-only files keep their content", defaultChunkSize, [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", w 1 102 "two", .setWritable 1 false,
    w 1 103 "three", .setHead 1 101, .revert 1 101 104 none none .likeCurrent, .rename 1 "b.txt",
    .setWritable 1 true, .setHead 1 101]),
  ("no content changes in the trash", defaultChunkSize, [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", keepAll 2, w 2 101 "one", w 2 102 "two",
    .softDelete 1, w 2 103 "three", .setHead 2 101, .revert 2 101 104 none none .likeCurrent,
    .restore 1 none, w 2 105 "three"]),
  ("version IDs are unique and never return", defaultChunkSize, [
    .createFile 1 0 "a.txt", w 1 101 "one", w 1 101 "again", w 1 1 "again",
    .createFolder 101 0 "F", .createFile 2 0 "b.txt", w 2 102 "b", purgeAt 2,
    w 1 102 "again", .createFolder 102 0 "G", .setHead 1 102]),
  ("media types", defaultChunkSize, [
    .createFile 1 0 "a", w 1 101 "x" "text/plain", w 1 102 "x" "application/vnd.example+json",
    w 1 103 "x" "text/plain; charset=utf-8", w 1 104 "x" "TEXT/Plain",
    w 1 105 "x" "", w 1 106 "x" "text", w 1 107 "x" "text/", w 1 108 "x" "/plain",
    w 1 109 "x" "text/plain/x", w 1 110 "x" "text/pl ain", w 1 111 "x" "text/plain; ä=1",
    w 1 112 "x" "-text/plain", w 1 113 "x" "text/-plain", w 1 114 "x" "text/plain; a=\x7F",
    w 1 115 "x" "application/x!#$&^_.+-y", w 1 116 "x" "text/plain; a=1; b=ä",
    w 1 117 "x" " text/plain", w 1 118 "x" "text/plain "]),
  ("comments and authors", defaultChunkSize, [
    .createFile 1 0 "a", .write 1 101 "x" txt (some "") (some "") .likeCurrent,
    .write 1 102 "x" txt (some (String.ofList (List.replicate 65536 'c'))) none .likeCurrent,
    .write 1 103 "x" txt (some (String.ofList (List.replicate 65537 'c'))) none .likeCurrent,
    .write 1 104 "x" txt none (some (String.ofList (List.replicate 512 'ä'))) .likeCurrent,
    .write 1 105 "x" txt none (some (String.ofList (List.replicate 513 'ä'))) .likeCurrent,
    .revert 1 101 106 none (some tooLongAuthor) .likeCurrent]),
  ("the first failing check wins for content", defaultChunkSize, [
    .createFile 1 0 "a", w 1 101 "x", .createFolder 2 0 "F", .write 9 101 "x" "bad" (some "") none .likeCurrent,
    .write 9 9 "x" "bad" none none .likeCurrent, .write 9 102 "x" txt none (some tooLongAuthor) .likeCurrent,
    w 9 102 "x", w 2 102 "x", .setWritable 1 false, .softDelete 1, w 1 102 "x",
    .setHead 9 999, .setHead 2 999, .setHead 1 999, .revert 1 999 1 none none .likeCurrent]),
  ("check order: media type before text, text before the file", defaultChunkSize, [
    .createFile 1 0 "a", w 1 101 "x", .write 1 102 "x" "bad" none (some tooLongAuthor) .likeCurrent,
    .revert 9 999 102 none (some tooLongAuthor) .likeCurrent, .revert 1 999 102 none (some tooLongAuthor) .likeCurrent,
    .createFolder 2 0 "F", .createFile 3 2 "b", w 3 103 "y", .setWritable 3 false, .softDelete 2,
    .revert 3 101 104 none (some tooLongAuthor) .likeCurrent, .revert 3 101 104 none none .likeCurrent, .revert 3 103 104 none none .likeCurrent,
    .restore 2 none, .revert 3 103 104 none none .likeCurrent]),
  ("hard delete buries versions", defaultChunkSize, [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", w 2 101 "one", w 2 102 "two",
    .createFile 3 0 "b.txt", w 3 103 "one", purgeAt 1, w 3 101 "x", .setHead 3 102,
    w 3 1 "x", .revert 3 103 2 none none .likeCurrent]),
  ("inputs at their limits", defaultChunkSize, [
    .createFile 1 0 "a",
    w 1 101 "x" ("text/" ++ String.ofList (List.replicate 250 'x')),
    w 1 102 "x" ("text/" ++ String.ofList (List.replicate 251 'x')),
    w 1 103 "x" "text/plain;\tq=1", w 1 104 "x" "text/plain;", w 1 105 "x" "text/plain;q=1",
    .write 1 106 "x" txt (some (String.ofList (List.replicate 32768 'ä'))) none .likeCurrent,
    .write 1 107 "x" txt (some (String.ofList (List.replicate 32769 'ä'))) none .likeCurrent,
    .createFile 2 0 "next\u0085line", .createFile 3 0 "zero\u200Bwidth"]),
  ("create a file with content", defaultChunkSize, [
    cw 1 0 "a.txt" 101 "hello", .setKeepCopies 1 (some 0), w 1 102 "hello again", .createFolder 2 0 "F",
    .createFileWithContent 3 2 "b.md" false 103 "# B" md (some "First") (some "Jane Doe") .likeCurrent,
    cw 4 0 "empty" 104 "", cw 5 2 "same" 105 "hello", .setHead 1 101, w 1 106 "branch"]),
  ("create a file with content in chunks", 4, [
    cw 1 0 "a" 101 "abcd", cw 2 0 "b" 102 "abcdefghij", cw 3 0 "c" 103 "abcdefghij", cw 4 0 "d" 104 "äöü"]),
  ("create with content: the create checks come first", defaultChunkSize, [
    .createFolder 1 0 "F", .createFile 2 0 "a.txt", w 2 101 "x", .createFolder 3 0 "T", .softDelete 3,
    .createFile 4 0 "gone", purgeAt 4,
    -- each also breaks every check after its own
    cw 1 0 "a.txt" 101 "x" "bad", cw 101 0 "a.txt" 101 "x" "bad", cw 4 0 "a.txt" 101 "x" "bad",
    cw 5 0 "" 101 "x" "bad", cw 5 0 "a/b" 101 "x" "bad", cw 5 99 "a.txt" 101 "x" "bad",
    cw 5 2 "a.txt" 101 "x" "bad", cw 5 3 "a.txt" 101 "x" "bad", cw 5 0 "a.txt" 101 "x" "bad",
    cw 5 0 "a.txt" 4 "x" "bad", cw 5 0 "a.txt" 105 "x",
    -- the create checks pass: the write checks, in their order
    cw 5 0 "b.txt" 101 "x" "bad", cw 5 0 "b.txt" 5 "x" "bad", cw 5 0 "b.txt" 4 "x" "bad",
    .createFileWithContent 5 0 "b.txt" false 105 "x" "bad" none (some tooLongAuthor) .likeCurrent,
    .createFileWithContent 5 0 "b.txt" false 105 "x" txt none (some tooLongAuthor) .likeCurrent,
    cw 5 3 "b.txt" 105 "x",
    -- nothing was left behind: the same IDs and name work
    cw 5 0 "b.txt" 105 "x", cw 5 0 "c.txt" 106 "x", cw 6 0 "c.txt" 5 "x"]),
  ("create with content: inputs at their limits", defaultChunkSize, [
    cw 1 0 (longName 127 ++ "a") 101 "x", cw 2 0 (longName 128) 102 "x",
    cw 2 0 "m" 102 "x" ("text/" ++ chars 250 'x'), cw 3 0 "n" 103 "x" ("text/" ++ chars 251 'x'),
    .createFileWithContent 3 0 "c" false 103 "x" txt (some (chars 65536 'c')) none .likeCurrent,
    .createFileWithContent 4 0 "d" false 104 "x" txt (some (chars 65537 'c')) none .likeCurrent,
    .createFileWithContent 4 0 "e" false 104 "x" txt none (some (chars 1024 'a')) .likeCurrent,
    .createFileWithContent 5 0 "f" false 105 "x" txt none (some tooLongAuthor) .likeCurrent,
    .createFileWithContent 5 0 "g" false 105 "x" txt (some "") (some "") .likeCurrent]),
  ("create with content is nested at most 255 levels deep", defaultChunkSize, deepChain ++ [
    cw 1000 255 "f" 1001 "x" "bad", cw 1000 254 "f" 1001 "too deep?", cw 1002 255 "f" 1003 "x"]),
  ("version strings are limited to 255 bytes", defaultChunkSize, longVersionChain ++ [
    .revert 1 1000 2000 none none .likeCurrent, .setWritable 1 false, w 1 2001 "x",
    .setWritable 1 true, .setHead 1 1000, w 1 2002 "short again"]),
  -- each step fails two neighbouring checks and expects the first one's code
  ("the first of two failing checks wins: content", defaultChunkSize, [
    .createFolder 1 0 "Gone", .softDelete 1, w 1 101 "x", .createFile 2 0 "gone.txt", .softDelete 2,
    cw 3 2 "a" 103 "x", .createFileWithContent 4 1 "s" true 104 "x" txt none none .likeCurrent]),
  ("create with content: the nesting limit before the version's ID", defaultChunkSize, deepChain ++ [
    cw 300 255 "f" 1 "x"])
]

def contents : List String := ["", "a", "hello", "hello, world", "äöü ✓", "a longer text of some bytes"]
def mediaTypes : List String := [txt, md, "image/png", "application/octet-stream"]
def badMediaTypes : List String := ["", "text", "text/pl ain"]
def notes : List (Option String) := [none, none, some "", some "a comment"]
/-- Authors, one of them over the 1 KiB limit. (Comments over 64 KiB are left to
the scenarios, to keep the file small.) -/
def authors : List (Option String) := notes ++ [some tooLongAuthor]

/-- Random step of the content slice: mostly content operations on files that
exist, with some tree operations in between. -/
def randomContentOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 250 then return randomOp s x
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let maxId := s.maxId (signatures := false) (keys := false)
  let (r, x1) := roll x; x := x1
  let file :=
    if r < 60 || files.isEmpty then (if r < 30 then rootId else maxId + 7)
    else pick files x
  let own := (s.versionsOf file).map (·.id)
  let (r, x1) := roll x; x := x1
  let version :=
    if r < 80 || own.isEmpty then
      (if r < 40 && !s.versions.isEmpty then pick (s.versions.map (·.id)) x else maxId + 9)
    else pick own x
  let (r, x1) := roll x; x := x1
  let vid :=
    if r < 20 && !s.tombstones.isEmpty then pick s.tombstones x
    else if r < 40 && !s.versionTombstones.isEmpty then pick (s.versionTombstones.map (·.id)) x
    else if r < 80 && !s.versions.isEmpty then pick (s.versions.map (·.id)) x
    else maxId + 1
  let (r, x1) := roll x; x := x1
  let mediaType := if r < 60 then pick badMediaTypes x else pick mediaTypes x
  let (_, x1) := roll x; x := x1
  let content := pick contents x
  let (_, x1) := roll x; x := x1
  let comment := pick notes x
  let (_, x1) := roll x; x := x1
  let createdBy := pick authors x
  let op : Time → Op :=
    weighted kind [
      (650, .write file vid content mediaType comment createdBy .likeCurrent),
      (150, .setHead file version),
      (100, .revert file version vid comment createdBy .likeCurrent),
      (50, .setWritable file (kind % 2 == 0)),
      (25, .createFile (maxId + 1) rootId (pick validNames x))]
      (.createFileWithContent (maxId + 1) rootId (pick validNames x) false
        (if vid == maxId + 1 then maxId + 2 else vid) content mediaType comment createdBy .likeCurrent)
  return (op, x)

def contentCodes : List String :=
  [.notFound, .idTaken, .hardDeleted, .notAFile, .inTrash, .notWritable, .invalidMediaType,
   .invalidText, .versionTooLong, .invalidName, .notAFolder, .nameTaken, .nestedTooDeep, .locked].map Error.code ++
  ["INVALID_RANGE"]
