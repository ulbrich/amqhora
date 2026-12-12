/-
Amqhora specification: metadata for people and LLMs.

* **Node properties** (`node_properties`): text values under keys of 1 to 255
  bytes, at most 64 KiB, on any node, the root included (properties of the
  whole container belong in `container_properties`). They live outside the node
  row: setting one moves no timestamp and no `changeCount`. They are metadata,
  like the name, so the trash and `isWritable` (which freezes content only,
  README 2.6) do not stop them. Hard delete removes them (`removeNodes`), copy
  copies them.
* **The register of extension tables** (`extension_tables`): what each
  app-defined table `x_…` or `cache_…` is for. Registering does not need the
  table to exist.
* **Search**: a read, not an `Op`, like the byte-range reads. The libraries use
  an FTS5 table; the model is a simple reference that the conformance tests
  compare with it on plain queries (`search`).

The checks follow the order rule in `Tree.lean`: the node, then the arguments.
-/
import Amqhora.Content

namespace Amqhora

/-! ### Node properties -/

namespace State

/-- The value of property `key` of node `id`. -/
def nodeProp? (s : State) (id : Id) (key : String) : Option String :=
  (s.nodeProps.find? fun p => p.node == id && p.key == key).map (·.value)

/-- The properties without the one of node `id` under `key`. -/
def withoutNodeProp (s : State) (id : Id) (key : String) : List NodeProp :=
  s.nodeProps.filter fun p => !(p.node == id && p.key == key)

end State

@[checks] abbrev setNodeProperty.checks (id : Id) (key value : String) (s : State) : List Check :=
  [existsCheck "id" id s] ++ setProperty.checks key value

/-- Set a property of a node. Setting the value it has changes nothing. -/
def setNodeProperty (id : Id) (key value : String) (s : State) : Except Error State :=
  runChecks (setNodeProperty.checks id key value s) fun _ =>
    match s.find? id with
    | some _ =>
      if s.nodeProp? id key == some value then s
      else { s with nodeProps := s.withoutNodeProp id key ++ [⟨id, key, value⟩] }
    | none => s

@[checks] abbrev removeNodeProperty.checks (id : Id) (s : State) : List Check :=
  [existsCheck "id" id s]

/-- Remove a property of a node; a key that is not set changes nothing. -/
def removeNodeProperty (id : Id) (key : String) (s : State) : Except Error State :=
  runChecks (removeNodeProperty.checks id s) fun _ =>
    match s.find? id with
    | some _ => if (s.nodeProp? id key).isNone then s else { s with nodeProps := s.withoutNodeProp id key }
    | none => s

/-! ### The register of extension tables -/

@[checks] abbrev registerExtension.checks (name purpose : String) (owner : Option String) : List Check :=
  [⟨"name.valid", .invalidTable, !validTableName name⟩,
   ⟨"purpose.valid", .invalidProperty, !validPurpose purpose⟩,
   ⟨"owner.valid", .invalidProperty, !(nonEmpty owner).all validOwner⟩]

/-- Register what an extension table is for, replacing an earlier entry. An
empty owner is none. Registering the same purpose and owner again changes
nothing, not even `changedAt`. -/
def registerExtension (name purpose : String) (owner : Option String) (now : Time) (s : State) :
    Except Error State :=
  runChecks (registerExtension.checks name purpose owner) fun _ =>
    let owner := nonEmpty owner
    if s.extensions.any (fun e => e.name == name && e.purpose == purpose && e.owner == owner) then s
    else { s with extensions := s.extensions.filter (·.name != name) ++ [⟨name, purpose, owner, now⟩] }

/-- Remove a table from the register; a name that is not there changes
nothing. Never fails. -/
def removeExtension (name : String) (s : State) : Except Error State :=
  runChecks [] fun _ =>
    if s.extensions.any (·.name == name) then { s with extensions := s.extensions.filter (·.name != name) }
    else s

/-! ### Search

