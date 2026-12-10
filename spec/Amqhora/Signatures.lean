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

/-! ### CMS: revocation data (CAdES-LT) -/

/-- Whether `r` was signed for the certificates `p` issued: a CRL by `p`'s
key (with `cRLSign`, unless `p` is the anchor); an OCSP response by `p`'s key
if its `responderID` names `p`, else by a delegated responder that `p`
issued, with `id-kp-OCSPSigning`, valid at `producedAt`. -/
def RevInfo.signedFor (r : RevInfo) (p : Cert) (pAnchor : Bool) : Bool :=
  if !r.ocsp then r.signedBy == p.key && (pAnchor || p.crlSign)
  else if (if r.responderByKey then r.responderKey == p.key else r.responderName == p.subject) then
    r.signedBy == p.key
  else
    match r.responder with
    | some d => d.issuedBy p && d.ocspSigning && d.notBefore ≤ r.producedAt && r.producedAt ≤ d.notAfter &&
        r.signedBy == d.key
    | none => false

/-- What `r` says about `c`, issued by `p`: each status with the time it
speaks for (`thisUpdate`). A CRL covers `c` if its issuer is `c`'s, it is
signed for `p`, and its issuing distribution point, if any, fits `c`; a
certificate it does not list is `good`. An OCSP response speaks through
the `SingleResponse`s whose `CertID` names `c`. -/
def RevInfo.about (r : RevInfo) (c p : Cert) (pAnchor : Bool) : List (RevStatus × Time) :=
  if !r.signedFor p pAnchor then [] else
  if r.ocsp then
    (r.entries.filter fun e => e.issuer == c.issuer && e.issuerKey == p.key && e.serial == c.serial).map
      fun e => (e.status, e.thisUpdate)
  else if r.issuer == c.issuer && r.idpPoint.all (c.crldp.contains ·) && (!r.onlyUser || !c.ca) &&
      (!r.onlyCA || c.ca) then
    match r.entries.find? (·.serial == c.serial) with
    | some e => [(e.status, r.thisUpdate)]
    | none => [(.good, r.thisUpdate)]
  else []

/-- The status of `c` (issued by `p`) for an object made at `o`, from data
that must have existed by `b`: `revoked` if some data says it was revoked at
or before `o`; `good` if some data issued from `o` to `b`, and not after
`c` expired, says it was not revoked at `o` (it is good, or was revoked
later); else `missing`. -/
def revStatus (revs : List RevInfo) (c p : Cert) (pAnchor : Bool) (o b : Time) : String :=
  let facts := revs.flatMap (·.about c p pAnchor)
  if facts.any fun (st, _) => match st with | .revoked t => t ≤ o | _ => false then "revoked"
  else if facts.any (fun (st, u) => o ≤ u && u ≤ b && u ≤ c.notAfter &&
      match st with | .good => true | .revoked t => o < t | .unknown => false) then "good"
  else "missing"

/-- The revocation status of a path (signer first, anchor last): `revoked`
if a certificate is, else `missing` if data is missing for one and
`needsGood`, else `none`. The anchor is not checked. -/
def pathRevStatus (revs : List RevInfo) (path : List Cert) (o b : Time) (needsGood : Bool) : Option String :=
  let pairs := path.zip path.tail
  let n := pairs.length
  let sts := (pairs.zip (List.range n)).map fun ((c, p), i) => revStatus revs c p (i + 1 == n) o b
  if sts.contains "revoked" then some "revoked"
  else if needsGood && sts.contains "missing" then some "untrusted"
  else none

/-- Whether signing accepts the token the caller's timestamper returned
(CAdES-T): it decodes, is in the profile, holds at most `maxTokenCerts`
certificates, verifies (its imprint is the hash of the signature value), the
SignedData with it stays within `maxCmsBytes`, and, if the sign options name
anchors, the TSA's path reaches one, keeps the rules and is valid at their
time. Without a timestamper there is nothing to accept. -/
def Cms.timestampAccepted (c : Cms) : Bool :=
  match c.build, c.timestamp with
  | some b, some ts =>
    b.timestampToken.isNone ||
      (c.size ≤ maxCmsBytes && ts.decodes && ts.inProfile && ts.certs.length ≤ maxTokenCerts && ts.ok &&
        (b.tsaAnchors.isEmpty ||
          match pathTo b.tsaAnchors ts.certs ts.signer with
          | some p => pathAllowed p true && pathInTime p b.tsaTime
          | none => false))
  | _, _ => true

