/-
Amqhora specification: basic types.

The model describes the *meaning* of a container, not its bytes. IDs are
16-byte UUIDs in a file (UUIDv7 when a library makes them); the model only
needs to compare them, so it uses natural numbers. The conformance tests write
ID `n` as the UUID whose last bytes hold `n`, so ID `0` is the nil UUID: the
root. These test IDs are not UUIDv7: implementations must accept any 16 bytes.
-/

namespace Amqhora

abbrev Id := Nat
abbrev Time := Nat

/-- The root's ID: the nil UUID. -/
def rootId : Id := 0

inductive Kind where
  | root
  | folder
  | file
  deriving DecidableEq, Repr, Inhabited

def Kind.code : Kind → String
  | .root => "root"
  | .folder => "folder"
  | .file => "file"

/-- What an operation may create: a folder or a file. There is one root, made
with the container. -/
inductive NewKind where
  | folder
  | file
  deriving DecidableEq, Repr, Inhabited

def NewKind.toKind : NewKind → Kind
  | .folder => .folder
  | .file => .file

/-- One row of the `nodes` table. -/
structure Node where
  id : Id
  /-- `none` only for the root. -/
  parent : Option Id
  kind : Kind
  /-- Empty only for the root. -/
  name : String
  /-- Files only: the current version; `none` while the file has no content. -/
  head : Option Id
  /-- Files only (always `true` for folders): whether the content may change. -/
  isWritable : Bool
  isDeletable : Bool
  /-- Files only (always `some 0` for folders): how many previous versions
  pruning keeps per branch; `none` keeps every version. Stored as a 64-bit
  integer: a value above `maxInt64` is the language's invalid argument, not
  a format error, and not modelled. -/
  keepCopies : Option Nat
  /-- Increases by one with every change to this row (`State.modify`). An
  operation that would change nothing leaves it as it is. A signed 64-bit
  integer that wraps (`bumpChangeCount`); operations never reach the wrap, a
  file may store any value. -/
  changeCount : Int
  createdAt : Time
  /-- The last change of the content: a new version or another head. -/
  updatedAt : Time
  /-- The last change of name, parent, flags or trash state. -/
  changedAt : Time
  /-- Set when this node itself is soft-deleted. A node below a soft-deleted
  folder keeps `none` but is in the trash too (`State.inTrash`). -/
  deletedAt : Option Time
  /-- Whether the name is sealed (`nodes.name` a `BLOB`, with `name_mac`). -/
  nameSealed : Bool := false
  deriving DecidableEq, Repr, Inhabited

/-- The largest and smallest signed 64-bit integers, SQLite's `INTEGER`. -/
def maxInt64 : Int := 2 ^ 63 - 1
def minInt64 : Int := -(2 ^ 63)

