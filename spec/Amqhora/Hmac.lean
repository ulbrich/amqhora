/-
Amqhora specification: HMAC-SHA-256 (RFC 2104) and HKDF-SHA-256 (RFC 5869),
so that the model fixes keyed content hashes and name MACs exactly. The
generator checks both against the test vectors of RFC 4231 and RFC 5869.
-/
import Amqhora.Sha256

namespace Amqhora

/-- HMAC-SHA-256 of `msg` under `key`. -/
def hmacSha256 (key msg : ByteArray) : ByteArray :=
  let k := if key.size > 64 then Sha256.digest key else key
  let k := k ++ ⟨Array.replicate (64 - k.size) 0⟩
  let inner := ⟨k.data.map (· ^^^ 0x36)⟩
  let outer := ⟨k.data.map (· ^^^ 0x5c)⟩
  Sha256.digest (outer ++ Sha256.digest (inner ++ msg))

/-- HKDF-SHA-256: `length` bytes from `ikm`, with `salt` (empty: 32 zero
bytes) and `info`. -/
def hkdfSha256 (salt ikm info : ByteArray) (length : Nat) : ByteArray := Id.run do
  let prk := hmacSha256 (if salt.isEmpty then ⟨Array.replicate 32 0⟩ else salt) ikm
  let mut okm : ByteArray := .empty
  let mut t : ByteArray := .empty
  for i in [1:(length + 31) / 32 + 1] do
    t := hmacSha256 prk (t ++ info |>.push i.toUInt8)
    okm := okm ++ t
  return okm.extract 0 length

/-- Lowercase hex of bytes. -/
def hexOf (b : ByteArray) : String :=
  String.join (b.toList.map fun x =>
    let h := String.ofList (Nat.toDigits 16 x.toNat)
    if h.length == 1 then "0" ++ h else h)

/-- The key HKDF derives from the data key for one purpose:
`"amqhora/1 seal"`, `"amqhora/1 name"` or `"amqhora/1 content"`. -/
def derivedKey (dataKey : List UInt8) (purpose : String) : ByteArray :=
  hkdfSha256 .empty ⟨dataKey.toArray⟩ s!"amqhora/1 {purpose}".toUTF8 32

/-- A sealed name's MAC, for the unique index: HMAC of the plain name. -/
def nameMac (dataKey : List UInt8) (name : String) : String :=
  hexOf (hmacSha256 (derivedKey dataKey "name") name.toUTF8)

/-- A sealed blob's hash, and the MAC of sealed text in a signature's
payload: HMAC of the plain bytes. Plain SHA-256 would confirm a guess. -/
def contentMac (dataKey : List UInt8) (content : String) : String :=
  hexOf (hmacSha256 (derivedKey dataKey "content") content.toUTF8)

end Amqhora
