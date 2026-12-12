/-
Amqhora specification: signatures.

A signature covers one version or the whole container. The model fixes the
exact signed bytes, the payload: JSON in the canonical form of RFC 8785, with
only strings and integers. Implementations sign the payload with Ed25519 and
store both; verifying checks the signature and compares the payload with the
container as it is now.

Scheme `cms` is reserved for CMS signatures (SPECIFICATION 2.10). The libraries do
not make them; verifying a row of that scheme that another program stored
fails with `UNSUPPORTED_VERSION`.

* Scope `version`: the file and version IDs, the content's hash and size, the
  media type, the time, and the comment and author if there are any. Not the
  name or path (files are renamed) and not the version string (merging can
  renumber it).
* Scope `container`: the container ID, the time of signing, and every file
  outside the trash that has content, with its current version and hash.
  Later changes do not make it invalid: verifying says "changed".

Signatures do not make anything read-only. Signed versions are never pruned;
a signed version deleted on purpose (`emptyTrash`, `purge`) takes its
signatures with it.
-/
import Amqhora.Previews

namespace Amqhora

/-! ### RFC 8785 canonical JSON, for strings and integers -/

/-- A JSON string as RFC 8785 writes it: `"` and `\` escaped, the control
characters as `\b`, `\t`, `\n`, `\f`, `\r` or `\u00xx` (lowercase hex), every
other character as it is. -/
def jcsString (s : String) : String :=
  let esc (c : Char) : String :=
    match c with
    | '"' => "\\\""
    | '\\' => "\\\\"
    | '\x08' => "\\b"
    | '\t' => "\\t"
    | '\n' => "\\n"
    | '\x0C' => "\\f"
    | '\r' => "\\r"
    | c =>
      if c.toNat < 0x20 then
        let h := String.ofList (Nat.toDigits 16 c.toNat)
        "\\u00" ++ (if h.length == 1 then "0" ++ h else h)
      else String.singleton c
  "\"" ++ String.join (s.toList.map esc) ++ "\""

/-- A JSON value of a payload: strings, natural numbers, arrays, objects. -/
inductive JValue where
  | str (s : String)
  | num (n : Nat)
  | arr (items : List JValue)
  | obj (fields : List (String × JValue))

/-- Insert into a list sorted by key. -/
def insertByKey (f : String × JValue) : List (String × JValue) → List (String × JValue)
  | [] => [f]
  | g :: rest => if f.1 < g.1 then f :: g :: rest else g :: insertByKey f rest

/-- RFC 8785 text: no white space, object keys sorted. Payload keys are ASCII,
so their order by UTF-16 code units is the order of `<` on strings. -/
partial def JValue.render : JValue → String
  | .str s => jcsString s
  | .num n => toString n
  | .arr items => "[" ++ ",".intercalate (items.map JValue.render) ++ "]"
  | .obj fields =>
    let sorted := fields.foldr insertByKey []
    "{" ++ ",".intercalate (sorted.map fun (k, v) => jcsString k ++ ":" ++ v.render) ++ "}"

/-- An ID as a UUID in its usual text form, lowercase:
`00000000-0000-0000-0000-000000000001`. -/
def uuidText (n : Id) : String :=
  let hex := String.ofList (Nat.toDigits 16 n)
  let h := String.ofList (List.replicate (32 - hex.length) '0') ++ hex
  let part (a b : Nat) := String.ofList ((h.toList.drop a).take (b - a))
  part 0 8 ++ "-" ++ part 8 12 ++ "-" ++ part 12 16 ++ "-" ++ part 16 20 ++ "-" ++ part 20 32

/-! ### Payloads -/

namespace State

/-- What a signature of a version covers. Of a sealed version's comment and
author it covers only their MACs (`comment_mac`, `created_by_mac`), so the
payload, which is stored in clear, gives nothing away. -/
def versionPayload (s : State) (v : Version) : String :=
  let size := ((s.blobs.find? (·.hash == v.blob)).map (·.size)).getD 0
  let text (key : String) : Option String → List (String × JValue)
    | none => []
    | some t => if v.sealed then [(key ++ "_mac", .str (contentMac s.dataKey t))] else [(key, .str t)]
  JValue.render <| .obj <|
    [("scope", .str "version"), ("node_id", .str (uuidText v.node)),
     ("version_id", .str (uuidText v.id)), ("blob_hash", .str v.blob), ("size", .num size),
     ("media_type", .str v.mediaType), ("created_at", .num v.createdAt)] ++
    text "comment" v.comment ++ text "created_by" v.createdBy

/-- Whether the payload of `v` needs the key: it is sealed and has a comment
or author to take the MAC of. -/
def _root_.Amqhora.Version.payloadNeedsKey (v : Version) : Bool :=
  v.sealed && (v.comment.isSome || v.createdBy.isSome)

/-- The files a container signature covers: outside the trash, with content;
sorted by node ID. -/
def signedFiles (s : State) : List JValue :=
  let files := s.nodes.filter fun n => n.kind == .file && n.head.isSome && !s.inTrash n.id
  let sorted := files.toArray.qsort (fun a b => a.id < b.id) |>.toList
  sorted.filterMap fun n => do
    let h ← n.head
    let v ← s.findVersion? h
    return .obj [("node_id", .str (uuidText n.id)), ("version_id", .str (uuidText h)),
                 ("blob_hash", .str v.blob)]

/-- What a signature of the whole container covers, signed at `now`. -/
def containerPayload (s : State) (now : Time) : String :=
  JValue.render <| .obj [
    ("scope", .str "container"), ("container_id", .str (uuidText s.containerId)),
    ("signed_at", .num now), ("files", .arr s.signedFiles)]

/-- What verifying a signature reports about the container as it is now,
given that the signature itself is correct: `valid` if the payload is what
the version or the container is now, `changed` if the container changed since
it was signed. (A payload of a version that no longer matches it, or a wrong
signature, is `invalid`; operations cannot make that happen.) -/
def verifyResult (s : State) (g : Signature) : String :=
  match g.version with
  | some vid =>
    match s.findVersion? vid with
    | some v => if s.versionPayload v == g.payload then "valid" else "invalid"
    | none => "invalid"
  | none => if s.containerPayload g.createdAt == g.payload then "valid" else "changed"

end State

/-- `signer` is a display name, at most 1 KiB like `created_by`. -/
def validSigner (signer : Option String) : Bool := signer.all validCreatedBy

@[checks] abbrev signVersion.checks (file version sid : Id) (signer : Option String) (s : State) : List Check :=
  newIdChecks "new_signature_id" sid s ++
  [⟨"signer.valid", .invalidText, !validSigner signer⟩] ++
  fileNode file s ++ versionOf file version s ++
  [versionNotInTrash version s] ++
  requireKey ((s.findVersion? version).any (·.payloadNeedsKey)) s

/-- Sign one version of a file with the Ed25519 key whose public half `key`
holds (`.cms`: a row of scheme `cms` that another program stored). A version
in the trash cannot be signed. Implementations run these checks in a read
transaction, call the key only if they pass, and run them again in the write
transaction. -/
def signVersion (file version sid : Id) (signer : Option String) (key : SigKey) (now : Time)
    (s : State) : Except Error State :=
  runChecks (signVersion.checks file version sid signer s) fun _ =>
    match s.find? file, s.findVersion? version with
    | some _, some v =>
      { s with signatures := s.signatures ++ [{
        id := sid, version := some version, signer := nonEmpty signer, publicKey := key.publicKey,
        payload := s.versionPayload v, createdAt := now, cms := key.isCms }] }
    | none, _ => s
    | some _, none => s

@[checks] abbrev signContainer.checks (sid : Id) (signer : Option String) (s : State) : List Check :=
  newIdChecks "new_signature_id" sid s ++ [⟨"signer.valid", .invalidText, !validSigner signer⟩]

/-- Sign the whole container as it is now. -/
def signContainer (sid : Id) (signer : Option String) (key : SigKey) (now : Time)
    (s : State) : Except Error State :=
  runChecks (signContainer.checks sid signer s) fun _ =>
    { s with signatures := s.signatures ++ [{
      id := sid, version := none, signer := nonEmpty signer, publicKey := key.publicKey,
      payload := s.containerPayload now, createdAt := now, cms := key.isCms }] }

@[checks] abbrev verify.checks (sid : Id) (s : State) : List Check :=
  [⟨"id.exists", .notFound, (s.signatures.find? (·.id == sid)).isNone⟩] ++
  requireKey ((s.signatures.find? (·.id == sid)).any fun g =>
    ((g.version.bind s.findVersion?).map (·.payloadNeedsKey)).getD false) s ++
  [⟨"id.scheme_supported", .unsupportedVersion, (s.signatures.find? (·.id == sid)).any (·.cms)⟩]

/-- Verifying changes nothing; it fails for an unknown signature, while
locked for a sealed version with a comment or author, and then for a
signature of scheme `cms` (`UNSUPPORTED_VERSION`). The result is
`State.verifyResult`. -/
def verify (sid : Id) (s : State) : Except Error State :=
  runChecks (verify.checks sid s) fun _ => s

end Amqhora