/-- Whether what signing stores is acceptable: always for Ed25519. -/
def SigKey.accepted : SigKey → Bool
  | .ed25519 _ => true
  | .cms c => c.timestampAccepted

/-- `CORRUPT`: over a limit or not decodable (the SignedData, a timestamp
token, a CRL or OCSP response). -/
def Cms.corrupt (c : Cms) : Bool :=
  c.size > maxCmsBytes || !c.decodes || c.certs.length > maxCmsCerts ||
    c.timestamp.any (fun t => !t.decodes || t.certs.length > maxTokenCerts) ||
    c.revs.length > maxRevInfos || c.revs.any (fun r => !r.decodes || r.certCount > maxOcspCerts) ||
    c.archives.length > maxArchives ||
    c.archives.any (fun a => !a.ts.decodes || a.ts.certs.length > maxTokenCerts)

/-- `UNSUPPORTED_VERSION`: outside the profile. -/
def Cms.outside (c : Cms) : Bool :=
  !c.inProfile || c.timestamp.any (!·.inProfile) || c.revs.any (!·.inProfile) || c.archives.any (!·.ts.inProfile)

/-- Long-term validation is in use: the SignedData holds CRLs or OCSP
responses, or an archive timestamp. -/
def Cms.ltv (c : Cms) : Bool := !c.revs.isEmpty || !c.archives.isEmpty

/-- The timestamps, oldest first: the signature timestamp, then the archive
timestamps. -/
def Cms.stamps (c : Cms) : List Timestamp := c.timestamp.toList ++ c.archives.map (·.ts)

/-- The cryptographic checks of the timestamps (`invalid` if one fails):
each verifies, each archive timestamp's index and imprint hold, and their
times increase strictly. -/
def Cms.stampsOk (c : Cms) : Bool :=
  c.stamps.all (·.ok) && c.archives.all (·.indexOk) &&
    (c.stamps.zip c.stamps.tail).all fun (a, b) => a.genTime < b.genTime

/-- The pool a TSA's path is built from: the token's certificates, and with
long-term validation the SignedData's after them. -/
def Cms.tsaPool (c : Cms) (ts : Timestamp) : List Cert := if c.ltv then ts.certs ++ c.certs else ts.certs

/-- One layer of validation: a certification path, the time it is valid at
(`at`), the time of the object it vouches for (`made`), the time by which
its revocation data must have existed (`by_`), and whether that data must
show it good. -/
structure Layer where
  path : List Cert
  at_ : Time
  made : Time
  by_ : Time
  needsGood : Bool

/-- The layers, newest first: each timestamp's TSA path at the time of the
next timestamp (the newest at the caller's), then the signer's path at the
first timestamp's time (else the caller's). Data proving a path good must be
issued from the object's time to the next timestamp's (the caller's for the
newest); it is needed with long-term validation for every path validated at
a timestamp's time. -/
def layers (c : Cms) (signerPath : List Cert) (tsaPaths : List (List Cert)) (now : Time) : List Layer :=
  let times := c.stamps.map (·.genTime)
  let next (i : Nat) : Time × Bool := match times[i + 1]? with
    | some t => (t, true)
    | none => (now, false)
  let tsaLayers := (tsaPaths.zip (List.range tsaPaths.length)).map fun (p, i) =>
    let (t, stamped) := next i
    { path := p, at_ := t, made := times[i]!, by_ := t, needsGood := c.ltv && stamped : Layer }
  let signer : Layer := match times.head? with
    | some t0 => { path := signerPath, at_ := t0, made := t0, by_ := (next 0).1, needsGood := c.ltv }
    | none => { path := signerPath, at_ := now, made := now, by_ := now, needsGood := false }
  tsaLayers.reverse ++ [signer]

/-- The status the layers give, newest first: for each, a certificate
outside its validity (`pathTimeStatus`), then `revoked`, then missing data
(`untrusted`). -/
def layersStatus (c : Cms) : List Layer → Option String
  | [] => none
  | l :: rest =>
    match pathTimeStatus l.path l.at_ with
    | some st => some st
    | none =>
      match pathRevStatus c.revs l.path l.made l.by_ l.needsGood with
      | some st => some st
      | none => layersStatus c rest

namespace State

/-- What verifying a CMS signature gives, in this order:

1. `CORRUPT`: over a limit, or not decodable (`Cms.corrupt`).
2. `UNSUPPORTED_VERSION`: outside the profile.
3. `invalid`: the signature over the signed attributes, the message digest of
   the stored payload, the signing certificate, or a timestamp does not
   verify, an archive timestamp's index or imprint does not hold, or the
   timestamps' times do not increase; or (as for Ed25519) the payload is no
   longer the version's.