/-- `changeCount + 1`, wrapping from the largest 64-bit integer to the
smallest (two's complement) instead of failing (README 2.7). -/
def bumpChangeCount (c : Int) : Int := if c ≥ maxInt64 then minInt64 else c + 1

/-- A new node as the operations create it. -/
def Node.new (kind : Kind) (id : Id) (parent : Option Id) (name : String) (now : Time) : Node :=
  { id, parent, kind, name, head := none, isWritable := true, isDeletable := true,
    keepCopies := some 0, changeCount := 0, createdAt := now, updatedAt := now, changedAt := now, deletedAt := none }

/-- The error codes every implementation reports. Messages may differ between
languages; codes may not. -/
inductive Error where
  | notFound
  | idTaken
  | hardDeleted
  | invalidName
  | notAFolder
  | isRoot
  | nameTaken
  | cycle
  | inTrash
  | notInTrash
  | notDeletable
  | notAFile
  | notWritable
  | invalidMediaType
  | invalidText
  | nestedTooDeep
  | versionTooLong
  | invalidProperty
  | isHead
  | invalidPreview
  | notEncrypted
  | locked
  | wrongKey
  | lastKey
  | invalidKey
  | signed
  | otherContainer
  /-- Damage found by an operation. In the model `merge` reports it for a
  copy whose root is missing, tombstoned, not of type root or has a parent,
  and `verify` for a CMS signature that does not decode or is over a limit. -/
  | corrupt
  /-- Needs a newer library: in the model, a CMS signature outside the
  profile of README 2.10. -/
  | unsupportedVersion
  /-- The RFC 3161 token a timestamper returned while signing is not one
  `verify` would accept (README 2.10). -/
  | invalidTimestamp
  /-- Augmenting needs a CMS signature with a signature timestamp. -/
  | notTimestamped
  /-- A certificate, CRL or OCSP response given to augment a signature does
  not decode or is outside the profile (README 2.10). -/
  | invalidValidationData
  /-- Augmenting would take a signature over a limit of README 2.10. -/
  | signatureFull
  deriving DecidableEq, Repr

def Error.code : Error → String
  | .notFound => "NOT_FOUND"
  | .idTaken => "ID_TAKEN"
  | .hardDeleted => "HARD_DELETED"
  | .invalidName => "INVALID_NAME"
  | .notAFolder => "NOT_A_FOLDER"
  | .isRoot => "IS_ROOT"
  | .nameTaken => "NAME_TAKEN"
  | .cycle => "CYCLE"
  | .inTrash => "IN_TRASH"
  | .notInTrash => "NOT_IN_TRASH"
  | .notDeletable => "NOT_DELETABLE"
  | .notAFile => "NOT_A_FILE"
  | .notWritable => "NOT_WRITABLE"
  | .invalidMediaType => "INVALID_MEDIA_TYPE"
  | .invalidText => "INVALID_TEXT"
  | .nestedTooDeep => "NESTED_TOO_DEEP"
  | .versionTooLong => "VERSION_TOO_LONG"
  | .invalidProperty => "INVALID_PROPERTY"
  | .isHead => "IS_HEAD"
  | .invalidPreview => "INVALID_PREVIEW"
  | .notEncrypted => "NOT_ENCRYPTED"
  | .locked => "LOCKED"
  | .wrongKey => "WRONG_KEY"
  | .lastKey => "LAST_KEY"
  | .invalidKey => "INVALID_KEY"
  | .signed => "SIGNED"
  | .otherContainer => "OTHER_CONTAINER"
  | .corrupt => "CORRUPT"
  | .unsupportedVersion => "UNSUPPORTED_VERSION"
  | .invalidTimestamp => "INVALID_TIMESTAMP"
  | .notTimestamped => "NOT_TIMESTAMPED"
  | .invalidValidationData => "INVALID_VALIDATION_DATA"
  | .signatureFull => "SIGNATURE_FULL"

/-- A SHA-256 hash as 64 lowercase hex digits. -/
abbrev Hash := String

/-- One row of the `versions` table. Once written, a version's content and
description never change: only `parent` (when an ancestor is hard-deleted),
`deletedAt` (the version trash), and `blob` and `sealed` when the same content
is sealed do. -/
structure Version where
  id : Id
  node : Id
  parent : Option Id
  /-- Generated RCS-style string: `1`, `2`, `2.1.1`, …; numbers and dots
  only (`validVersionString`), at most 255 bytes. -/
  version : String
  blob : Hash
  mediaType : String
  comment : Option String
  createdBy : Option String
  createdAt : Time
  /-- Set while the version is in the trash (`softDeleteVersion`). -/
  deletedAt : Option Time
  /-- Whether content, comment and author are sealed. -/
  sealed : Bool := false
  deriving DecidableEq, Repr, Inhabited

/-- A hard-deleted version: its ID, and its file and version string, so that
the string is never given to another version of the file. -/
structure VersionTombstone where
  id : Id
  node : Id
  version : String
  deriving DecidableEq, Repr, Inhabited

/-- The tombstone a hard-deleted version leaves. -/
def Version.tombstone (v : Version) : VersionTombstone :=
  { id := v.id, node := v.node, version := v.version }

/-- One row of the `blobs` table with the sizes of its chunks (`blob_chunks`),
in order. Content is stored once per hash. -/
structure Blob where
  hash : Hash
  size : Nat
  chunks : List Nat
  /-- Sealed chunks; `hash` is then the keyed `contentMac`. -/
  sealed : Bool := false
  /-- The plain content. Not part of the dump: the model needs it to seal a
  blob again, the implementations read their chunks. -/
  content : String := ""
  deriving DecidableEq, Repr, Inhabited

/-- One row of the `previews` table: an image of a node, stored as the app
gives it. -/
structure Preview where
  node : Id
  /-- The longest side in pixels, as the app says: 16 to 4,096. -/
  maxPx : Nat
  /-- Found from the image's first bytes (`previewMediaType`). -/
  mediaType : String
  image : List UInt8
  createdAt : Time
  sealed : Bool := false
  deriving DecidableEq, Repr, Inhabited

/-! ### CMS signatures, abstractly

The model does no cryptography and parses no DER. A CMS signature (README
2.10) is described by the facts an implementation finds in its bytes; the
conformance tests take them from the fixtures (`spec/fixtures/cms`). The
model fixes how they combine: the order of the checks and which status or
error code each outcome gives (`State.cmsStatus`). -/

/-- What path validation needs to know about one X.509 certificate. -/
structure Cert where
  /-- The certificate, DER as hex (only for the conformance tests). -/
  der : String := ""
  /-- Subject and issuer names. Implementations compare the DER of the names
  byte for byte. -/
  subject : String
  issuer : String
  /-- Which key pair the certificate certifies, and which one signed it: `p`
  issued `c` when `p.subject = c.issuer` and `p.key = c.signedBy` (the
  signature verifies with `p`'s key, its algorithm in the profile). -/
  key : Nat
  signedBy : Nat
  /-- Basic constraints with `cA` true. -/
  ca : Bool := false
  /-- `pathLenConstraint`, if there is one. -/
  pathLen : Option Nat := none
  /-- Key usage absent, or with `keyCertSign`. -/
  certSign : Bool := true
  /-- Key usage absent, or with `digitalSignature` or `nonRepudiation`. -/
  docSign : Bool := true
  /-- Extended key usage present, with `id-kp-timeStamping`. -/
  timeStamping : Bool := false
  /-- A critical extension other than key usage, basic constraints, extended
  key usage, certificate policies and subject alternative name. -/
  unknownCritical : Bool := false
  /-- The validity period, Unix milliseconds, both ends included. -/
  notBefore : Time
  notAfter : Time
  /-- The serial number (only compared, by CRLs and OCSP responses). -/
  serial : Nat := 0
  /-- Key usage absent, or with `cRLSign`. -/
  crlSign : Bool := true
  /-- Extended key usage present, with `id-kp-OCSPSigning`. -/
  ocspSigning : Bool := false
  /-- The `distributionPoint` names of its CRL distribution points, DER as
  hex, compared byte for byte with a CRL's issuing distribution point. -/
  crldp : List String := []
  deriving DecidableEq, Repr, Inhabited

/-- An RFC 3161 timestamp token over the signature value. -/
structure Timestamp where
  /-- The token's signature verifies with the TSA's certificate, its
  message digest is that of its `TSTInfo`, and the `TSTInfo`'s message
  imprint is the hash of the signature value it stamps. -/
  ok : Bool
  /-- The token's `certificates`, in stored order. -/
  certs : List Cert
  /-- The TSA's certificate. -/
  signer : Cert
  /-- `genTime`, Unix milliseconds. -/
  genTime : Time
  /-- The token decodes (a SignedData with a `TSTInfo`), and is in the
  profile. -/
  decodes : Bool := true
  inProfile : Bool := true
  deriving DecidableEq, Repr, Inhabited

/-- What one CRL entry or OCSP `SingleResponse` says about a certificate. -/
inductive RevStatus where
  | good
  | revoked (time : Time)
  | unknown
  deriving DecidableEq, Repr, Inhabited

/-- One certificate a CRL lists or an OCSP response answers for: the
issuer's name and key (an OCSP `CertID` holds their hashes; for a CRL they
are the CRL's), the serial number, the status and, for OCSP, `thisUpdate`. -/
structure RevEntry where
  issuer : String := ""
  issuerKey : Nat := 0
  serial : Nat
  status : RevStatus
  thisUpdate : Time := 0
  deriving DecidableEq, Repr, Inhabited

/-- A CRL or an OCSP response in the `crls` of a SignedData (README 2.10),
as the facts found in its bytes. -/
structure RevInfo where
  der : String := ""
  /-- An OCSP response (`id-ri-ocsp-response`), else a CRL. -/
  ocsp : Bool := false
  decodes : Bool := true
  inProfile : Bool := true
  /-- Certificates in an OCSP response. -/
  certCount : Nat := 0
  /-- A CRL's issuer name. -/
  issuer : String := ""
  /-- The key whose signature verifies (none: `0`). -/
  signedBy : Nat
  /-- A CRL's `thisUpdate`. -/
  thisUpdate : Time := 0
  /-- An OCSP response's `producedAt` and `responderID`: by name (a
  subject) or by key (`responderKey`). -/
  producedAt : Time := 0
  responderName : String := ""
  responderByKey : Bool := false
  responderKey : Nat := 0
  /-- The first certificate, of the response's and then the SignedData's,
  that `responderID` names: a delegated responder, if it is not the issuer. -/
  responder : Option Cert := none
  /-- A CRL's issuing distribution point: its `distributionPoint` (DER as
  hex), `onlyContainsUserCerts`, `onlyContainsCACerts`. -/
  idpPoint : Option String := none
  onlyUser : Bool := false
  onlyCA : Bool := false
  /-- A CRL's revoked certificates (only `revoked`), an OCSP response's
  `SingleResponse`s. -/
  entries : List RevEntry := []
  deriving DecidableEq, Repr, Inhabited

