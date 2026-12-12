/-
Merging two copies of a container (SPECIFICATION section 6).

A merge is not an `Op`: it combines two states. `merge a b` merges `b` into
`a`. The merged state is a function of the two copies as sets, so it is
symmetric (`merge a b` and `merge b a` dump the same) and idempotent (merging
the result with either copy again changes nothing). The conflict report is
relative to `a`: only what the merge changed in `a` (`Merge.isNew`), so a
merge that changes nothing reports nothing.
`Vectors.lean` checks both for every generated case. Every tie is broken by
data: times, counters, IDs, then the values themselves, never by which copy
came first. Nodes and versions are sorted by ID, and every fix-up step walks
them in an order fixed by the data; the dump sorts everything else.

The steps, in order:

1. Errors, in this order: another container (`OTHER_CONTAINER`); a copy
   whose node with the root's ID is missing, tombstoned, not of type root or
   has a parent (`CORRUPT`, `State.rootSound`); two different data keys
   (`WRONG_KEY`); keys but neither copy unlocked (`LOCKED`).
2. Tombstones: the union; nothing with a tombstone comes back.
3. Nodes: for a node in both copies, the row with the later `changedAt`
   wins (`Node.mergeOrder` breaks ties); `changeCount` and `updatedAt` are
   the larger of the two.
4. Fix-ups of the tree, each a change of the node (`changeCount + 1`) and a
   conflict for the app: a node whose folder was hard-deleted goes to the
   root (`orphaned`); a cycle is broken by moving the node of the cycle that
   was changed last to the root (`cycle`); a node deeper than 255 levels
   moves the node above it that was changed last, and that is not in the root
   already, to the root (`too_deep`); of two live nodes with the same name in
   a folder, the one changed later gets a suffix, `notes (2).md` (`renamed`).
5. Versions: the union, without those of hard-deleted files (they get
   tombstones). A version in both copies is soft-deleted if either copy
   deleted it; it takes the closer parent that still exists, and the longer
   (then larger) version string; sealed content wins over plain unless only
   the plain content is signed.
6. Version strings: a version whose string an earlier version of its file
   (`createdAt`, then ID) or a hard-deleted one uses, or that no longer
   descends from its parent's, gets a new one by the branch rule
   (`renumbered`). If that string would be longer than 255 bytes, the
   version takes the next free number after its parent's last one instead,
   or, if that does not fit either, after the last one of the nearest
   ancestor where it fits, which becomes its parent (`too_long`, see
   `renumber`).
7. Heads: the head of the copy whose file row has the later `updatedAt`
   (then the later version, then the larger ID); one that is gone or in the
   trash gives way to the other copy's head, then to the latest version not
   in the trash. A head in the trash is restored (`restored`). Heads that do
   not descend from one another are a `branch`.
8. Pruning runs again for every writable file.
9. Blobs that a merged version uses; previews, signatures, app properties,
   node properties, the register of extension tables and key wrappings: the
   union.
   Of two previews of a node and size, the newer wins (then the sealed one,
   then the larger image). Previews of sealed content are sealed. A
   signature whose payload no longer matches its version is dropped
   (`unsigned`). Of two values of an app property or of a node's property,
   the larger wins; properties of nodes that are gone go with them. Of two
   entries of the register, the later `changedAt` wins, then the larger
   purpose, then the larger owner (none first). Removing a property or an
   entry is not merged: there is no tombstone for it. Of two
   rows of one key wrapping, the larger label (none first); of two rows of
   one signature, the one whose payload matches its merged version, then the
   larger by payload, public key, signer (none first) and time. Copies made
   by operations never hold two different rows of one wrapping or signature;
   damaged ones can, and the choice must not depend on the side.
-/
import Amqhora.Copy
import Amqhora.Invariants

namespace Amqhora

/-- A conflict the merge fixed, reported to the app: what happened, and to
which node, version or signature. -/
structure Conflict where
  kind : String
  id : Id
  deriving DecidableEq, Repr

namespace Merge

def cmpOpt (a b : Option Nat) : Ordering :=
  match a, b with
  | none, none => .eq
  | none, some _ => .lt
  | some _, none => .gt
  | some x, some y => compare x y

def cmpBool (a b : Bool) : Ordering := compare a.toNat b.toNat

