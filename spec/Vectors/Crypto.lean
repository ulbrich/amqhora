/-
Test vectors of the cryptographic primitives, which the model does not
compute; every implementation checks its own against them.
-/
import Vectors.Json

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Crypto vectors

The cryptographic primitives are not modelled; every implementation checks its
own against these published vectors. -/

/-- RFC 8032, section 7.1, tests 1 to 3: private key (seed), public key,
message, signature, all hex. -/
def ed25519Vectors : List (String × String × String × String × String) := [
  ("RFC 8032, 7.1, TEST 1", (testKeys[0]!).1, (testKeys[0]!).2, "",
   "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
  ("RFC 8032, 7.1, TEST 2", (testKeys[1]!).1, (testKeys[1]!).2, "72",
   "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
  ("RFC 8032, 7.1, TEST 3", (testKeys[2]!).1, (testKeys[2]!).2, "af82",
   "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a")]

/-- Ed25519 verification edge cases (SPECIFICATION 2.10): source, what the case
tests, public key, message, signature (hex), and whether libsodium's
`crypto_sign_verify_detached` accepts the signature. The first twelve are the
cases of "Taming the many EdDSAs" (Chalkias, Garillot, Nikolaenko, 2020;
github.com/novifinancial/ed25519-speccheck, cases.json); the others were built
with curve25519-dalek. Every expected value was checked with libsodium 1.0.18. -/
def ed25519VerifyVectors : List (String × String × String × String × String × Bool) :=
  let taming (n : Nat) := s!"Taming the many EdDSAs, case {n}"
  let dalek := "built with curve25519-dalek"
  let a := "c8f4cfd7ec9c81e16c77144a4d1ce0dca0339661df313cceb9203113468fb608"
  let r := "4faa93763d0702316ddef05a7921b30b30e81530b44cf9f35773ffee16f68638"
  let ident := "0100000000000000000000000000000000000000000000000000000000000000"
  let identP1 := "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"
  let zero := "0000000000000000000000000000000000000000000000000000000000000000"
  let hello := "68656c6c6f"
  let mixedA := "cbeae50270abfdffc2a0b63bf8efeb6555905c410c39f0927cbca3dee02484ec"
  [(taming 0, "S = 0, A and R of small order",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
    "8c93255d71dcab10e8f379c26200f3c7bd5f09d9bc3068d3ef4edeb4853022b6",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a0000000000000000000000000000000000000000000000000000000000000000", false),
   (taming 1, "A of small order, R of mixed order",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
    "9bd9f44f4dcc75bd531b56b2cd280b0bb38fc1cd6d1230e14861d861de092e79",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43a5bb704786be79fc476f91d3f3f89b03984d8068dcf1bb7dfc6637b45450ac04", false),
   (taming 2, "A of mixed order, R of small order",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43",
    "aebf3f2601a0c8c5d39cc7d8911642f740b78168218da8471772b35f9d35b9ab",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa8c4bd45aecaca5b24fb97bc10ac27ac8751a7dfe1baff8b953ec9f5833ca260e", false),
   (taming 3, "A and R of mixed order; the cofactorless equation holds",
    "cdb267ce40c5cd45306fa5d2f29731459387dbf9eb933b7bd5aed9a765b88d4d",
    "9bd9f44f4dcc75bd531b56b2cd280b0bb38fc1cd6d1230e14861d861de092e79",
    "9046a64750444938de19f227bb80485e92b83fdb4b6506c160484c016cc1852f87909e14428a7a1d62e9f22f3d3ad7802db02eb2e688b6c52fcd6648a98bd009", true),
   (taming 4, "A and R of mixed order; only the cofactored equation holds",
    "cdb267ce40c5cd45306fa5d2f29731459387dbf9eb933b7bd5aed9a765b88d4d",
    "e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec4011eaccd55b53f56c",
    "160a1cb0dc9c0258cd0a7d23e94d8fa878bcb1925f2c64246b2dee1796bed5125ec6bc982a269b723e0668e540911a9a6a58921d6925e434ab10aa7940551a09", false),
   (taming 5, "A of mixed order, R of order L; the cofactored equation holds only without pre-reducing k",
    "cdb267ce40c5cd45306fa5d2f29731459387dbf9eb933b7bd5aed9a765b88d4d",
    "e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec4011eaccd55b53f56c",
    "21122a84e0b5fca4052f5b1235c80a537878b38f3142356b2c2384ebad4668b7e40bc836dac0f71076f9abe3a53f9c03c1ceeeddb658d0030494ace586687405", false),
   (taming 6, "S just above L",
    "442aad9f089ad9e14647b1ef9099a1ff4798d78589e66f28eca69c11f582a623",
    "85e241a07d148b41e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec40",
    "e96f66be976d82e60150baecff9906684aebb1ef181f67a7189ac78ea23b6c0e547f7690a0e2ddcd04d87dbc3490dc19b3b3052f7ff0538cb68afb369ba3a514", false),
   (taming 7, "S far above L",
    "442aad9f089ad9e14647b1ef9099a1ff4798d78589e66f28eca69c11f582a623",
    "85e241a07d148b41e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec40",
    "8ce5b96c8f26d0ab6c47958c9e68b937104cd36e13c33566acd2fe8d38aa19427e71f98a473474f2f13f06f97c20d58cc3f54b8bd0d272f42b695dd7e89a8c22", false),
   (taming 8, "R a non-canonical encoding of a point of small order, reduced for the hash",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43",
    "9bedc267423725d473888631ebf45988bad3db83851ee85c85e241a07d148b41",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff03be9678ac102edcd92b0210bb34d7428d12ffc5df5f37e359941266a4e35f0f", false),
   (taming 9, "R a non-canonical encoding of a point of small order, not reduced for the hash",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43",
    "9bedc267423725d473888631ebf45988bad3db83851ee85c85e241a07d148b41",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffca8c5b64cd208982aa38d4936621a4775aa233aa0505711d8fdcfdaa943d4908", false),
   (taming 10, "A a non-canonical encoding of a point of small order, reduced for the hash",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
    "e96b7021eb39c1a163b6da4e3093dcd3f21387da4cc4572be588fafae23c155b",
    "a9d55260f765261eb9b84e106f665e00b867287a761990d7135963ee0a7d59dca5bb704786be79fc476f91d3f3f89b03984d8068dcf1bb7dfc6637b45450ac04", false),
   (taming 11, "A a non-canonical encoding of a point of small order, not reduced for the hash",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
    "39a591f5321bbe07fd5a23dc2f39d025d74526615746727ceefd6e82ae65c06f",
    "a9d55260f765261eb9b84e106f665e00b867287a761990d7135963ee0a7d59dca5bb704786be79fc476f91d3f3f89b03984d8068dcf1bb7dfc6637b45450ac04", false),
   (dalek, "a plain valid signature",
    a, hello, r ++ "b23edbcf847f5e3ab9c3eb762be27deb8d924823d78f74af5f2d6dff6d6c7c04", true),
   (dalek, "the same signature with S + L",
    a, hello, r ++ "9f12d12c9fe270928f60e3190adc5c008e924823d78f74af5f2d6dff6d6c7c14", false),
   (dalek, "the same signature with the top three bits of S set",
    a, hello, r ++ "b23edbcf847f5e3ab9c3eb762be27deb8d924823d78f74af5f2d6dff6d6c7ce4", false),
   (dalek, "A and R the neutral element, S = 0", ident, hello, ident ++ zero, false),
   (dalek, "A a point of order 8 with k A = 0; the equation holds",
    "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05", "6d35",
    r ++ "0909090909090909090909090909090909090909090909090909090909090909", false),
   (dalek, "R the neutral element; the equation holds",
    a, hello, ident ++ "62bfe51fbfd2a436438105fa723c3e920a0cc5c4ba74b3851ada6d756c46b004", false),
   (dalek, "A of mixed order with k a multiple of 8; the cofactorless equation holds",
    mixedA, "7834", r ++ "8b7a527a5ea30a6b9efcba3579188b9d4ef26d8a8202044cc62e582aec28c907", true),
   (dalek, "A of mixed order with k not a multiple of 8; only the cofactored equation holds",
    mixedA, "7830", r ++ "72b474a85e70b18f17ea2d6c4adaafe55c492cafa17070849a564b294715ee09", false),
   (dalek, "A the neutral element encoded as y = p + 1, R the neutral element, S = 0",
    identP1, hello, ident ++ zero, false),
   (dalek, "A the neutral element with the sign bit set, R the neutral element, S = 0",
    "0100000000000000000000000000000000000000000000000000000000000080", hello, ident ++ zero, false),
   (dalek, "R the neutral element encoded as y = p + 1; the equation holds for those bytes",
    a, hello, identP1 ++ "2c068619f3c941653ca1954dd33386b7146cda4c6dd25a6522c54f481426750b", false),
   (dalek, "A not on the curve (y = 2)",
    "0200000000000000000000000000000000000000000000000000000000000000", hello,
    r ++ "b23edbcf847f5e3ab9c3eb762be27deb8d924823d78f74af5f2d6dff6d6c7c04", false),
   (dalek, "A encoded as y = p (the point y = 0, of order 4) with k A = 0; the equation holds",
    "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", "7933",
    r ++ "0909090909090909090909090909090909090909090909090909090909090909", false),
   ("RFC 8032, 7.1, TEST 1", "a valid signature of the empty message",
    (testKeys[0]!).2, "",
    "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b", true),
   ("RFC 8032, 7.1, TEST 2", "a valid signature with one bit of the message changed",
    (testKeys[1]!).2, "73",
    "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00", false)]

def unhex (h : String) : ByteArray :=
  let digit (c : Char) : Nat := if c.isDigit then c.toNat - '0'.toNat else c.toNat - 'a'.toNat + 10
  let cs := h.toList.toArray
  ⟨(List.range (cs.size / 2)).toArray.map fun i => (16 * digit cs[2 * i]! + digit cs[2 * i + 1]!).toUInt8⟩

/-- RFC 4231, test cases 1 and 2: key, message, HMAC-SHA-256 (hex). -/
def hmacVectors : List (String × String × String × String) := [
  ("RFC 4231, 4.2, test case 1", "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b", hexOf "Hi There".toUTF8,
   "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"),
  ("RFC 4231, 4.3, test case 2", hexOf "Jefe".toUTF8, hexOf "what do ya want for nothing?".toUTF8,
   "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")]

/-- RFC 5869, A.1, test case 1: IKM, salt, info, length, OKM. -/
def hkdfVector : String × String × String × String × Nat × String :=
  ("RFC 5869, A.1, test case 1", "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b", "000102030405060708090a0b0c",
   "f0f1f2f3f4f5f6f7f8f9", 42,
   "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")

def hmacOk : Bool :=
  hmacVectors.all (fun (_, k, m, out) => hexOf (hmacSha256 (unhex k) (unhex m)) == out) &&
  let (_, ikm, salt, info, len, okm) := hkdfVector
  hexOf (hkdfSha256 (unhex salt) (unhex ikm) (unhex info) len) == okm

/-- The XChaCha20-Poly1305 test vector of draft-irtf-cfrg-xchacha-03, A.3.1:
key, nonce, associated data, plaintext, ciphertext with its tag. -/
def xchachaVector : List (String × String) := [
  ("source", "draft-irtf-cfrg-xchacha-03, A.3.1"),
  ("key", "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"),
  ("nonce", "404142434445464748494a4b4c4d4e4f5051525354555657"),
  ("aad", "50515253c0c1c2c3c4c5c6c7"),
  ("plaintext", hexOf "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".toUTF8),
  ("ciphertext", "bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b4522f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff921f9664c97637da9768812f615c68b13b52e" ++
    "c0875924c1c7987947deafd8780acf49")]

/-- Argon2id (RFC 9106, version 0x13, one lane, 32 bytes), computed with
golang.org/x/crypto/argon2 and checked with libsodium. -/
def argon2Vectors : List (String × String × Nat × Nat × String) := [
  ("password", "somesaltsomesalt", 8, 1, "05b6ca8f8038b683887ad4916533858b49cb52040126c134f4c6e9d8711b8c09"),
  ("password", "somesaltsomesalt", 65536, 3, "7664ad4ba1a3c999fcdd0991ffc2270f78302d2383233db5e7befc85d1bb1819")]

/-- Amqhora's own constructions with fixed random bytes: the keys HKDF
derives (computed here), a sealed name and a wrapped data key (computed with
golang.org/x/crypto, checked with libsodium). -/
def amqhoraVectors : Json :=
  let nonce := hexOf ⟨((List.range 24).map fun i => (0x40 + i).toUInt8).toArray⟩
  Json.mkObj [
    ("source", toJson "SPECIFICATION 2.11; sealed values computed with golang.org/x/crypto, checked with libsodium"),
    ("data_key", toJson (hexBytes testDataKey)),
    ("key_id", toJson (uuid testKeyId)),
    ("seal_key", toJson (hexOf (derivedKey testDataKey "seal"))),
    ("name_key", toJson (hexOf (derivedKey testDataKey "name"))),
    ("content_key", toJson (hexOf (derivedKey testDataKey "content"))),
    ("name", toJson "Secret"),
    ("name_mac", toJson (nameMac testDataKey "Secret")),
    ("content", toJson "secret"),
    ("content_mac", toJson (contentMac testDataKey "secret")),
    ("sealed_name", Json.mkObj [
      ("node", toJson (uuid 1)), ("nonce", toJson nonce),
      ("context", toJson (hexOf ("nodes.name".toUTF8.push 0 ++ unhex (uuid 1)))),
      ("sealed", toJson ("01000000000000000000000000a1b2c3d4" ++ nonce ++ "37da0d9c3536afda08bac1f0254272cc174850544ef8"))]),
    ("wrapped_key", Json.mkObj [
      ("id", toJson (uuid 10)), ("password", toJson "pw"),
      ("salt", toJson "101112131415161718191a1b1c1d1e1f"), ("memory_kib", toJson 8), ("passes", toJson 1),
      ("kek", toJson "6baca420aadef223f5f33c49ad52e44e678cfc854242e397e31b3700641bf9f4"),
      ("nonce", toJson nonce),
      ("context", toJson (hexOf ("encryption_keys.wrapped_key".toUTF8.push 0 ++ unhex (uuid 10)))),
      ("wrapped", toJson ("01000000000000000000000000a1b2c3d4" ++ nonce ++
        "e84bf594320f811dbda1daf0541f9c0f09de304bff8023a13812ead41324ccfa95cd5a056f93ac371b84469b6ea3a729"))])]

def writeCrypto (dir : String) : IO Unit := do
  let (hs, ikm, salt, info, len, okm) := hkdfVector
  let doc := Json.mkObj [
    ("format", toJson "amqhora-crypto/1"),
    ("generated_by", toJson s!"spec/Vectors.lean, Lean {Lean.versionString}"),
    ("license", toJson "CC0-1.0, except the ed25519_verify cases whose source starts with \"Taming the many EdDSAs\": Apache-2.0, from github.com/novifinancial/ed25519-speccheck"),
    ("ed25519", Json.arr (ed25519Vectors.toArray.map fun (source, seed, pub, msg, sig) =>
      Json.mkObj [("source", toJson source), ("private_key", toJson seed), ("public_key", toJson pub),
                  ("message", toJson msg), ("signature", toJson sig)])),
    ("ed25519_verify", Json.arr (ed25519VerifyVectors.toArray.map fun (source, what, pub, msg, sig, valid) =>
      Json.mkObj [("source", toJson source), ("case", toJson what), ("public_key", toJson pub),
                  ("message", toJson msg), ("signature", toJson sig), ("valid", toJson valid)])),
    ("hmac_sha256", Json.arr (hmacVectors.toArray.map fun (source, k, m, out) =>
      Json.mkObj [("source", toJson source), ("key", toJson k), ("message", toJson m), ("mac", toJson out)])),
    ("hkdf_sha256", Json.arr #[Json.mkObj [("source", toJson hs), ("ikm", toJson ikm), ("salt", toJson salt),
      ("info", toJson info), ("length", toJson len), ("okm", toJson okm)]]),
    ("xchacha20poly1305", Json.arr #[Json.mkObj (xchachaVector.map fun (k, v) => (k, toJson v))]),
    ("argon2id", Json.arr (argon2Vectors.toArray.map fun (pwd, salt, m, t, out) =>
      Json.mkObj [("source", toJson "golang.org/x/crypto/argon2, checked with libsodium"),
                  ("password", toJson pwd), ("salt", toJson (hexOf salt.toUTF8)), ("memory_kib", toJson m),
                  ("passes", toJson t), ("lanes", toJson 1), ("output", toJson out)])),
    ("amqhora", amqhoraVectors)]
  IO.FS.writeFile (dir ++ "/crypto.json") (doc.pretty ++ "\n")
  IO.println s!"crypto.json: {ed25519Vectors.length} Ed25519, {ed25519VerifyVectors.length} Ed25519 verification, {hmacVectors.length} HMAC, 1 HKDF, 1 XChaCha20-Poly1305, {argon2Vectors.length} Argon2id vectors; Amqhora's sealing"

/-- Standard test vectors of SHA-256 (FIPS 180-4 examples). -/
def sha256Ok : Bool :=
  contentHash "abc" == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" &&
  contentHash "" == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" &&
  contentHash "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq" ==
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
