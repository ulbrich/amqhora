/-
Byte ranges and writes in pieces, part of the content slice (`content.json`).
-/
import Vectors.Copy

open Lean (Json ToJson toJson)
open Amqhora

def wp (file vid : Id) (pieces : List String) (sealing := Sealing.likeCurrent) : Time → Step :=
  .writePieces sealing file vid pieces

def cp (id parent : Id) (name : String) (vid : Id) (pieces : List String) (mediaType := txt)
    (sealing := Sealing.likeCurrent) (nameSealed := false) : Time → Step :=
  .createPieces id parent name nameSealed vid pieces mediaType sealing

/-- Byte ranges and writes in pieces, with their chunk size. -/
def rangeScenarios : List (String × Nat × List (Time → Step)) := [
  ("read byte ranges", 4, [
    -- 10 bytes in chunks of 4, 4 and 2
    o (.createFile 1 0 "a.txt"), o (keepAll 1), o (w 1 101 "abcdefghij"),
    rr 1 0 none, rr 1 0 (some 10), rr 1 0 (some 4), rr 1 0 (some 1), rr 1 2 (some 7), rr 1 3 (some 9),
    rr 1 4 (some 8), rr 1 5 (some 6), rr 1 8 (some 10), rr 1 9 none, rr 1 6 none,
    -- length 0: at the start, in the middle, at a chunk boundary, at the end
    rr 1 0 (some 0), rr 1 5 (some 5), rr 1 4 (some 4), rr 1 10 none, rr 1 10 (some 10),
    -- outside the content
    rr 1 11 none, rr 1 11 (some 11), rr 1 0 (some 11), rr 1 10 (some 11), rr 1 5 (some 4),
    rr 1 (-1) none, rr 1 (-1) (some 3), rr 1 0 (some (-1)),
    -- an older version, and a range that splits a character
    o (w 1 102 "äöü ✓"), rr 1 1 (some 3), rr 1 7 none, rr 1 2 (some 6) (some 101), rr 1 0 none (some 102),
    rr 1 10 (some 11) (some 101)]),
  ("read byte ranges: the file and version come first", 4, [
    o (.createFolder 1 0 "F"), o (.createFile 2 1 "a.txt"), o (.createFile 3 0 "b.txt"),
    o (keepAll 2), o (w 2 101 "abcdefghij"), o (w 3 102 "xyz"), o (w 2 103 "second"),
    rr 9 0 none, rr 9 (-1) none, rr 1 0 none, rr 1 (-1) none, rr 0 0 none,
    rr 2 0 none (some 102), rr 2 0 none (some 999), rr 2 (-1) none (some 999),
    -- a file without content reads as empty
    o (.createFile 4 0 "empty"), rr 4 0 none, rr 4 0 (some 0), rr 4 1 none, rr 4 0 (some 1), rr 4 (-1) none,
    rr 4 0 none (some 101),
    -- the trash does not stop reading
    o (.softDeleteVersion 2 101), rr 2 2 (some 5) (some 101), o (.softDelete 1), rr 2 0 none,
    rr 2 4 (some 8) (some 101),
    -- a hard-deleted file or version is gone
    o emptyTrashAt, rr 2 0 none (some 101), o (purgeAt 3), rr 3 0 none, rr 3 0 none (some 102)]),
  ("read byte ranges of sealed content", 4, [
    o (pw 10 "pw"), o (sealedFile 1 0 "s.txt"), o (keepAll 1), o (ws 1 101 "abcdefghij"),
    o (.createFile 2 0 "plain.txt"), o (w 2 102 "abcdefghij"),
    rr 1 0 none, rr 1 2 (some 7), rr 1 4 (some 8), rr 1 10 none, rr 1 11 none,
    o (ws 1 103 "klm"), rr 1 1 none, rr 1 3 (some 9) (some 101),
    o lockAt, rr 1 2 (some 7), rr 1 (-1) none, rr 1 0 none (some 101), rr 1 11 none, rr 2 2 (some 7),
    rr 9 0 none, o (unlockPw "pw"), rr 1 0 (some 3), rr 1 0 (some 4) (some 101),
    -- content sealed later reads the same
    o (sealAt 2), rr 2 3 (some 9), o lockAt, rr 2 3 (some 9)]),
  ("write in pieces", 4, [
    o (.createFile 1 0 "a.txt"), o (keepAll 1),
    wp 1 101 ["ab", "cdefg", "", "hij"], rr 1 0 none, rr 1 3 (some 9),
    wp 1 102 ["abcd", "efgh"], rr 1 0 none,
    wp 1 103 ["a", "b", "c", "d", "e", "f", "g", "h", "i"],
    wp 1 104 ["abcdefghijklmnopq"], rr 1 12 none,
    wp 1 105 [], rr 1 0 none, wp 1 106 ["", ""],
    -- the same content as another version is stored once
    o (.createFile 2 0 "b.txt"), wp 2 107 ["abc", "defghij"], o (w 2 108 "abcdefgh"),
    wp 2 109 ["ä", "öü ✓"], rr 2 0 none]),
  ("write sealed content in pieces", 4, [
    o (pw 10 "pw"), o (.createFile 1 0 "a.txt"), o (keepAll 1),
    wp 1 101 ["ab", "cdefg", "", "hij"] .sealed, rr 1 0 none, rr 1 3 (some 9),
    wp 1 102 ["abcd", "efgh"] .sealed, wp 1 103 [] .sealed, wp 1 104 ["abcde", "fghij"] .plain,
    wp 1 105 ["abcdefghij"] .sealed,
    -- by default like the current version: sealed over sealed content, plain over plain
    wp 1 106 ["xy", "z"], o (.setHead 1 104), wp 1 107 ["uv", "w"], o lockAt, rr 1 0 none,
    rr 1 0 none (some 104), rr 1 0 none (some 106)]),
  ("create a file in pieces", 4, [
    cp 1 0 "a.txt" 101 ["ab", "cdefg", "", "hij"], rr 1 0 none, rr 1 3 (some 9),
    cp 2 0 "b.txt" 102 [], rr 2 0 none, cp 3 0 "c.txt" 103 ["abcd", "efgh"],
    -- the same content as another version is stored once
    cp 4 0 "d.txt" 104 ["abcdefghij"], cp 5 0 "e.txt" 105 ["ä", "öü ✓"] md, rr 5 0 none,
    -- the checks of create_file_with_content, in its order; a failure leaves no file
    o (.createFolder 6 0 "F"), o (.softDelete 6), o (purgeAt 3),
    cp 1 9 "" 101 ["a"], cp 3 9 "" 101 ["a"], cp 7 9 "" 101 ["a"], cp 7 9 "x" 101 ["a"],
    cp 7 1 "x" 101 ["a"], cp 7 6 "x" 101 ["a"], cp 7 0 "a.txt" 101 ["a"], cp 7 0 "x" 101 ["a"],
    cp 7 0 "x" 103 ["a"], cp 7 0 "x" 107 ["a"] "bad", cp 7 0 "x" 107 ["a", "b"] txt .sealed,
    cp 7 0 "x" 107 ["a", "b"] txt .likeCurrent true, cp 7 0 "x" 107 ["a", "b"], rr 7 0 none]),
  ("create a sealed file in pieces", 4, [
    o (pw 10 "pw"), cp 1 0 "s.txt" 101 ["ab", "cdefg", "", "hij"] txt .sealed true, rr 1 0 none,
    cp 2 0 "t.txt" 102 ["abcdefghij"] txt .sealed, cp 3 0 "u.txt" 103 [] txt .likeCurrent true,
    -- a new file has no current version: like it is plain
    cp 5 0 "w.txt" 105 ["p", "q"] txt .plain true,
    o lockAt, rr 1 2 (some 7), rr 5 0 none, cp 4 0 "v.txt" 104 ["x"] txt .sealed,
    cp 4 0 "v.txt" 104 ["x"] txt .likeCurrent true,
    cp 4 0 "v.txt" 104 ["x"] "bad" .sealed, o (unlockPw "pw"), cp 4 0 "v.txt" 104 ["x", "y"] txt .sealed true]),
  ("read a version of a folder", defaultChunkSize, [o (.createFolder 1 0 "F"), rr 1 0 none (some 999)])
]