/-- Strings compare by their code points, which is the order of their UTF-8
bytes. -/
def cmpStr (a b : String) : Ordering := compare (a.toList.map (·.toNat)) (b.toList.map (·.toNat))

/-- Lists of bytes compare element by element, a prefix first. -/
def cmpBytes : List UInt8 → List UInt8 → Ordering
  | [], [] => .eq
  | [], _ :: _ => .lt
  | _ :: _, [] => .gt
  | x :: xs, y :: ys => (compare x.toNat y.toNat).then (cmpBytes xs ys)

/-- Which of two rows of a node wins: the later `changedAt`, then the larger
`changeCount`, name, `deletedAt`, parent, `isDeletable`, `isWritable`,
`keepCopies` and `nameSealed`, in that order (`none` and `false` first). -/
def nodeOrder (x y : Node) : Ordering :=
  (compare x.changedAt y.changedAt).then <| (compare x.changeCount y.changeCount).then <|
  (cmpStr x.name y.name).then <| (cmpOpt x.deletedAt y.deletedAt).then <|
  (cmpOpt x.parent y.parent).then <| (cmpBool x.isDeletable y.isDeletable).then <|
  (cmpBool x.isWritable y.isWritable).then <| (cmpOpt x.keepCopies y.keepCopies).then <|
  cmpBool x.nameSealed y.nameSealed

def pickNode (x y : Node) : Node :=
  let w := if nodeOrder x y == .lt then y else x
  { w with changeCount := max x.changeCount y.changeCount, updatedAt := max x.updatedAt y.updatedAt,
           createdAt := min x.createdAt y.createdAt,
           -- a sealed name stays sealed, as sealed content does
           nameSealed := x.nameSealed || y.nameSealed }

/-- The rows of both lists, one per key, sorted by key; `pick` chooses
between two rows with the same key. -/
def unionBy {α : Type} (key : α → Id) (pick : α → α → α) (xs ys : List α) : List α :=
  (((xs.map key) ++ (ys.map key)).eraseDups.mergeSort (· ≤ ·)).filterMap fun i =>
    match xs.find? (key · == i), ys.find? (key · == i) with
    | some x, some y => some (pick x y)
    | some x, none => some x
    | none, some y => some y
    | none, none => none

/-- The larger of two by a key, the second on a tie. -/
def maxBy {α : Type} (lt : α → α → Bool) (x y : α) : α := if lt y x then x else y

/-- Times and IDs as one key: later first, then the larger ID. -/
def later (x y : Time × Id) : Bool := x.1 > y.1 || (x.1 == y.1 && x.2 > y.2)

/-- `none` first, then by code points, which is the order of the UTF-8 bytes. -/
def cmpOptStr (a b : Option String) : Ordering :=
  match a, b with
  | none, none => .eq
  | none, some _ => .lt
  | some _, none => .gt
  | some x, some y => cmpStr x y

/-- Of two rows of one key wrapping, the one with the larger label (none
first); the rest of the row is the same in copies made by operations. -/
def pickKey (x y : KeyWrap) : KeyWrap := if cmpOptStr x.label y.label == .lt then y else x

/-- Of two rows of one signature: the one whose payload matches its merged
version (`fits`), if only one does; then the larger by payload, public
key, signer (none first) and time. (The signature bytes, which come between
payload and public key in the implementations, are not modelled.) -/
def pickSignature (fits : Signature → Bool) (x y : Signature) : Signature :=
  if fits x != fits y then (if fits x then x else y) else
  let o := (cmpStr x.payload y.payload).then <| (cmpStr x.publicKey y.publicKey).then <|
    (cmpOptStr x.signer y.signer).then (compare x.createdAt y.createdAt)
  if o == .lt then y else x

/-! ### The tree -/

/-- Move nodes whose folder was hard-deleted to the root. -/
def fixOrphans (s : State) : State × List Conflict :=
  let ids := s.nodes.map (·.id)
  let lost := s.nodes.filter fun n => n.kind != .root && n.parent.all (!ids.contains ·)
  (lost.foldl (fun t n => t.modify n.id ({ · with parent := some rootId })) s,
   lost.map fun n => ⟨"orphaned", n.id⟩)