/-- An `archive-time-stamp-v3` (CAdES-LTA): the token, and whether its
`ats-hash-index-v3` and message imprint hold: the imprint is the hash the
library computes, every hash in the index is that of an element still
there, and the index covers the signature timestamp and every earlier
archive timestamp. -/
structure Archive where
  ts : Timestamp
  indexOk : Bool := true
  deriving DecidableEq, Repr, Inhabited

/-- How the library built a SignedData with an external signer: what the
signer gave it. Only for the conformance tests, which replay the signer. -/
structure CmsBuild where
  /-- The signer's certificate, then the others it supplies, DER as hex. -/
  certificates : List String
  /-- `ecdsa-sha256`, `rsa-pss-sha256`, … (README 2.10). -/
  algorithm : String
  signingTime : Option Time
  /-- What the signer returned for the signed attributes, hex. -/
  rawSignature : String
  /-- What the caller's timestamper returned for the signature value (an
  RFC 3161 token, hex), if the caller gave one (CAdES-T); its facts are the
  `Cms`'s `timestamp`. -/
  timestampToken : Option String := none
  /-- The sign options: anchors to check the TSA's path against (none: no
  path check) and the time to check it at. -/
  tsaAnchors : List Cert := []
  tsaTime : Time := 0
  deriving DecidableEq, Repr, Inhabited

