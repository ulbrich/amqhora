/-
Amqhora specification: field encryption, the keys.

A container that seals anything has one data key: 32 random bytes with a
16-byte `key_id`. `encryption_keys` stores it only wrapped, once per secret
that unlocks it: a password (Argon2id) or a 256-bit key from the app. The
model compares secrets; the implementations wrap and unwrap the data key
(XChaCha20-Poly1305), checked against published test vectors.

Whether a connection holds the data key (`unlocked`) is not stored: opening a
container leaves it locked. Adding the first secret creates the data key and
unlocks it; every later change of the keys needs it.

What is sealed: names (`createSealed`, then every rename), and content with
comment and author (`writeSealed`, and `revert` of a sealed version), with the
file's previews. A sealed blob is keyed by `contentMac`, a sealed name has a
`nameMac`, both from keys HKDF derives from the data key.
-/
import Amqhora.Signatures

namespace Amqhora

/-- A password of 1 to 1,024 bytes or a key of 32 bytes, and a label of at
most 1 KiB. -/
@[checks] abbrev secretChecks (secret : Secret) (label : Option String) : List Check :=
  [⟨"secret.valid", .invalidKey, !secret.valid⟩,
   ⟨"label.valid", .invalidText, !label.all validCreatedBy⟩]

@[checks] abbrev addKey.checks (wid : Id) (secret : Secret) (label : Option String) (s : State) : List Check :=
  newIdChecks "id" wid s ++ secretChecks secret label ++
  [⟨"container.unlocked", .locked, !s.keys.isEmpty && !s.unlocked⟩]

/-- Add a secret that unlocks the data key. The first one creates the data
key (`dataKey`, `keyId`, from the random source) and unlocks it. A password
is 1 to 1,024 bytes, a raw key 32 bytes (`INVALID_KEY`); `label`, such as
"recovery key", at most 1 KiB (`INVALID_TEXT`). Every later one needs the
key. -/
def addKey (wid : Id) (secret : Secret) (label : Option String) (dataKey : DataKey)
    (keyId : Id) (now : Time) (s : State) : Except Error State :=
  runChecks (addKey.checks wid secret label s) fun _ =>
    let w : KeyWrap := { id := wid, secret, label := nonEmpty label, createdAt := now }
    if s.keys.isEmpty then { s with keys := [w], dataKey := dataKey.bytes, keyId, unlocked := true }
    else { s with keys := s.keys ++ [w] }

@[checks] abbrev unlock.checks (secret : Secret) (s : State) : List Check :=
  [⟨"container.encrypted", .notEncrypted, s.keys.isEmpty⟩,
   ⟨"secret.matches", .wrongKey, !s.keys.any (·.secret == secret)⟩]

/-- Unlock with any of the secrets. Unlocking again changes nothing. -/
def unlock (secret : Secret) (s : State) : Except Error State :=
  runChecks (unlock.checks secret s) fun _ => { s with unlocked := true }

/-- Forget the data key. Never fails. -/
def lock (s : State) : Except Error State :=
  runChecks [] fun _ => { s with unlocked := false }

@[checks] abbrev removeKey.checks (wid : Id) (s : State) : List Check :=
  [⟨"id.exists", .notFound, !s.keys.any (·.id == wid)⟩,
   ⟨"container.unlocked", .locked, !s.unlocked⟩,
   ⟨"id.not_last", .lastKey, s.keys.length == 1⟩]

/-- Remove one wrapping, needing the key. The last one stays: removing it
would make everything sealed unreadable for good. Whoever had the data key
keeps access to existing copies of the file. -/
def removeKey (wid : Id) (s : State) : Except Error State :=
  runChecks (removeKey.checks wid s) fun _ => { s with keys := s.keys.filter (·.id != wid) }

/-- Create a folder or file with a sealed name. -/
def createSealed (kind : NewKind) (id parent : Id) (name : String) (now : Time) (s : State) :
    Except Error State :=
  createNode kind.toKind id parent name true now s

/-- Write sealed content, comment and author. -/
def writeSealed (file vid : Id) (content : String) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) : Except Error State :=
  writeAs true file vid content mediaType comment createdBy now s