/-- The node, of those in `ids`, that was changed last. -/
def changedLast (s : State) (ids : List Id) : Option Id :=
  (ids.filterMap s.find?).foldl (fun acc n =>
    match acc with
    | none => some n.id
    | some m =>
      let mt := ((s.find? m).map (·.changedAt)).getD 0
      if later (n.changedAt, n.id) (mt, m) then some n.id else some m) none

/-- Break cycles: the node of a cycle that was changed last goes to the root.
The root has no parent (`State.rootSound`), so a node moved to it is at depth
1 and on no cycle: each pass breaks one cycle and makes none, and the fuel
(`nodes.length + 1`) is never reached. -/
def fixCycles : Nat → State → List Conflict → State × List Conflict
  | 0, s, acc => (s, acc)
  | fuel + 1, s, acc =>
    match s.nodes.find? (fun n => (s.ancestors n.id).contains n.id) with
    | none => (s, acc)
    | some n =>
      let cycle := n.id :: (s.ancestors n.id).takeWhile (· != n.id)
      match changedLast s cycle with
      | none => (s, acc)
      | some m => fixCycles fuel (s.modify m ({ · with parent := some rootId })) (acc ++ [⟨"cycle", m⟩])

/-- Too deep: of the node and its ancestors that are not in the root, the one
changed last goes to the root. Each pass moves a node that is not in the root
yet, so the fuel is never reached either. -/
def fixDepth : Nat → State → List Conflict → State × List Conflict
  | 0, s, acc => (s, acc)
  | fuel + 1, s, acc =>
    match s.nodes.find? (fun n => s.depth n.id > maxDepth) with
    | none => (s, acc)
    | some n =>
      let path := (n.id :: s.ancestors n.id).filter fun i => s.depth i ≥ 2
      match changedLast s path with
      | none => (s, acc)
      | some m => fixDepth fuel (s.modify m ({ · with parent := some rootId })) (acc ++ [⟨"too_deep", m⟩])

/-- The characters of `cs` up to the last dot, and from it; a dot at the start
does not count (`.profile` has no extension). -/
def splitExtension (cs : List Char) : List Char × List Char :=
  match (cs.zipIdx.filter (·.1 == '.')).getLast? with
  | some (_, i) => if i > 0 then (cs.take i, cs.drop i) else (cs, [])
  | none => (cs, [])

def utf8Size (cs : List Char) : Nat := (String.ofList cs).utf8ByteSize

/-- The longest start of `base` that fits in front of `tail` within 255 bytes. -/
def fitBase (base tail : List Char) : List Char :=
  (List.range (base.length + 1)).reverse.map (base.take ·) |>.find? (fun b => utf8Size (b ++ tail) ≤ maxNameBytes)
    |>.getD []

/-- `notes.md` with suffix 2: `notes (2).md`. Too long a name loses
characters at the end of the part before the extension, or, if that is not
enough, of the whole name before the suffix. -/
def suffixed (name : String) (k : Nat) : String :=
  let cs := name.toList
  let (base, ext) := splitExtension cs
  let tag := s!" ({k})".toList
  if utf8Size (tag ++ ext) ≤ maxNameBytes then String.ofList (fitBase base (tag ++ ext) ++ tag ++ ext)
  else String.ofList (fitBase cs tag ++ tag)

/-- Give each of two live nodes with the same name in a folder, but the one
changed first, the first free suffix. -/
def fixNames (s : State) : State × List Conflict :=
  let order := (s.nodes.filter (fun n => n.kind != .root && n.deletedAt.isNone)).mergeSort
    fun x y => !later (x.changedAt, x.id) (y.changedAt, y.id)
  order.foldl (fun (t, acc) n0 =>
    match t.find? n0.id, n0.parent with
    | some n, some p =>
      let clash := t.nodes.any fun m =>
        m.id != n.id && m.parent == some p && m.name == n.name && m.deletedAt.isNone &&
          later (n.changedAt, n.id) (m.changedAt, m.id)
      if !clash then (t, acc) else
      let k := ((List.range (t.nodes.length + 2)).map (· + 2)).find?
        (fun k => !t.nameTaken p (suffixed n.name k) n.id) |>.getD 2
      (t.modify n.id ({ · with name := suffixed n.name k }), acc ++ [⟨"renamed", n.id⟩])
    | _, _ => (t, acc)) (s, [])