What is indexed: every node that is not in the trash, but the root and nodes
with a sealed name. A node's document is its name, its properties `title`,
`description`, `purpose` and `tags`, and, for a file, the content of its head
version if that is plain (not sealed), textual (`indexedMediaType`) and at
most 16 MiB. (Content that is not valid UTF-8 is not indexed either; the
model's content is always text.)

The reference matcher: a query is plain words of ASCII letters and digits,
separated by spaces; a node matches when every word, lower-cased, is a token
of its document. Tokens are the runs of ASCII letters, digits and characters
above U+007F, lower-cased. FTS5 accepts more (phrases, operators, prefixes,
and it folds diacritics); the conformance tests use only queries where both
agree. -/

def maxQueryBytes : Nat := 4096
def maxSearchLimit : Nat := 1000
def defaultSearchLimit : Nat := 50
def maxIndexedBytes : Nat := 16 * 1024 * 1024

/-- The node properties that search indexes. -/
def searchedKeys : List String := ["title", "description", "purpose", "tags"]

def asciiLower (c : Char) : Char := if 'A' ≤ c && c ≤ 'Z' then Char.ofNat (c.toNat + 32) else c

def tokenChar (c : Char) : Bool := c.isAlphanum || c.toNat > 127

/-- The tokens of a text, lower-cased. -/
def tokens (t : String) : List String :=
  ((String.ofList (t.toList.map fun c => if tokenChar c then asciiLower c else ' ')).splitOn " ").filter
    (!·.isEmpty)

/-- The words of a query, lower-cased. -/
def queryWords (q : String) : List String :=
  ((q.splitOn " ").filter (!·.isEmpty)).map (String.map asciiLower)

/-- A query of the reference: 1 to 4,096 bytes of ASCII letters, digits and
spaces with at least one word. Anything else is `INVALID_QUERY` in the model;
FTS5 refuses only some of it, and the tests use only those. -/
def validQuery (q : String) : Bool :=
  q.utf8ByteSize ≤ maxQueryBytes && !(queryWords q).isEmpty && q.toList.all fun c => c.isAlphanum || c == ' '

/-- Media types whose content is indexed: `text/*`, JSON, XML, YAML,
JavaScript and TOML, and every `+json` and `+xml` type. Parameters do not
count; case does not matter. -/
def indexedMediaType (m : String) : Bool :=
  let strip (cs : List Char) := cs.dropWhile (· == ' ')
  let t := String.ofList (strip (strip ((m.splitOn ";").headD "").toList).reverse).reverse |>.map asciiLower
  t.startsWith "text/" ||
    ["application/json", "application/xml", "application/yaml", "application/javascript",
     "application/toml"].contains t ||
    t.endsWith "+json" || t.endsWith "+xml"

/-- An ID as 32 lowercase hex digits, as the view `live_nodes` writes a sealed
name in a path. -/
def idHex (n : Id) : String :=
  let hex := String.ofList (Nat.toDigits 16 n)
  String.ofList (List.replicate (32 - hex.length) '0') ++ hex

namespace State

/-- The content search indexes for a node: its head version's, if plain,
textual and at most 16 MiB; else nothing. -/
def indexedContent (s : State) (n : Node) : String :=
  match n.head.bind s.findVersion? with
  | none => ""
  | some v =>
    match s.blobs.find? (·.hash == v.blob) with
    | some b => if !v.sealed && !b.sealed && indexedMediaType v.mediaType && b.size ≤ maxIndexedBytes then b.content
                else ""
    | none => ""

/-- The columns of a node's document. -/
def document (s : State) (n : Node) : List String :=
  n.name :: searchedKeys.map (fun k => (s.nodeProp? n.id k).getD "") ++ [s.indexedContent n]

/-- Whether search indexes a node. -/
def searchable (s : State) (n : Node) : Bool := n.kind != .root && !n.nameSealed && !s.inTrash n.id

/-- A node's path as the view `live_nodes` gives it: names from the root,
a sealed name as its node's ID in braces. -/
def livePath (s : State) (id : Id) : String :=
  let part (i : Id) : String := match s.find? i with
    | some m => if m.nameSealed then "{" ++ idHex i ++ "}" else m.name
    | none => ""
  "/".intercalate (((s.ancestors id).reverse.drop 1 ++ [id]).map part)

end State

/-- One search hit: the node, its head version (files with content only) and
its path. Ranking and snippets are SQLite's and not modelled. -/
structure SearchHit where
  id : Id
  version : Option Id
  path : String
  deriving DecidableEq, Repr

/-- Search: every indexed node that matches, by ID. Fails with
`INVALID_QUERY` for a query outside the reference or a limit outside 1 to
1,000. The libraries return at most `limit` hits, the best first; the tests
never have more matches than the limit. -/
@[checks] abbrev search.checks (query : String) (limit : Nat) : List Check :=
  [⟨"query.valid", .invalidQuery, !validQuery query⟩,
   ⟨"limit.valid", .invalidQuery, !(1 ≤ limit && limit ≤ maxSearchLimit)⟩]

def search (query : String) (limit : Nat) (s : State) : Except Error (List SearchHit) :=
  runChecks (search.checks query limit) fun _ =>
  let words := queryWords query
  let hits := s.nodes.filter fun n =>
    s.searchable n && words.all fun w => ((s.document n).flatMap tokens).contains w
  (hits.mergeSort (fun a b => a.id ≤ b.id)).map fun n => ⟨n.id, n.head, s.livePath n.id⟩

end Amqhora