/-- A detached CMS SignedData as the facts found in its bytes. -/
structure Cms where
  /-- The DER as hex (only for the conformance tests). -/
  der : String := ""
  /-- Its length in bytes. -/
  size : Nat
  /-- The bytes decode as the ASN.1 types of README 2.10: ContentInfo,
  SignedData, SignerInfo, X.509 certificates, attributes, the timestamp
  token and its TSTInfo. -/
  decodes : Bool := true
  /-- Everything is in the profile of README 2.10 (versions, algorithms,
  keys, one SignerInfo, the signed attributes it needs, the signer's
  certificate inside, every certificate in the certificate profile). -/
  inProfile : Bool := true
  /-- The `certificates`, in stored order. -/
  certs : List Cert := []
  /-- The signer's certificate (found by issuer and serial number). -/
  signer : Cert := default
  /-- The payload whose hash the `message-digest` attribute holds (empty if
  it is the hash of nothing in particular). -/
  attests : String := ""
  /-- The signature over the signed attributes verifies with the signer's
  key, and `signing-certificate-v2` names the signer's certificate. -/
  sigOk : Bool := true
  timestamp : Option Timestamp := none
  /-- The CRLs and OCSP responses of `crls`, in stored order. -/
  revs : List RevInfo := []
  /-- The archive timestamps, oldest first. -/
  archives : List Archive := []
  /-- How the library built it, if it did. -/
  build : Option CmsBuild := none
  deriving DecidableEq, Repr, Inhabited