/-! ### Versions -/

/-- The nearest of `p` and its ancestors in either copy that `live` has; of
two, the later one, which is the closer. -/
def resolveParent (a b : State) (live : List Id) : Nat → Option Id → Option Id
  | 0, _ => none
  | _, none => none
  | fuel + 1, some p =>
    if live.contains p then some p else
    let up := [a.findVersion? p, b.findVersion? p].filterMap id |>.map fun v =>
      resolveParent a b live fuel v.parent
    let key (i : Id) : Time × Id :=
      (((a.findVersion? i).orElse (fun _ => b.findVersion? i)).map (·.createdAt) |>.getD 0, i)
    up.filterMap id |>.foldl (fun acc i =>
      match acc with
      | none => some i
      | some j => if later (key i) (key j) then some i else some j) none

/-- Of two strings for one version, the longer, then the larger. -/
def laterString (x y : String) : String :=
  if x.utf8ByteSize != y.utf8ByteSize then (if x.utf8ByteSize > y.utf8ByteSize then x else y)
  else if cmpStr x y == .lt then y else x

/-- Of two rows of a version: in the trash if either is; the longer version
string; the sealed content unless only the plain content is signed
(`covered`). The parent is set later. -/
def pickVersion (covered : Version → Bool) (x y : Version) : Version :=
  let content :=
    if x.blob == y.blob then x
    else
      let (sealedRow, plainRow) := if x.sealed then (x, y) else (y, x)
      if covered plainRow && !covered sealedRow then plainRow else sealedRow
  { content with deletedAt := if cmpOpt x.deletedAt y.deletedAt == .lt then y.deletedAt else x.deletedAt,
                 version := laterString x.version y.version }

/-- Every version above `v` in `s`. -/
def versionAncestors (s : State) : Nat → Option Id → List Id
  | 0, _ => []
  | _, none => []
  | fuel + 1, some p => p :: versionAncestors s fuel ((s.findVersion? p).bind (·.parent))

/-- `q` with its last number replaced by `m`: `2.1.4`, 7 → `2.1.7`. -/
def withLast (q : String) (m : Nat) : String :=
  ".".intercalate ((q.splitOn ".").dropLast ++ [toString m])

/-- The last number of a version string. -/
def lastNumber (q : String) : Nat := ((q.splitOn ".").getLast?.getD "").toNat!

/-- How a merge renumbers `v`: its new parent, its new string, and whether
the branch rule gave a string longer than 255 bytes (`too_long`).

* Without a parent: the smallest number the file never used.
* With parent `p`: the branch rule of `nextVersion` (`p` increased, or
  `p.b.1`).
* If that is longer than 255 bytes: the smallest unused string that has
  `p`'s numbers with a larger last one, as a child that increases the last
  number has (`…1.100` → `…1.102` when `…1.101` is taken). The string
  stays at `p`'s length or grows by a digit; if even that is too long, the
  same at `p`'s parent, then its parent, and the first ancestor `q` where it
  fits becomes the version's parent (`descendsFrom` holds for the new pair).
  The smallest unused number after `q`'s is among the next `used.length + 1`;
  a larger one is never shorter, so only the smallest needs to fit. If no
  ancestor has room, the version loses its parent and takes the smallest
  unused number, as without one. -/
def renumber (s : State) (v : Version) : Option Id × String × Bool :=
  let t := { s with versions := s.versions.filter (·.id != v.id) }
  let used := t.usedVersions v.node
  let top := ((List.range (used.length + 1)).map (toString <| · + 1)).find? (!used.contains ·) |>.getD "1"
  match v.parent.bind t.findVersion? with
  | none => (none, top, false)
  | some p =>
    let w := nextVersion t v.node (some p)
    if w.utf8ByteSize ≤ maxVersionBytes then (some p.id, w, false) else
    let chain := (versionAncestors t t.versions.length (some p.id)).filterMap t.findVersion?
    let room (q : Version) : Option String :=
      ((List.range (used.length + 1)).map (withLast q.version <| lastNumber q.version + 1 + ·)).find?
        (!used.contains ·) |>.filter (·.utf8ByteSize ≤ maxVersionBytes)
    match chain.findSome? fun q => (room q).map (q.id, ·) with
    | some (q, x) => (some q, x, true)
    | none => (none, top, true)

