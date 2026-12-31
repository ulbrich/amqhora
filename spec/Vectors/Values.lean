/-
The slice of sealed values in extension tables (`values.json`): `seal_value`,
`open_value`, and that `rekey` seals every stored value again.
-/
import Vectors.Metadata

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Sealed values in extension tables

Every case first creates the tables of `valueTables` with an `sql` step. The
tables differ in what a `rekey` must handle: one key column or two, in another
order than the columns; integers, text and bytes as keys; a table without a
rowid; `ANY`; names that need quotes; a derived table. -/

def sealAtPlace (p : Place) (plain : String) : Time → Step := fun _ => .op (.sealValue p plain)
/-- Open for `p` what is stored at `stored` (`none`: bytes that nothing sealed). -/
def openAt (p : Place) (stored : Option Place) : Time → Step := fun _ => .openValue p stored
/-- Open what is stored at `p`, there. -/
def openHere (p : Place) : Time → Step := openAt p (some p)

def note (id : List UInt8) (column := "body") : Place := ⟨"x_acme_notes", column, [.blob id]⟩
def entry (seq : Int) (day : String) (column := "entry") : Place := ⟨"x_acme_log", column, [.integer seq, .text day]⟩
def cached (n : Int) : Place := ⟨"cache_acme", "v", [.integer n]⟩
def other (id : Int) (column := "a") : Place := ⟨"x_other", column, [.integer id]⟩

def makeTables : Time → Step := sqlAt valueTablesSql

def valueScenarios : List (String × Nat × List (Time → Step)) := [
  ("seal and open", defaultChunkSize, [
    makeTables, sealAtPlace (note [1]) "x", openAt (note [1]) none, o (pw 10 "pw"),
    sealAtPlace (note [1]) "secret", openHere (note [1]), sealAtPlace (note [1]) "another secret", openHere (note [1]),
    sealAtPlace (note [2]) "", openHere (note [2]), sealAtPlace (note []) "an empty key", openHere (note []),
    sealAtPlace (note [1] "extra") "any", openHere (note [1] "extra"),
    sealAtPlace (note [3]) (chars 70000 'v'), openHere (note [3]), sealAtPlace (note [4]) "äöü € 😀", openHere (note [4]),
    o lockAt, openHere (note [1]), sealAtPlace (note [1]) "x", o (unlockPw "pw"), openHere (note [1])]),
  ("a value opens only at its place", defaultChunkSize, [
    makeTables, o (pw 10 "pw"), sealAtPlace (note [1]) "secret", sealAtPlace (entry 7 "mon") "entry",
    sealAtPlace (other 1) "a", sealAtPlace (other 49) "b",
    openAt (note [1]) none, openAt (note [2]) (some (note [1])), openAt (note [1] "extra") (some (note [1])),
    openAt ⟨"x_other", "body", [.blob [1]]⟩ (some (note [1])), openAt (note [1, 0]) (some (note [1])),
    openAt (note []) (some (note [1])),
    -- the parts of a key: their order, their types and where one ends
    openAt ⟨"x_acme_log", "entry", [.text "mon", .integer 7]⟩ (some (entry 7 "mon")),
    openAt ⟨"x_acme_log", "entry", [.integer 7]⟩ (some (entry 7 "mon")),
    openAt ⟨"x_acme_log", "entry", [.integer 7, .blob "mon".toUTF8.toList]⟩ (some (entry 7 "mon")),
    openAt ⟨"x_acme_log", "entry", [.integer 7, .text "mo", .text "n"]⟩ (some (entry 7 "mon")),
    openAt ⟨"x_other", "a", [.text "1"]⟩ (some (other 49)), openAt ⟨"x_other", "a", [.blob [1]]⟩ (some (other 1)),
    openAt (entry 7 "mon") (some (entry 7 "mon")), openHere (other 1)]),
  ("the checks of values, in order", defaultChunkSize, [
    makeTables, sealAtPlace ⟨"nodes", "name", [.blob [1]]⟩ "x", openAt ⟨"nodes", "name", [.blob [1]]⟩ none,
    sealAtPlace (note [1]) "x", openAt (note [1]) none, o (pw 10 "pw"),
    sealAtPlace (note [1]) "x", sealAtPlace ⟨"", "a", []⟩ "x", sealAtPlace ⟨"x_", "a", [.integer 1]⟩ "x",
    sealAtPlace ⟨"X_acme_notes", "body", [.blob [1]]⟩ "x", sealAtPlace ⟨"encryption_keys", "id", [.blob [1]]⟩ "x",
    openAt ⟨"versions", "comment", [.blob [1]]⟩ (some (note [1])), openAt ⟨"sqlite_schema", "sql", [.integer 1]⟩ none,
    o lockAt, sealAtPlace ⟨"nodes", "name", [.blob [1]]⟩ "x", openAt ⟨"nodes", "name", [.blob [1]]⟩ none,
    sealAtPlace (note [1]) "y", openAt (note [2]) (some (note [1])), openHere (note [1])]),
  -- the rows are stored in another order than a rekey seals them again; the
  -- file has sealed names, content, comments and previews besides
  ("a new data key seals the values of every app again", 4, [
    makeTables, o (pw 10 "pw"), sealAtPlace (other 2 "b \"c\"") "quoted", sealAtPlace (other 10) "ten",
    sealAtPlace (other (-3)) "minus three", sealAtPlace (other 2) "two", sealAtPlace (note [2]) "note two",
    sealAtPlace (note [1, 255]) "longer", sealAtPlace (note [1]) "note one", sealAtPlace (note [255]) "note last",
    sealAtPlace (note [1] "extra") "extra", sealAtPlace (note []) "note empty",
    sealAtPlace (entry 2 "ä") "umlaut", sealAtPlace (entry 2 "Z") "capital", sealAtPlace (entry 2 "a") "small",
    sealAtPlace (entry 1 "z") "first", sealAtPlace (entry (-9007199254740993) "x") "a large number",
    sealAtPlace (entry 2 "") "an empty text", sealAtPlace (cached 5) "derived", sealAtPlace (cached 4) "",
    sqlAt "INSERT INTO x_acme_notes (id, title, body, extra) VALUES (x'77', 'plain', zeroblob(80), 'text'), (x'78', NULL, NULL, 5)",
    o (sealedFile 1 0 "s"), o (ws 1 101 "content of one" (some "c")), o (.setPreview 1 (png 1) 64),
    o (rekeyPw 20 "new"), openHere (note [1]), openHere (note [2]), openHere (other 2 "b \"c\""),
    openHere (entry (-9007199254740993) "x"), openHere (entry 2 "ä"), openHere (cached 5),
    sealAtPlace (note [1]) "newer", o (raw 21 (rawKey 0)), o lockAt, openHere (note [1]), o (rekeyPw 22 "newer"),
    o (unlockRaw (rawKey 0)), o (rekeyPw 23 "newest"), openHere (note [1]), openHere (note [1, 255]),
    openHere (entry 2 "Z"), openHere (cached 4)]),
  ("a rekey that is refused leaves the values", defaultChunkSize, [
    makeTables, o (pw 10 "pw"), sealAtPlace (note [1]) "one", o (sealedFile 1 0 "s"), o (ws 1 101 "x"),
    o (.signVersion 1 101 201 none (pk 0)), o (rekeyPw 20 "new"), openHere (note [1])]),
  ("other operations leave the values", defaultChunkSize, [
    makeTables, o (.createFile 1 0 "a.txt"), o (w 1 101 "x"), o (pw 10 "pw"), sealAtPlace (note [1]) "one",
    o (raw 11 (rawKey 0)), o (removeKeyAt 10), openHere (note [1]), o (sealAt 0), openHere (note [1]),
    o (.softDelete 1), o emptyTrashAt, o lockAt, o (unlockRaw (rawKey 0)), openHere (note [1])])
]