/-- What `augment_signature` is given and stores, as facts: the caller's
certificates, CRLs and OCSP responses (DER as hex) and whether each decodes
and is in the profile; what the timestamper returns; the TSA anchors and the
time to check its path at (none: no path check); and the SignedData that
results, with its size before the archive timestamp is added. -/
structure Augment where
  certificates : List String := []
  crls : List String := []
  ocspResponses : List String := []
  dataOk : Bool := true
  tokenDer : String := ""
  token : Timestamp
  tsaAnchors : List Cert := []
  tsaTime : Time := 0
  result : Cms
  sizeBefore : Nat
  deriving DecidableEq, Repr, Inhabited

/-- A lowercase hex digit. -/
def isHexLower (c : Char) : Bool := c.isDigit || ('a' ≤ c && c ≤ 'f')

/-- An Ed25519 public key: 32 bytes as 64 lowercase hex digits. The
libraries derive it from the private key, so no other value reaches them; the
type keeps the model to the same values. -/
structure PublicKey where
  hex : String
  size : hex.length = 64
  digits : hex.toList.all isHexLower = true
  deriving DecidableEq, Repr

instance : Inhabited PublicKey :=
  ⟨⟨"0000000000000000000000000000000000000000000000000000000000000000", by decide, by decide⟩⟩

/-- A data key: 32 bytes. The libraries draw it from the random source with
that size; the type keeps the model to the same values. -/
structure DataKey where
  bytes : List UInt8
  size : bytes.length = 32
  deriving DecidableEq, Repr

instance : Inhabited DataKey := ⟨⟨List.replicate 32 0, by simp⟩⟩

/-- The two schemes, and what a signature stores besides its payload. -/
inductive SigKey where
  | ed25519 (publicKey : PublicKey)
  | cms (c : Cms)
  deriving DecidableEq, Repr, Inhabited

/-- One row of the `signatures` table, without the signature bytes: the model
fixes what is signed, the implementations sign it with Ed25519 (checked
against the test vectors of RFC 8032), or build a CMS SignedData. -/
structure Signature where
  id : Id
  /-- `none` for a signature of the whole container. -/
  version : Option Id
  signer : Option String
  /-- The Ed25519 public key as 64 hex digits; empty for CMS. -/
  publicKey : String
  /-- The exact signed bytes: RFC 8785 canonical JSON. -/
  payload : String
  createdAt : Time
  /-- `some` for scheme `cms`. -/
  cms : Option Cms := none
  deriving DecidableEq, Repr, Inhabited

def SigKey.publicKey : SigKey → String
  | .ed25519 k => k.hex
  | .cms _ => ""

def SigKey.cms? : SigKey → Option Cms
  | .ed25519 _ => none
  | .cms c => some c

/-- What `verify` is given for a CMS signature: the trust anchors and the
time to validate at (Unix milliseconds). Ed25519 ignores both. -/
structure VerifyOpts where
  anchors : List Cert := []
  time : Time := 0
  deriving DecidableEq, Repr, Inhabited