/-- Renumber versions whose string is taken or no longer descends from their
parent's: parents before their children (device clocks may disagree), then the
earliest first. A version for which the branch rule gives a string longer
than 255 bytes gets one by the fallback of `renumber` and is reported as
`too_long` instead of `renumbered`. -/
def fixVersionStrings (s : State) : State × List Conflict :=
  let depth (v : Version) := (versionAncestors s s.versions.length v.parent).length
  let order := (s.versions.mergeSort fun x y =>
    depth x < depth y || (depth x == depth y && !later (x.createdAt, x.id) (y.createdAt, y.id))).map (·.id)
  order.foldl (fun (t, acc) id =>
    match t.findVersion? id with
    | none => (t, acc)
    | some v =>
      let taken := t.versions.any (fun w =>
          w.id != v.id && w.node == v.node && w.version == v.version &&
            later (v.createdAt, v.id) (w.createdAt, w.id)) ||
        t.versionTombstones.any (fun g => g.node == v.node && g.version == v.version)
      let parentString := (v.parent.bind t.findVersion?).map (·.version)
      if !taken && State.descendsFrom parentString v.version then (t, acc) else
      let (parent, w, long) := renumber t v
      ({ t with versions := t.versions.map fun x => if x.id == id then { x with version := w, parent } else x },
       acc ++ [⟨if long then "too_long" else "renumbered", id⟩])) (s, [])

/-- Choose each file's head (step 7). -/
def fixHeads (a b : State) (s : State) : State × List Conflict :=
  let files := s.nodes.filter (·.kind == .file)
  files.foldl (fun (t, acc) n =>
    let own := t.versionsOf n.id
    let rows := [a.find? n.id, b.find? n.id].filterMap id
    let created (i : Id) : Time := ((t.findVersion? i).map (·.createdAt)).getD 0
    let heads := rows.filterMap fun r =>
      r.head.bind fun h => if own.any (·.id == h) then some (r.updatedAt, created h, h) else none
    let better (x y : Time × Time × Id) : Bool :=
      x.1 > y.1 || (x.1 == y.1 && later x.2 y.2)
    let ranked := heads.mergeSort better |>.map (·.2.2)
    let alive (i : Id) := own.any fun v => v.id == i && v.deletedAt.isNone
    let latest (vs : List Version) := (vs.mergeSort fun x y => later (x.createdAt, x.id) (y.createdAt, y.id)).head?
    let choice :=
      (ranked.find? alive).orElse fun _ =>
      ((latest (own.filter (·.deletedAt.isNone))).map (·.id)).orElse fun _ =>
      ranked.head?.orElse fun _ => (latest own).map (·.id)
    let distinct := ranked.eraseDups
    let fuel := t.versions.length
    let branch := match distinct with
      | [x, y] =>
        !(versionAncestors t fuel ((t.findVersion? x).bind (·.parent))).contains y &&
          !(versionAncestors t fuel ((t.findVersion? y).bind (·.parent))).contains x
      | _ => false
    let restore := choice.any (!alive ·)
    let t1 := { t with
      nodes := t.nodes.map fun m => if m.id == n.id then { m with head := choice } else m,
      versions := t.versions.map fun v =>
        if restore && choice == some v.id then { v with deletedAt := none } else v }
    (t1, acc ++ (if branch then [⟨"branch", n.id⟩] else []) ++
      (if restore then [⟨"restored", choice.getD 0⟩] else []))) (s, [])

/-- Whether conflict `c`, which the fix-ups found, is new to `a`, the copy
merged into (`b` is the other copy, `s` the state after step 7). A merge
reports only what it changed in `a`, so merging again, or merging a copy
that `a` already holds, reports nothing:

* `renamed`: the node is new to `a`, or its name in `a` differs.
* `cycle`, `too_deep`, `orphaned`: the node is new to `a`, or its parent in
  `a` differs.
* `renumbered`, `too_long`: the version is new to `a`, or its string or
  parent in `a` differs.