/-- A blob sealed with `dataKey`: keyed by the MAC of its plain content. -/
def Blob.sealWith (dataKey : List UInt8) (b : Blob) : Blob :=
  { b with hash := contentMac dataKey b.content, sealed := true }

/-- The versions in the subtree of `id` whose content is plain. -/
abbrev State.plainBelow (s : State) (id : Id) : List Version :=
  s.versions.filter fun v => ((s.subtree id).map (·.id)).contains v.node && !v.sealed

@[checks] abbrev sealNode.checks (id : Id) (s : State) : List Check :=
  [existsCheck "id" id s] ++ requireKey true s ++
  [⟨"versions.not_signed", .signed, (s.plainBelow id).any (s.isSigned ·.id)⟩]

/-- Seal what is plain in a node and everything below it, also in the trash:
names (but never the root's), the content, comment and author of every
version, and previews. Sealing the root seals the whole container. A version
that is signed cannot be sealed: its signature covers what is stored
(`SIGNED`). Plain content no version needs any more is removed at once. A
node counts as changed if anything of it was sealed; its times stay. -/
def sealNode (id : Id) (s : State) : Except Error State :=
  runChecks (sealNode.checks id s) fun _ =>
    match s.find? id with
    | some _ =>
      let sub := (s.subtree id).map (·.id)
      let plain := s.versions.filter fun v => sub.contains v.node && !v.sealed
      let changed := sub.filter fun i =>
        (s.find? i).any (fun n => n.kind != .root && !n.nameSealed) || plain.any (·.node == i) ||
          s.previews.any fun p => p.node == i && !p.sealed
      let sealBlob := fun (h : Hash) =>
        (s.blobs.find? (·.hash == h)).map (Blob.sealWith s.dataKey) |>.getD default
      let versions := s.versions.map fun v =>
        if sub.contains v.node && !v.sealed then { v with blob := (sealBlob v.blob).hash, sealed := true } else v
      let added := (plain.map (sealBlob ·.blob)).filter fun b => !s.blobs.any (·.hash == b.hash)
      let blobs := (s.blobs ++ added.eraseDups).filter fun b =>
        !(plain.any (·.blob == b.hash)) || versions.any (·.blob == b.hash)
      { s with
        nodes := s.nodes.map fun n =>
          if changed.contains n.id then
            { n with nameSealed := n.nameSealed || n.kind != .root, changeCount := bumpChangeCount n.changeCount }
          else n,
        versions, blobs,
        previews := s.previews.map fun p => if sub.contains p.node then { p with sealed := true } else p }
    | none => s

@[checks] abbrev rekey.checks (wid : Id) (secret : Secret) (label : Option String) (s : State) : List Check :=
  newIdChecks "id" wid s ++ secretChecks secret label ++ requireKey true s ++
  [⟨"versions.not_signed", .signed, s.versions.any (fun v => v.sealed && s.isSigned v.id)⟩]

/-- Replace the data key with a new one (`dataKey`, `keyId`, from the random
source), wrapped only with `secret`: every other password and key is removed,
since it wraps the old data key. Everything sealed is sealed again, and
sealed content is keyed by the new key's MAC, so whoever had the old data key
cannot read what is sealed from now on. Needs the old key; a signed sealed
version cannot be sealed again (`SIGNED`). -/
def rekey (wid : Id) (secret : Secret) (label : Option String) (dataKey : DataKey) (keyId : Id)
    (now : Time) (s : State) : Except Error State :=
  runChecks (rekey.checks wid secret label s) fun _ =>
    let resealed := fun (h : Hash) =>
      match s.blobs.find? (·.hash == h) with
      | some b => if b.sealed then (b.sealWith dataKey.bytes).hash else h
      | none => h
    { s with
      keys := [{ id := wid, secret, label := nonEmpty label, createdAt := now }], dataKey := dataKey.bytes, keyId,
      versions := s.versions.map fun v => { v with blob := resealed v.blob },
      blobs := s.blobs.map fun b => if b.sealed then b.sealWith dataKey.bytes else b }

end Amqhora