/-- The default for `meta.chunk_size`: 4 MiB. -/
def defaultChunkSize : Nat := 4 * 1024 * 1024

/-- The largest allowed `meta.chunk_size`: 64 MiB. -/
def maxChunkSize : Nat := 64 * 1024 * 1024

def validChunkSize (n : Nat) : Bool := 1 ≤ n && n ≤ maxChunkSize

def maxNameBytes : Nat := 255
/-- The deepest a node may be: the root has depth 0, a node in the root
depth 1. -/
def maxDepth : Nat := 255
def maxVersionBytes : Nat := 255
def maxPropertyKeyBytes : Nat := 255
def maxPropertyValueBytes : Nat := 65536
def maxMediaTypeBytes : Nat := 255
def maxCommentBytes : Nat := 65536
def maxCreatedByBytes : Nat := 1024

/-- Limits of a CMS signature (README 2.10, R13): its DER, the certificates
in it, in a timestamp token and in an OCSP response, the CRLs and OCSP
responses, the archive timestamps, and a certification path, signer and
anchor included. The SignedData limits are those README 2.10 states and
every library enforces today: 64 KiB and 8 certificates. Long-term
validation (📐, not implemented yet) is planned to raise them to 1 MiB and
32 certificates; the CRL, OCSP and archive limits below serve only that
planned part of the model (`augmentSignature`), which no generated case
uses yet. -/
def maxCmsBytes : Nat := 65536
def maxCmsCerts : Nat := 8
def maxTokenCerts : Nat := 8
def maxOcspCerts : Nat := 4
def maxRevInfos : Nat := 32
def maxArchives : Nat := 16
def maxChainCerts : Nat := 6

/-- What unlocks the data key: a password (`kdf = 'argon2id'`) or a 256-bit
key from the app (`kdf = 'raw'`). The model compares secrets; the
implementations unwrap the data key with them. -/
inductive Secret where
  | password (text : String)
  | raw (key : List UInt8)
  deriving DecidableEq, Repr, Inhabited

def Secret.kdf : Secret → String
  | .password _ => "argon2id"
  | .raw _ => "raw"

def maxPasswordBytes : Nat := 1024

/-- A password of 1 to 1,024 bytes, or a key of 32 bytes. -/
def Secret.valid : Secret → Bool
  | .password text => 1 ≤ text.utf8ByteSize && text.utf8ByteSize ≤ maxPasswordBytes
  | .raw key => key.length == 32

/-- One row of `encryption_keys`: the data key, wrapped once for one secret. -/
structure KeyWrap where
  id : Id
  secret : Secret
  label : Option String
  createdAt : Time
  deriving DecidableEq, Repr

/-- A container: its nodes, versions and blobs, and the IDs of hard-deleted
nodes and versions. -/
structure State where
  nodes : List Node
  tombstones : List Id
  versions : List Version := []
  versionTombstones : List VersionTombstone := []
  blobs : List Blob := []
  /-- `meta.chunk_size`: the size of the chunks new content is split into. -/
  chunkSize : Nat := defaultChunkSize
  /-- The app's own container metadata (`container_properties`): key and
  value, each key once. -/
  properties : List (String × String) := []
  /-- Images of nodes; the root's stand for the container. -/
  previews : List Preview := []
  signatures : List Signature := []
  /-- `meta.container_id`; the tests use the UUID with all bits set. -/
  containerId : Id := 2 ^ 128 - 1
  /-- The wrappings of the data key; none while nothing can be sealed. -/
  keys : List KeyWrap := []
  /-- The data key, 32 random bytes, and its `key_id`, 16 random bytes. -/
  dataKey : List UInt8 := []
  keyId : Id := 0
  /-- Whether this connection holds the data key. Not stored in the file:
  opening a container leaves it locked. -/
  unlocked : Bool := false
  deriving Repr

