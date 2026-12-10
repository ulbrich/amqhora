/-
Amqhora specification: signatures.

A signature covers one version or the whole container. The model fixes the
exact signed bytes, the payload: JSON in the canonical form of RFC 8785, with
only strings and integers. Implementations sign the payload with Ed25519 and
store both; verifying checks the signature and compares the payload with the
container as it is now.

CMS signatures (scheme `cms`) carry an X.509 chain; verifying one also takes
trust anchors and a time from the caller. The model does no cryptography: a
`Cms` is the facts found in the DER, and `State.cmsStatus` fixes the order of
the checks and what each outcome gives.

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

/-! ### CMS: certification paths -/

/-- Whether `p` issued `c`: its subject is `c`'s issuer and its key verifies
`c`'s signature. -/
def _root_.Amqhora.Cert.issuedBy (c p : Cert) : Bool := p.subject == c.issuer && p.key == c.signedBy

/-- Build a certification path greedily, without backtracking: from the last
certificate found, take the first anchor (in the caller's order) that issued
it, and stop; else the first certificate of `pool` (in stored order) that
issued it and is not on the path yet. `path` is reversed, the signer last;
`fuel` bounds its length. The result runs from the signer to the anchor. -/
def buildPath (anchors pool : List Cert) : Nat → List Cert → Option (List Cert)
  | 0, _ => none
  | _, [] => none
  | fuel + 1, c :: rest =>
    match anchors.find? (c.issuedBy ·) with
    | some a => some ((c :: rest).reverse ++ [a])
    | none =>
      match pool.find? (fun p => c.issuedBy p && !(c :: rest).contains p) with
      | some p => buildPath anchors pool fuel (p :: c :: rest)
      | none => none

/-- The path from `leaf` to an anchor, at most `maxChainCerts` certificates
with both. -/
def pathTo (anchors pool : List Cert) (leaf : Cert) : Option (List Cert) :=
  buildPath anchors pool (maxChainCerts - 1) [leaf]

/-- The constraints of a path (signer first, anchor last; nothing of the
anchor is checked but its name and key): the end certificate may sign
documents (or, for a TSA, timestamps), each intermediate is a CA that may
sign certificates and whose `pathLenConstraint` allows the intermediates
below it, and no certificate has an unknown critical extension. -/
def pathAllowed (path : List Cert) (tsa : Bool) : Bool :=
  match path with
  | [] => false
  | leaf :: above =>
    (if tsa then leaf.timeStamping else leaf.docSign) && !leaf.unknownCritical &&
      ((above.dropLast.zip (List.range above.dropLast.length)).all fun (c, i) =>
        c.ca && c.certSign && !c.unknownCritical && c.pathLen.all (i ≤ ·))

/-- Whether every certificate of the path but the anchor is valid at `t`:
`none` if so; else, for the first that is not (from the end certificate up),
`not_yet_valid` if `t` is before its validity, `expired` if after. -/
def pathTimeStatus (path : List Cert) (t : Time) : Option String :=
  (path.dropLast.find? fun c => !(c.notBefore ≤ t && t ≤ c.notAfter)).map fun c =>
    if t < c.notBefore then "not_yet_valid" else "expired"

def pathInTime (path : List Cert) (t : Time) : Bool := (pathTimeStatus path t).isNone

/-- Whether signing accepts the token the caller's timestamper returned
(CAdES-T): it decodes, is in the profile, holds at most `maxCmsCerts`
certificates, verifies (its imprint is the hash of the signature value), the
SignedData with it stays within `maxCmsBytes`, and, if the sign options name
anchors, the TSA's path reaches one, keeps the rules and is valid at their
time. Without a timestamper there is nothing to accept. -/
def Cms.timestampAccepted (c : Cms) : Bool :=
  match c.build, c.timestamp with
  | some b, some ts =>
    b.timestampToken.isNone ||
      (c.size ≤ maxCmsBytes && ts.decodes && ts.inProfile && ts.certs.length ≤ maxCmsCerts && ts.ok &&
        (b.tsaAnchors.isEmpty ||
          match pathTo b.tsaAnchors ts.certs ts.signer with
          | some p => pathAllowed p true && pathInTime p b.tsaTime
          | none => false))
  | _, _ => true

/-- Whether what signing stores is acceptable: always for Ed25519. -/
def SigKey.accepted : SigKey → Bool
  | .ed25519 _ => true
  | .cms c => c.timestampAccepted

namespace State

/-- What verifying a CMS signature gives, in this order:

1. `CORRUPT`: over the size limit, not decodable, or more certificates than
   allowed (in the SignedData or its timestamp token).
2. `UNSUPPORTED_VERSION`: outside the profile.
3. `invalid`: the signature over the signed attributes, the message digest of
   the stored payload, the signing certificate, or the timestamp token does not
   verify; or (as for Ed25519) the payload is no longer the version's.
4. `untrusted`: no path from the signer's certificate to an anchor, or one
   that breaks a constraint; the same for the TSA's certificate.
5. `not_yet_valid` or `expired`: the TSA's path at the caller's time, then
   the signer's path at the timestamp's `genTime` if there is a token, else
   at the caller's time, has a certificate outside its validity; the first
   such certificate, from the end certificate up, decides by the side of its
   validity the time falls on (`pathTimeStatus`).
6. `valid` or, for a container that changed since, `changed`. -/
def cmsStatus (s : State) (g : Signature) (c : Cms) (o : VerifyOpts) : Except Error String := do
  if c.size > maxCmsBytes || !c.decodes || c.certs.length > maxCmsCerts ||
      c.timestamp.any (·.certs.length > maxCmsCerts) then
    throw .corrupt
  unless c.inProfile do throw .unsupportedVersion
  unless c.sigOk && c.attests == g.payload && c.timestamp.all (·.ok) do return "invalid"
  let now := s.verifyResult g
  if now == "invalid" then return "invalid"
  let some path := pathTo o.anchors c.certs c.signer | return "untrusted"
  unless pathAllowed path false do return "untrusted"
  match c.timestamp with
  | none => return (pathTimeStatus path o.time).getD now
  | some ts =>
    let some tsaPath := pathTo o.anchors ts.certs ts.signer | return "untrusted"
    unless pathAllowed tsaPath true do return "untrusted"
    if let some st := pathTimeStatus tsaPath o.time then return st
    return (pathTimeStatus path ts.genTime).getD now

/-- What `verify` reports: `State.verifyResult` for Ed25519 (given that the
signature bytes verify), `cmsStatus` for CMS. -/
def verifyStatus (s : State) (g : Signature) (o : VerifyOpts) : Except Error String :=
  match g.cms with
  | none => .ok (s.verifyResult g)
  | some c => s.cmsStatus g c o

end State

/-- `signer` is a display name, at most 1 KiB like `created_by`. -/
def validSigner (signer : Option String) : Bool := signer.all validCreatedBy

/-- Sign one version of a file: with an Ed25519 key (whose public half
`key` holds), or with CMS, where the library builds a SignedData with the
caller's external signer and stores it (`key` holds what it stored). A
version in the trash cannot be signed. Implementations run these checks in
a read transaction, call the signer (and the timestamper) only if they pass,
and run them again in the write transaction; the timestamp token is checked
last (`INVALID_TIMESTAMP`). -/
def signVersion (file version sid : Id) (signer : Option String) (key : SigKey) (now : Time)
    (s : State) : Except Error State := do
  if s.idUsed sid then throw .idTaken
  if s.idBuried sid then throw .hardDeleted
  unless validSigner signer do throw .invalidText
  let _ ← fileNode file s
  let v ← versionOf file version s
  if v.deletedAt.isSome then throw .inTrash
  if v.payloadNeedsKey then requireKey s
  unless key.accepted do throw .invalidTimestamp
  return { s with signatures := s.signatures ++ [{
    id := sid, version := some version, signer := nonEmpty signer, publicKey := key.publicKey,
    payload := s.versionPayload v, createdAt := now, cms := key.cms? }] }

/-- Sign the whole container as it is now. -/
def signContainer (sid : Id) (signer : Option String) (key : SigKey) (now : Time)
    (s : State) : Except Error State := do
  if s.idUsed sid then throw .idTaken
  if s.idBuried sid then throw .hardDeleted
  unless validSigner signer do throw .invalidText
  unless key.accepted do throw .invalidTimestamp
  return { s with signatures := s.signatures ++ [{
    id := sid, version := none, signer := nonEmpty signer, publicKey := key.publicKey,
    payload := s.containerPayload now, createdAt := now, cms := key.cms? }] }

/-- Verifying changes nothing; it fails for an unknown signature, while
locked for a sealed version with a comment or author, and for a CMS
signature with `CORRUPT` or `UNSUPPORTED_VERSION` (`State.cmsStatus`). The
result is `State.verifyStatus`. -/
def verify (sid : Id) (o : VerifyOpts) (s : State) : Except Error State := do
  let some g := s.signatures.find? (·.id == sid) | throw .notFound
  if ((g.version.bind s.findVersion?).map (·.payloadNeedsKey)).getD false then requireKey s
  match s.verifyStatus g o with
  | .error e => throw e
  | .ok _ => return s

end Amqhora