/-- The places of the random cases. -/
def randomPlaces : List Place :=
  [note [1], note [2], note [200], note [1] "extra", entry 1 "a", entry 2 "b", entry (-1) "a" , cached 1, cached (-7),
   other 1, other 1 "b \"c\"", other 300, ⟨"nodes", "name", [.blob [1]]⟩]

/-- Random step of the values slice: sealing and opening values, with every
operation of the encryption slice in between. The first step creates the tables. -/
def randomValueStep (s : State) (x : Nat) : (Time → Step) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 500 then
    let (op, x') := randomEncryptionOp s x
    return (fun t => .op (op t), x')
  let (_, x1) := roll x; x := x1
  let place := pick randomPlaces x
  let (_, x1) := roll x; x := x1
  let plain := pick contents x
  let (r, x1) := roll x; x := x1
  let stored := if r < 100 then none else if r < 400 || s.values.isEmpty then some place
    else some (pick s.values x).place
  let newId := s.maxId + 1
  let step : Time → Step :=
    if kind < 800 then sealAtPlace place plain
    else if kind < 900 then openAt (if r < 700 then place else stored.getD place) (stored.filter fun p => (s.valueAt? p).isSome)
    else if s.keys.isEmpty then o (pw newId "pw")
    else if !s.unlocked then o (unlockPw "pw")
    else o (rekeyPw newId "pw")
  return (step, x)

def runRandomValues (name : String) (seed chunkSize steps : Nat) : Except String CaseResult :=
  runRandomSteps name seed randomValueStep chunkSize steps [makeTables]

def valueCodes : List String :=
  [.invalidTable, .notEncrypted, .locked, .corrupt, .signed].map Error.code
