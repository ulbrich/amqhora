/-
Amqhora specification: sealed values in extension tables (SPECIFICATION 2.11,
"Values in extension tables").

An app seals single values of its own tables (`x_…`, `cache_…`) with the
container's data key. A sealed value is bound to its place: the table, the
column and the row's primary key. The model keeps the sealed values the
apps' tables hold (`State.values`) with their plain text and the `key_id` they
are sealed with, so that it can say what a `rekey` must do: seal every one
again, whichever app stored it.

`sealValue` is the library's `seal_value` and the app's statement that stores
the result; the libraries never write to an app's table but in `rekey`. A
table or column that cannot hold a sealed value is the language's invalid
argument, not a format error, and not modelled.
-/
import Amqhora.Encryption

namespace Amqhora

/-- The place of a sealed value. -/
structure Place where
  table : String
  column : String
  /-- The row's primary key, in the key's order. -/
  row : List KeyPart
  deriving DecidableEq, Repr, Inhabited

def SealedValue.place (v : SealedValue) : Place := ⟨v.table, v.column, v.row⟩

/-- The sealed value stored at a place. -/
def State.valueAt? (s : State) (p : Place) : Option SealedValue := s.values.find? (·.place == p)

@[checks] abbrev sealValue.checks (p : Place) (s : State) : List Check :=
  [⟨"table.valid", .invalidTable, !validTableName p.table⟩] ++ requireKey true s

/-- Seal a value for a place and store it there, replacing what the place held. -/
def sealValue (p : Place) (plain : String) (s : State) : Except Error State :=
  runChecks (sealValue.checks p s) fun _ =>
    { s with values := s.values.filter (·.place != p) ++ [⟨p.table, p.column, p.row, s.keyId, plain⟩] }

/-- Whether a sealed value opens for a place in this container: it was sealed
for that place, with the data key the container has now. -/
def SealedValue.opensAt (v : SealedValue) (p : Place) (s : State) : Bool := v.place == p && v.keyId == s.keyId

/-- What opening checks. `v` is the value given to open; `none` stands for
bytes that nothing sealed. -/
@[checks] abbrev openValue.checks (p : Place) (v : Option SealedValue) (s : State) : List Check :=
  [⟨"table.valid", .invalidTable, !validTableName p.table⟩] ++ requireKey true s ++
  [⟨"value.opens", .corrupt, !v.any (·.opensAt p s)⟩]

/-- Open a sealed value for a place. A read: it changes nothing. -/
def openValue (p : Place) (v : Option SealedValue) (s : State) : Except Error String :=
  runChecks (openValue.checks p v s) fun _ => (v.map (·.plain)).getD ""

end Amqhora