/-- A new container: just the root, created at `now`. -/
def State.empty (now : Time) (chunkSize : Nat := defaultChunkSize) : State :=
  { nodes := [Node.new .root rootId none "" now], tombstones := [], chunkSize }

/-- Allowed characters: anything but `/`, the C0 control characters and DEL. -/
def validNameChar (c : Char) : Bool :=
  c != '/' && 0x20 ≤ c.toNat && c.toNat != 0x7F

/-- 1 to 255 UTF-8 bytes, allowed characters only, not `.` or `..`.
Names are compared as they are: case-sensitive, no Unicode normalisation. -/
def validName (s : String) : Bool :=
  1 ≤ s.utf8ByteSize && s.utf8ByteSize ≤ maxNameBytes && s != "." && s != ".." &&
    s.toList.all validNameChar

/-- A character of a media type's type or subtype (RFC 6838 `restricted-name`). -/
def mediaTypeChar (c : Char) : Bool :=
  c.isAlphanum || "!#$&^_.+-".toList.contains c

def mediaTypeName (s : String) : Bool :=
  match s.toList with
  | c :: rest => c.isAlphanum && rest.all mediaTypeChar
  | [] => false

/-- `type/subtype`, optionally followed by `;` and parameters in printable
ASCII, at most 255 bytes, e.g. `text/plain; charset=utf-8`. Stored as given:
no case folding. -/
def validMediaType (s : String) : Bool :=
  s.utf8ByteSize ≤ maxMediaTypeBytes &&
    match s.splitOn ";" with
    | [] => false
    | main :: params =>
      (match main.splitOn "/" with
       | [t, st] => mediaTypeName t && mediaTypeName st
       | _ => false) &&
      params.all fun p => p.toList.all fun c => 0x20 ≤ c.toNat && c.toNat ≤ 0x7E

/-- Limits of a version's `comment` (64 KiB) and `created_by` (1 KiB). -/
def validComment (s : String) : Bool := s.utf8ByteSize ≤ maxCommentBytes
def validCreatedBy (s : String) : Bool := s.utf8ByteSize ≤ maxCreatedByBytes

/-- An empty comment or author is no comment or author. -/
def nonEmpty (s : Option String) : Option String :=
  s.bind fun t => if t.isEmpty then none else some t

/-- The sizes of the chunks `size` bytes are split into: full chunks, then the
rest. Empty content has no chunks. -/
def chunkSizes (chunkSize size : Nat) : List Nat :=
  (List.replicate (size / chunkSize) chunkSize) ++
    (if size % chunkSize = 0 then [] else [size % chunkSize])

/-- A version string: numbers separated by dots, each at least 1 and without
leading zeros, e.g. `1` or `1.2.2.5`. -/
def validVersionString (v : String) : Bool :=
  (v.splitOn ".").all fun part =>
    !part.isEmpty && part.toList.all Char.isDigit && !part.startsWith "0"

/-- An app property's key: 1 to 255 bytes. -/
def validPropertyKey (k : String) : Bool := 1 ≤ k.utf8ByteSize && k.utf8ByteSize ≤ maxPropertyKeyBytes

def minPreviewPx : Nat := 16
def maxPreviewPx : Nat := 4096

def validPreviewPx (n : Nat) : Bool := minPreviewPx ≤ n && n ≤ maxPreviewPx

/-- The media type of an image, from its magic number: PNG, JPEG or WebP. The
library never decodes an image; anything else is not a preview. -/
def previewMediaType (image : List UInt8) : Option String :=
  if image.take 8 == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] then some "image/png"
  else if image.take 3 == [0xFF, 0xD8, 0xFF] then some "image/jpeg"
  else if image.take 4 == [0x52, 0x49, 0x46, 0x46] && (image.drop 8).take 4 == [0x57, 0x45, 0x42, 0x50]
    then some "image/webp"
  else none

/-- An app property's value: at most 64 KiB. -/
def validPropertyValue (v : String) : Bool := v.utf8ByteSize ≤ maxPropertyValueBytes

end Amqhora