4. `untrusted`: no path from the signer's certificate to an anchor, or one
   that breaks a constraint; then the same for each TSA's certificate, oldest
   first.
5. The layers, newest first (`layers`, `layersStatus`): `not_yet_valid` or
   `expired` (`pathTimeStatus`), `revoked`, or `untrusted` for missing
   revocation data.
6. `valid` or, for a container that changed since, `changed`. -/
def cmsStatus (s : State) (g : Signature) (c : Cms) (o : VerifyOpts) : Except Error String := do
  if c.corrupt then throw .corrupt
  if c.outside then throw .unsupportedVersion
  unless c.sigOk && c.attests == g.payload && c.stampsOk do return "invalid"
  let now := s.verifyResult g
  if now == "invalid" then return "invalid"
  let some path := pathTo o.anchors c.certs c.signer | return "untrusted"
  unless pathAllowed path false do return "untrusted"
  let tsaPaths := c.stamps.filterMap fun ts =>
    (pathTo o.anchors (c.tsaPool ts) ts.signer).filter (pathAllowed · true)
  if tsaPaths.length != c.stamps.length then return "untrusted"
  return (layersStatus c (layers c path tsaPaths o.time)).getD now

/-- What `verify` reports: `State.verifyResult` for Ed25519 (given that the
signature bytes verify), `cmsStatus` for CMS. -/
def verifyStatus (s : State) (g : Signature) (o : VerifyOpts) : Except Error String :=
  match g.cms with
  | none => .ok (s.verifyResult g)
  | some c => s.cmsStatus g c o

end State

/-- Signature `sid` with the CMS facts `r`, if it is a CMS signature. -/
def Signature.augmented (sid : Id) (r : Cms) (g : Signature) : Signature :=
  if g.id == sid && g.cms.isSome then { g with cms := some r } else g

/-- Augment a CMS signature with validation data and an archive timestamp
(CAdES-LTA): the caller's certificates, CRLs and OCSP responses go into the
SignedData, and the timestamper's token over all of it becomes a new
`archive-time-stamp-v3`. Implementations run checks 1 to 5 in a read
transaction, call the timestamper only if they pass, check its token, and
run 1 to 5 again in the write transaction. In order:

1. `NOT_FOUND`: no such signature.
2. `CORRUPT` and `UNSUPPORTED_VERSION` as `verify` gives them, for a CMS
   signature.
3. `NOT_TIMESTAMPED`: an Ed25519 signature, or one without a signature
   timestamp.
4. `INVALID_VALIDATION_DATA`: an item does not decode or is outside the
   profile.
5. `SIGNATURE_FULL`: the result would hold more than `maxCmsCerts`
   certificates, `maxRevInfos` CRLs and OCSP responses or `maxArchives`
   archive timestamps, or more than `maxCmsBytes` before the token.
6. `INVALID_TIMESTAMP`: the token does not decode, is outside the profile,
   holds too many certificates, does not verify over what the library
   hashed, is not later than the newest timestamp, has no valid path to the
   TSA anchors (if given) at their time, or makes the result too large. -/
def augmentSignature (sid : Id) (a : Augment) (s : State) : Except Error State := do
  let some g := s.signatures.find? (·.id == sid) | throw .notFound
  let some c := g.cms | throw .notTimestamped
  if c.corrupt then throw .corrupt
  if c.outside then throw .unsupportedVersion
  let some ts := c.timestamp | throw .notTimestamped
  unless a.dataOk do throw .invalidValidationData
  let r := a.result
  if r.certs.length > maxCmsCerts || r.revs.length > maxRevInfos || r.archives.length > maxArchives ||
      a.sizeBefore > maxCmsBytes then
    throw .signatureFull
  let newest := ((c.archives.map (·.ts.genTime)).getLast?).getD ts.genTime
  let t := a.token
  unless t.decodes && t.inProfile && t.certs.length ≤ maxTokenCerts && t.ok && newest < t.genTime &&
      r.size ≤ maxCmsBytes &&
      (a.tsaAnchors.isEmpty ||
        match pathTo a.tsaAnchors t.certs t.signer with
        | some p => pathAllowed p true && pathInTime p a.tsaTime
        | none => false) do
    throw .invalidTimestamp
  return { s with signatures := s.signatures.map (·.augmented sid r) }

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