* `restored`: the version is new to `a`, or in the trash in `a`.
* `branch`: `a`'s head is no longer the head, or `b`'s head is new to `a`
  (the merge added the second tip, or made `a`'s head one).
* `unsigned`: `a` has the signature.

The merged state does not depend on the order of the copies; the report
does. -/
def isNew (a b s : State) (c : Conflict) : Bool :=
  match c.kind with
  | "renamed" => (a.find? c.id).all fun n => (s.find? c.id).any (·.name != n.name)
  | "cycle" | "too_deep" | "orphaned" => (a.find? c.id).all fun n => (s.find? c.id).any (·.parent != n.parent)
  | "renumbered" | "too_long" => (a.findVersion? c.id).all fun v =>
    (s.findVersion? c.id).any fun x => x.version != v.version || x.parent != v.parent
  | "restored" => (a.findVersion? c.id).all (·.deletedAt.isSome)
  | "branch" => !((a.find? c.id).bind (·.head) == (s.find? c.id).bind (·.head) &&
      ((b.find? c.id).bind (·.head)).all fun h => a.versions.any (·.id == h))
  | "unsigned" => a.signatures.any (·.id == c.id)
  | _ => true

end Merge

/-- What a merge needs of each copy's root: the node with the root's ID exists,
has no tombstone, is of type root and has no parent. Operations keep this
(`onlyRoot`); a damaged file may not. -/
def State.rootSound (s : State) : Bool :=
  !s.tombstones.contains rootId && (s.find? rootId).any fun r => r.kind == .root && r.parent.isNone

/-- What `merge` checks first, in this order (SPECIFICATION section 6, step 1). -/
@[checks] abbrev merge.checks (a b : State) : List Check :=
  [⟨"from.same_container", .otherContainer, a.containerId != b.containerId⟩,
   ⟨"roots.intact", .corrupt, !a.rootSound || !b.rootSound⟩,
   ⟨"from.same_data_key", .wrongKey, !a.keys.isEmpty && !b.keys.isEmpty && a.keyId != b.keyId⟩,
   ⟨"container.unlocked", .locked, (!a.keys.isEmpty || !b.keys.isEmpty) && !(a.unlocked || b.unlocked)⟩]

open Merge in
/-- The merged state and the conflicts, once the checks pass. -/
def merge.effect (a b : State) : State × List Conflict := Id.run do
  let tombstones := (a.tombstones ++ b.tombstones).eraseDups.mergeSort (· ≤ ·)
  -- one tombstone per ID; a merge may have renumbered the version on one side
  let versionTombstones := unionBy (·.id)
    (fun x y => if laterString x.version y.version == x.version then x else y)
    a.versionTombstones b.versionTombstones
  let keyed := if a.keys.isEmpty then b else a
  -- 3: nodes
  let nodes := (unionBy (·.id) pickNode a.nodes b.nodes).filter (!tombstones.contains ·.id)
    |>.map ({ · with head := none })
  let blobs := a.blobs ++ b.blobs.filter fun x => !a.blobs.any (·.hash == x.hash)
  let base : State := {
    nodes, tombstones, versionTombstones, blobs,
    chunkSize := max a.chunkSize b.chunkSize, containerId := a.containerId,
    keys := unionBy (·.id) pickKey a.keys b.keys, dataKey := keyed.dataKey, keyId := keyed.keyId,
    unlocked := a.unlocked || b.unlocked }
  -- 4: the tree
  let (s, c1) := fixOrphans base
  let (s, c2) := fixCycles (s.nodes.length + 1) s []
  let (s, c3) := fixDepth (s.nodes.length + 1) s []
  let (s, c4) := fixNames s
  -- 5: versions; every row of a signature counts for `covered`
  let covered (v : Version) : Bool :=
    (a.signatures ++ b.signatures).any fun g => g.version == some v.id && g.payload == base.versionPayload v
  let rows := unionBy (·.id) (pickVersion covered) a.versions b.versions
    |>.filter fun v => !versionTombstones.any (·.id == v.id)
  let fits (g : Signature) : Bool :=
    g.version.any fun i => (rows.find? (·.id == i)).any (base.versionPayload · == g.payload)
  let signatures := unionBy (·.id) (pickSignature fits) a.signatures b.signatures
  let (kept, lost) := rows.partition fun v => s.nodes.any (·.id == v.node)
  let live := kept.map (·.id)
  let fuel := a.versions.length + b.versions.length + 1
  let versions := kept.map fun v =>
    let ps := [a.findVersion? v.id, b.findVersion? v.id].filterMap id |>.map fun r =>
      resolveParent a b live fuel r.parent
    let key (i : Id) : Time × Id := (((kept.find? (·.id == i)).map (·.createdAt)).getD 0, i)
    { v with parent := ps.filterMap id |>.foldl (fun acc i =>
        match acc with
        | none => some i
        | some j => if later (key i) (key j) then some i else some j) none }
  let s := { s with versions, versionTombstones := versionTombstones ++ lost.map Version.tombstone }
  -- 6, 7, 8
  let (s, c5) := fixVersionStrings s
  let (s, c6) := fixHeads a b s
  let fixed := (c1 ++ c2 ++ c3 ++ c4 ++ c5 ++ c6).filter (isNew a b s)
  let s := (s.nodes.filter fun n => n.kind == .file && n.isWritable).foldl (fun t n => prune n.id t)
    { s with signatures }
  -- 9: the rest
  let pickPreview (x y : Preview) : Preview :=
    let o := (compare x.createdAt y.createdAt).then <| (cmpBool x.sealed y.sealed).then (cmpBytes x.image y.image)
    if o == .lt then y else x
  let previewKey (p : Preview) : Id := p.node * 8192 + p.maxPx
  let previews := (unionBy previewKey pickPreview a.previews b.previews).filter fun p =>
    s.nodes.any (·.id == p.node)
  let s := { s with previews }
  let s := (s.nodes.filter fun n => s.versions.any fun v => v.node == n.id && v.sealed).foldl
    (fun t n => t.sealPreviews n.id) s
  -- signatures of versions that are gone go with them; others must still match
  let (good, bad) := (s.signatures.filter fun g => g.version.all fun v => s.versions.any (·.id == v)).partition
    fun g => g.version.all fun v => (s.findVersion? v).any (s.versionPayload · == g.payload)
  let keysOf (ps : List (String × String)) := ps.map (·.1)
  let properties := ((keysOf a.properties ++ keysOf b.properties).eraseDups).filterMap fun k =>
    match a.properties.lookup k, b.properties.lookup k with
    | some x, some y => some (k, if cmpStr x y == .lt then y else x)
    | some x, none => some (k, x)
    | none, some y => some (k, y)
    | none, none => none
  -- node properties: per node and key the larger value, of nodes that are left
  let nodeProps := ((a.nodeProps ++ b.nodeProps).map fun p => (p.node, p.key)).eraseDups.filterMap fun (n, k) =>
    if !s.nodes.any (·.id == n) then none else
    match a.nodeProp? n k, b.nodeProp? n k with
    | some x, some y => some ⟨n, k, if cmpStr x y == .lt then y else x⟩
    | some x, none => some ⟨n, k, x⟩
    | none, some y => some ⟨n, k, y⟩
    | none, none => none
  -- the register: per name the later entry, then the larger purpose and owner
  let pickExtension (x y : Extension) : Extension :=
    let o := (compare x.changedAt y.changedAt).then <| (cmpStr x.purpose y.purpose).then (cmpOptStr x.owner y.owner)
    if o == .lt then y else x
  let extensions := ((a.extensions ++ b.extensions).map (·.name)).eraseDups.filterMap fun name =>
    match a.extensions.find? (·.name == name), b.extensions.find? (·.name == name) with
    | some x, some y => some (pickExtension x y)
    | some x, none => some x
    | none, some y => some y
    | none, none => none
  let conflicts := (fixed ++ (bad.map (fun g => (⟨"unsigned", g.id⟩ : Conflict))).filter (isNew a b s)).mergeSort
    fun x y => x.kind < y.kind || (x.kind == y.kind && x.id ≤ y.id)
  -- only content a merged version uses stays: so plain content that one copy
  -- sealed goes, and merging again brings back nothing
  let blobs := s.blobs.filter fun x => s.versions.any (·.blob == x.hash)
  return ({ s with signatures := good, properties, blobs, nodeProps, extensions }, conflicts)

/-- Merge copy `b` into copy `a` (SPECIFICATION section 6): the merged state and the
conflicts it fixed that are new to `a`. -/
def merge (a b : State) : Except Error (State × List Conflict) :=
  runChecks (merge.checks a b) fun _ => merge.effect a b

end Amqhora
