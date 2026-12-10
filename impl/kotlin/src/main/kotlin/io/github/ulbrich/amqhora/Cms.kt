package io.github.ulbrich.amqhora

import org.bouncycastle.asn1.nist.NISTNamedCurves
import org.bouncycastle.crypto.params.ECDomainParameters
import org.bouncycastle.crypto.params.ECPublicKeyParameters
import org.bouncycastle.crypto.signers.ECDSASigner
import java.io.ByteArrayInputStream
import java.math.BigInteger
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.RSAPrivateCrtKey
import java.security.interfaces.RSAPrivateKey
import java.security.spec.MGF1ParameterSpec
import java.security.spec.PSSParameterSpec
import java.security.Signature as JcaSignature

// CMS signatures (README 2.10): a detached SignedData built around a signature an external signer makes, and verified
// against trust anchors and a time the caller gives. Decoding, the profile, the certificate profile (X509.kt), the path
// rules and the bytes written follow README 2.10 rule for rule (spec/Amqhora/Signatures.lean, State.cmsStatus, holds
// the order of the checks).

/** Limits of a CMS signature (README 2.10 and R13). */
internal const val MAX_CMS_BYTES = 65536
internal const val MAX_CMS_CERTS = 8
internal const val MAX_CHAIN_CERTS = 6

/** A hash of the CMS profile: the digest algorithm of a signature, and of a timestamp's message imprint. */
public enum class CmsHash(
    /** The name of the hash in the Java Cryptography Architecture, e.g. `SHA-256`. */
    public val jcaName: String,
    /** Its output in bytes. */
    public val size: Int,
    internal val oid: Oid,
) {
    SHA256("SHA-256", 32, Oid(2, 16, 840, 1, 101, 3, 4, 2, 1)),
    SHA384("SHA-384", 48, Oid(2, 16, 840, 1, 101, 3, 4, 2, 2)),
    SHA512("SHA-512", 64, Oid(2, 16, 840, 1, 101, 3, 4, 2, 3)),
    ;

    internal fun digest(b: ByteArray): ByteArray = MessageDigest.getInstance(jcaName).digest(b)

    internal companion object {
        fun of(oid: Oid): CmsHash? = entries.firstOrNull { it.oid == oid }
    }
}

internal enum class SigKind { ECDSA, PKCS1, PSS }

/** A signature algorithm of the CMS profile (README 2.10): the scheme and the hash, which is also the digest. */
public enum class CmsAlgorithm(
    /** The name, e.g. `ecdsa-sha256`. */
    public val text: String,
    internal val kind: SigKind,
    /** The hash. */
    public val hash: CmsHash,
) {
    ECDSA_SHA256("ecdsa-sha256", SigKind.ECDSA, CmsHash.SHA256),
    ECDSA_SHA384("ecdsa-sha384", SigKind.ECDSA, CmsHash.SHA384),
    ECDSA_SHA512("ecdsa-sha512", SigKind.ECDSA, CmsHash.SHA512),
    RSA_PKCS1_SHA256("rsa-pkcs1-sha256", SigKind.PKCS1, CmsHash.SHA256),
    RSA_PKCS1_SHA384("rsa-pkcs1-sha384", SigKind.PKCS1, CmsHash.SHA384),
    RSA_PKCS1_SHA512("rsa-pkcs1-sha512", SigKind.PKCS1, CmsHash.SHA512),
    RSA_PSS_SHA256("rsa-pss-sha256", SigKind.PSS, CmsHash.SHA256),
    RSA_PSS_SHA384("rsa-pss-sha384", SigKind.PSS, CmsHash.SHA384),
    RSA_PSS_SHA512("rsa-pss-sha512", SigKind.PSS, CmsHash.SHA512),
    ;

    override fun toString(): String = text

    public companion object {
        /** The algorithm named [text], e.g. `rsa-pss-sha256`; `null` for a name outside the profile. */
        @JvmStatic
        public fun fromText(text: String): CmsAlgorithm? = entries.firstOrNull { it.text == text }
    }
}

/**
 * An external signer: a smart card, an HSM or a remote signing service. The library builds the SignedData and asks it
 * for one signature.
 */
public interface CmsSigner {
    /**
     * The signer's certificate first, then the intermediates to include (the root may be left out): 1 to 8, each
     * once.
     */
    public fun certificates(): List<X509Certificate>

    /** The signature algorithm; it must fit the key of the signer's certificate. */
    public fun algorithm(): CmsAlgorithm

    /**
     * The signature over [signedAttributes], the DER of the signed attributes (a `SET OF`), as the algorithm defines
     * it: the signer hashes them. ECDSA signatures are DER (`Ecdsa-Sig-Value`). It runs outside any transaction of the
     * file (the checks of signing run before it and again after it); the container waits for it. Any exception it
     * throws, an [java.io.IOException] included, is passed on unchanged (not as a [StorageException]), and nothing
     * changes.
     */
    public fun signCms(signedAttributes: ByteArray): ByteArray
}

/** Asks a timestamp authority (TSA) for an RFC 3161 timestamp token: the network is the app's. */
public fun interface CmsTimestamper {
    /**
     * A timestamp token over [imprint], the hash of the signature value with [hash]. Any exception it throws, an
     * [java.io.IOException] included, fails the signing and is passed on unchanged (not as a [StorageException]); nothing
     * changes.
     */
    public fun timestamp(imprint: ByteArray, hash: CmsHash): ByteArray
}

/**
 * The optional parts of a CMS signature.
 *
 * @property signingTime The signing-time attribute in Unix milliseconds (whole seconds are written), if not `null`:
 *   what the signer claims, not a timestamp. The library adds none of its own.
 * @property timestamper If not `null`, makes a CAdES-T signature: the library checks its token as `verify` would
 *   (`INVALID_TIMESTAMP` if it is bad) and stores it as the one unsigned attribute.
 * @property tsaAnchors If any, the anchors the TSA's certificate must have a path to, valid at [time] (needed with
 *   them).
 * @property time Unix milliseconds.
 */
public data class CmsSignOptions(
    val signingTime: Long? = null,
    val timestamper: CmsTimestamper? = null,
    val tsaAnchors: List<X509Certificate> = emptyList(),
    val time: Long? = null,
)

/**
 * What verifying a CMS signature needs from the caller; Ed25519 ignores them.
 *
 * @property anchors The trust anchors: of each only the subject and the public key count, not its validity or
 *   extensions.
 * @property time When the certificates must be valid (Unix milliseconds), unless the signature has an RFC 3161
 *   timestamp; needed with [anchors]. The library has no clock of its own for this.
 */
public data class VerifyOptions(val anchors: List<X509Certificate> = emptyList(), val time: Long? = null)

/**
 * What [Container.verifyWith] finds. Besides [status], the fields are set for CMS signatures only, as far as
 * verifying got.
 *
 * @property signer The signer's certificate.
 * @property chain The certification path from it to an anchor (signer first, anchor last), or as far as it was built.
 *   Revocation (OCSP, CRL) is the caller's to check with these.
 * @property signingTime The signing-time attribute (Unix milliseconds), `null` without one: what the signer claims,
 *   not used for validation.
 * @property timestamp The genTime of the RFC 3161 timestamp, `null` without one.
 * @property tsaChain The path of the timestamp authority's certificate.
 * @property validatedAt The time the signer's path was validated at: [timestamp] if there is one, else the time of
 *   the [VerifyOptions].
 */
public data class Verification(
    val status: SignatureStatus,
    val signer: X509Certificate? = null,
    val chain: List<X509Certificate> = emptyList(),
    val signingTime: Long? = null,
    val timestamp: Long? = null,
    val tsaChain: List<X509Certificate> = emptyList(),
    val validatedAt: Long? = null,
)

/**
 * A [CmsSigner] with the private key in memory, for tests and simple use: ECDSA P-256 with SHA-256, P-384 with
 * SHA-384, or RSA-PSS with SHA-256 (a salt as long as the hash). [chain] is the key's certificate first, then the
 * intermediates. A key of another kind, or a first certificate that is not the key's, is an
 * [InvalidArgumentException].
 */
public class KeyCmsSigner(private val key: PrivateKey, chain: List<X509Certificate>) : CmsSigner {
    private val chain = chain.toList()
    private val alg: CmsAlgorithm

    init {
        val first =
            chain.firstOrNull() ?: throw InvalidArgumentException("a CMS signer needs a key and its certificate")
        val pub = parseCertificate(first.encoded)?.publicKey
        alg =
            when (key) {
                is ECPrivateKey -> {
                    val name =
                        listOf("P-256", "P-384").firstOrNull { n ->
                            val c = NISTNamedCurves.getByName(n)
                            c.n == key.params.order && c.g.affineXCoord.toBigInteger() == key.params.generator.affineX
                        } ?: throw InvalidArgumentException("the CMS key is not ECDSA P-256, P-384 or RSA")
                    val q = NISTNamedCurves.getByName(name).g.multiply(key.s).normalize()
                    if (pub !is PublicKey.Ec || pub.curve != name || pub.x != q.affineXCoord.toBigInteger() ||
                        pub.y != q.affineYCoord.toBigInteger()
                    ) {
                        throw InvalidArgumentException("the first certificate is not the key's")
                    }
                    if (name == "P-256") CmsAlgorithm.ECDSA_SHA256 else CmsAlgorithm.ECDSA_SHA384
                }
                is RSAPrivateKey -> {
                    val e = (key as? RSAPrivateCrtKey)?.publicExponent
                    if (pub !is PublicKey.Rsa || pub.n != key.modulus || e != null && BigInteger.valueOf(pub.e) != e) {
                        throw InvalidArgumentException("the first certificate is not the key's")
                    }
                    CmsAlgorithm.RSA_PSS_SHA256
                }
                else -> throw InvalidArgumentException("the CMS key is not ECDSA P-256, P-384 or RSA")
            }
    }

    override fun certificates(): List<X509Certificate> = chain

    override fun algorithm(): CmsAlgorithm = alg

    override fun signCms(signedAttributes: ByteArray): ByteArray {
        val s =
            when (alg) {
                CmsAlgorithm.ECDSA_SHA256 -> JcaSignature.getInstance("SHA256withECDSA")
                CmsAlgorithm.ECDSA_SHA384 -> JcaSignature.getInstance("SHA384withECDSA")
                else ->
                    JcaSignature.getInstance("RSASSA-PSS").apply {
                        setParameter(PSSParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA256, 32, 1))
                    }
            }
        s.initSign(key)
        s.update(signedAttributes)
        return s.sign()
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Object identifiers

private val OID_DATA = Oid(1, 2, 840, 113549, 1, 7, 1)
private val OID_SIGNED_DATA = Oid(1, 2, 840, 113549, 1, 7, 2)
private val OID_CONTENT_TYPE = Oid(1, 2, 840, 113549, 1, 9, 3)
private val OID_MESSAGE_DIGEST = Oid(1, 2, 840, 113549, 1, 9, 4)
private val OID_SIGNING_TIME = Oid(1, 2, 840, 113549, 1, 9, 5)
private val OID_SIGNING_CERT_V2 = Oid(1, 2, 840, 113549, 1, 9, 16, 2, 47)
private val OID_TIME_STAMP_TOKEN = Oid(1, 2, 840, 113549, 1, 9, 16, 2, 14)
private val OID_TST_INFO = Oid(1, 2, 840, 113549, 1, 9, 16, 1, 4)

private val ECDSA_OIDS =
    mapOf(
        CmsHash.SHA256 to Oid(1, 2, 840, 10045, 4, 3, 2),
        CmsHash.SHA384 to Oid(1, 2, 840, 10045, 4, 3, 3),
        CmsHash.SHA512 to Oid(1, 2, 840, 10045, 4, 3, 4),
    )
private val RSA_OIDS =
    mapOf(
        CmsHash.SHA256 to Oid(1, 2, 840, 113549, 1, 1, 11),
        CmsHash.SHA384 to Oid(1, 2, 840, 113549, 1, 1, 12),
        CmsHash.SHA512 to Oid(1, 2, 840, 113549, 1, 1, 13),
    )

/** The extensions a certificate may mark critical: key usage, SAN, basic constraints, policies, extended key usage. */
private val KNOWN_CRITICAL = listOf(EXT_KEY_USAGE, EXT_SAN, EXT_BASIC_CONSTRAINTS, EXT_POLICIES, EXT_EXT_KEY_USAGE)

private fun hashOf(oid: Oid, table: Map<CmsHash, Oid>): CmsHash? = table.entries.firstOrNull { it.value == oid }?.key

// ---------------------------------------------------------------------------------------------------------------
// Building

private fun attribute(oid: Oid, vararg values: ByteArray): ByteArray = derSeq(oid.der(), derSetOf(*values))

/**
 * A certificate as the caller gives it, read by the certificate profile: [InvalidArgumentException] if it does not
 * decode, or, with [inProfile], if it is outside the profile.
 */
private fun strictCertificate(c: X509Certificate, what: String, inProfile: Boolean): Cert {
    val cert =
        parseCertificate(c.encoded) ?: throw InvalidArgumentException("$what is not a certificate this library accepts")
    if (inProfile && !cert.inProfile) {
        throw InvalidArgumentException("$what is outside the certificate profile this library supports")
    }
    return cert
}

/** A signer checked against the profile, before anything is signed. */
internal class CmsBuilder(private val s: CmsSigner, private val opts: CmsSignOptions) {
    private val alg: CmsAlgorithm = s.algorithm()
    private val certs: List<Cert>
    private val tsaAnchors: List<Cert>

    init {
        val given = s.certificates().toList()
        if (given.isEmpty() || given.size > MAX_CMS_CERTS) {
            throw InvalidArgumentException("a CMS signer needs 1 to $MAX_CMS_CERTS certificates")
        }
        certs = given.map { strictCertificate(it, "a CMS signer's certificate", true) }
        for ((i, c) in certs.withIndex()) {
            if (certs.subList(0, i).any { it.sameAs(c) }) {
                throw InvalidArgumentException("a CMS certificate is there twice")
            }
        }
        if (!keyFits(alg.kind, certs[0].publicKey)) {
            throw InvalidArgumentException("$alg does not fit the signer's key")
        }
        if (opts.tsaAnchors.isNotEmpty() && opts.time == null) {
            throw InvalidArgumentException("CMS sign options with TSA anchors need a time")
        }
        tsaAnchors = opts.tsaAnchors.map { strictCertificate(it, "a TSA anchor", false) }
    }

    /** The SignedData over [payload]; runs outside any transaction. */
    fun build(payload: ByteArray): ByteArray {
        val leaf = certs[0]
        val attrs =
            mutableListOf(
                attribute(OID_CONTENT_TYPE, OID_DATA.der()),
                attribute(OID_MESSAGE_DIGEST, derOctets(alg.hash.digest(payload))),
                attribute(OID_SIGNING_CERT_V2, derSeq(derSeq(derSeq(derOctets(CmsHash.SHA256.digest(leaf.raw)))))),
            )
        opts.signingTime?.let { attrs.add(attribute(OID_SIGNING_TIME, derTime(it))) }
        val signed = derSetOf(*attrs.toTypedArray())
        val raw = callerCode { s.signCms(signed.copyOf()) }
        if (!verifyRaw(leaf.publicKey, alg.kind, alg.hash, signed, raw)) {
            throw InvalidArgumentException("the CMS signer's signature does not verify with its certificate")
        }
        var unsigned = ByteArray(0)
        val timestamper = opts.timestamper
        if (timestamper != null) {
            val token = callerCode { timestamper.timestamp(alg.hash.digest(raw), alg.hash) }
            checkToken(token, raw)
            unsigned = derTlv(0xa1, attribute(OID_TIME_STAMP_TOKEN, token))
        }
        val signedImplicit = signed.copyOf().also { it[0] = 0xa0.toByte() }
        val signerInfo =
            derSeq(
                derInt(1),
                derSeq(leaf.rawIssuer, derInt(leaf.serial)),
                derSeq(alg.hash.oid.der()),
                signedImplicit,
                sigAlgId(alg),
                derOctets(raw),
                unsigned,
            )
        val sd =
            derSeq(
                derInt(1),
                derSetOf(derSeq(alg.hash.oid.der())),
                derSeq(OID_DATA.der()),
                derTlv(0xa0, *sortDer(certs.map { it.raw }).toTypedArray()),
                derSetOf(signerInfo),
            )
        val der = derSeq(OID_SIGNED_DATA.der(), derTlv(0xa0, sd))
        if (der.size > MAX_CMS_BYTES) {
            if (unsigned.isNotEmpty()) {
                throw fail(
                    Code.INVALID_TIMESTAMP,
                    "with the timestamp the SignedData would be longer than $MAX_CMS_BYTES bytes",
                )
            }
            throw InvalidArgumentException("the SignedData would be longer than $MAX_CMS_BYTES bytes")
        }
        return der
    }

    /**
     * Checks a timestamp token over the signature value [sig] as verifying would: it decodes, holds at most 8
     * certificates, is in the profile, verifies, and, with TSA anchors, the TSA's path reaches one, keeps the rules and
     * is valid at the options' time.
     */
    private fun checkToken(token: ByteArray, sig: ByteArray) {
        fun bad(why: String) = fail(Code.INVALID_TIMESTAMP, "the timestamp token $why")
        val sd = decodeContentInfo(token, true) ?: throw bad("does not decode")
        if (sd.nCerts > MAX_CMS_CERTS) throw bad("has more than $MAX_CMS_CERTS certificates")
        val p = checkProfile(sd, true) ?: throw bad("is outside the profile")
        if (!p.verifies(sd.eContent ?: ByteArray(0)) ||
            !sd.tst!!.imprint.contentEquals(p.imprintHash!!.digest(sig))
        ) {
            throw bad("does not verify")
        }
        if (tsaAnchors.isNotEmpty()) {
            val (path, ok) = buildPath(tsaAnchors, p.certs, p.leaf)
            if (!ok || !pathAllowed(path, true) || pathTimeStatus(path, opts.time!!) != null) {
                throw bad("has no valid path to a TSA anchor")
            }
        }
    }
}

/**
 * The signatureAlgorithm of a SignerInfo: ECDSA without parameters (RFC 5758), PKCS #1 v1.5 with NULL, PSS with its
 * parameters spelled out (RFC 4055).
 */
private fun sigAlgId(a: CmsAlgorithm): ByteArray = when (a.kind) {
    SigKind.ECDSA -> derSeq(ECDSA_OIDS.getValue(a.hash).der())
    SigKind.PKCS1 -> derSeq(RSA_OIDS.getValue(a.hash).der(), DER_NULL)
    SigKind.PSS -> {
        val hash = derSeq(a.hash.oid.der(), DER_NULL)
        val params =
            derSeq(
                derTlv(0xa0, hash),
                derTlv(0xa1, derSeq(OID_MGF1.der(), hash)),
                derTlv(0xa2, derInt(a.hash.size.toLong())),
            )
        derSeq(OID_RSA_PSS.der(), params)
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Decoding: what does not decode is CORRUPT

private class AlgorithmId(val oid: Oid, val params: ByteArray?)

private class CmsAttribute(val oid: Oid, val values: List<ByteArray>)

private class SignerInfo(
    val version: Long,
    val byIssuer: Boolean,
    val issuer: ByteArray?,
    val serial: BigInteger?,
    val digestAlg: AlgorithmId,
    val signedRaw: ByteArray?,
    val signed: List<CmsAttribute>,
    val sigAlg: AlgorithmId,
    val signature: ByteArray,
    val unsigned: List<CmsAttribute>,
)

private class TstInfo(val version: Long, val imprintAlg: AlgorithmId, val imprint: ByteArray, val genTime: Long)

private class SignedData(
    val version: Long,
    val digestAlgs: List<AlgorithmId>,
    val eContentType: Oid,
    /** `null` if absent. */
    val eContent: ByteArray?,
    val hasCertField: Boolean,
    val certs: List<Cert>,
    val otherChoices: Boolean,
    val nCerts: Int,
    val hasCrls: Boolean,
    val signers: List<SignerInfo>,
    val tokens: List<SignedData>,
    val tst: TstInfo?,
)

private fun readAlgorithm(der: Der): AlgorithmId {
    val seq = der.read(Der.TAG_SEQUENCE).orBad()
    val oid = seq.readOid().orBad()
    var params: ByteArray? = null
    if (!seq.isEmpty) {
        params = seq.readAnyElement().orBad().bytes()
        need(seq.isEmpty)
    }
    return AlgorithmId(oid, params)
}

/** A ContentInfo with a SignedData; `null` if it does not decode. A [token] is a timestamp token. */
private fun decodeContentInfo(der: ByteArray, token: Boolean): SignedData? = try {
    decodeContentInfoOrThrow(der, token)
} catch (_: Malformed) {
    null
}

private fun decodeContentInfoOrThrow(der: ByteArray, token: Boolean): SignedData {
    val input = Der(der)
    val ci = input.read(Der.TAG_SEQUENCE).orBad()
    need(input.isEmpty)
    need(ci.readOid().orBad() == OID_SIGNED_DATA)
    val content = ci.read(Der.context(0)).orBad()
    need(ci.isEmpty)
    val sdIn = content.read(Der.TAG_SEQUENCE).orBad()
    need(content.isEmpty)
    val version = sdIn.readInt64().orBad()
    val set = sdIn.read(Der.TAG_SET).orBad()
    val digestAlgs = ArrayList<AlgorithmId>()
    while (!set.isEmpty) digestAlgs.add(readAlgorithm(set))
    val encap = sdIn.read(Der.TAG_SEQUENCE).orBad()
    val eContentType = encap.readOid().orBad()
    var eContent: ByteArray? = null
    if (!encap.isEmpty) {
        val explicit = encap.read(Der.context(0)).orBad()
        val octets = explicit.read(Der.TAG_OCTET_STRING).orBad()
        need(explicit.isEmpty && encap.isEmpty)
        eContent = octets.bytes()
    }
    var hasCertField = false
    val certs = ArrayList<Cert>()
    var otherChoices = false
    var nCerts = 0
    if (sdIn.peek(Der.context(0))) {
        val list = sdIn.read(Der.context(0)).orBad()
        hasCertField = true
        while (!list.isEmpty) {
            val elem = list.readAnyElement().orBad()
            nCerts++
            if (list.tag != Der.TAG_SEQUENCE) {
                otherChoices = true
                continue
            }
            certs.add(parseCertificate(elem.bytes()).orBad())
        }
    }
    var hasCrls = false
    if (sdIn.peek(Der.context(1))) {
        need(sdIn.skip(Der.context(1)))
        hasCrls = true
    }
    val infos = sdIn.read(Der.TAG_SET).orBad()
    need(sdIn.isEmpty)
    val signers = ArrayList<SignerInfo>()
    while (!infos.isEmpty) signers.add(decodeSignerInfo(infos))
    var tst: TstInfo? = null
    val tokens = ArrayList<SignedData>()
    if (token) {
        if (eContent != null && eContentType == OID_TST_INFO) tst = decodeTstInfo(eContent)
    } else if (signers.isNotEmpty()) {
        // the timestamp tokens of the first SignerInfo
        for (a in signers[0].unsigned) {
            if (a.oid != OID_TIME_STAMP_TOKEN) continue
            for (v in a.values) tokens.add(decodeContentInfoOrThrow(v, true))
        }
    }
    return SignedData(
        version,
        digestAlgs,
        eContentType,
        eContent,
        hasCertField,
        certs,
        otherChoices,
        nCerts,
        hasCrls,
        signers,
        tokens,
        tst,
    )
}

private fun decodeSignerInfo(input: Der): SignerInfo {
    val seq = input.read(Der.TAG_SEQUENCE).orBad()
    val version = seq.readInt64().orBad()
    var byIssuer = false
    var issuer: ByteArray? = null
    var serial: BigInteger? = null
    when {
        seq.peek(Der.TAG_SEQUENCE) -> {
            val ias = seq.read(Der.TAG_SEQUENCE).orBad()
            issuer = ias.readElement(Der.TAG_SEQUENCE).orBad().bytes()
            serial = ias.readBigInteger().orBad()
            need(ias.isEmpty)
            byIssuer = true
        }
        seq.peek(Der.contextPrimitive(0)) -> need(seq.skip(Der.contextPrimitive(0)))
        else -> throw Malformed()
    }
    val digestAlg = readAlgorithm(seq)
    var signedRaw: ByteArray? = null
    var signed = emptyList<CmsAttribute>()
    if (seq.peek(Der.context(0))) {
        signedRaw = seq.readElement(Der.context(0)).orBad().bytes()
        signed = decodeAttributes(signedRaw, Der.context(0))
    }
    val sigAlg = readAlgorithm(seq)
    val signature = seq.read(Der.TAG_OCTET_STRING).orBad().bytes()
    var unsigned = emptyList<CmsAttribute>()
    if (seq.peek(Der.context(1))) {
        unsigned = decodeAttributes(seq.readElement(Der.context(1)).orBad().bytes(), Der.context(1))
    }
    need(seq.isEmpty)
    return SignerInfo(version, byIssuer, issuer, serial, digestAlg, signedRaw, signed, sigAlg, signature, unsigned)
}

private fun decodeAttributes(raw: ByteArray, tag: Int): List<CmsAttribute> {
    val set = Der(raw).read(tag).orBad()
    val attrs = ArrayList<CmsAttribute>()
    while (!set.isEmpty) {
        val seq = set.read(Der.TAG_SEQUENCE).orBad()
        val oid = seq.readOid().orBad()
        val values = seq.read(Der.TAG_SET).orBad()
        need(seq.isEmpty)
        val found = ArrayList<ByteArray>()
        while (!values.isEmpty) found.add(values.readAnyElement().orBad().bytes())
        attrs.add(CmsAttribute(oid, found))
    }
    return attrs
}

private fun decodeTstInfo(der: ByteArray): TstInfo {
    val input = Der(der)
    val seq = input.read(Der.TAG_SEQUENCE).orBad()
    need(input.isEmpty)
    val version = seq.readInt64().orBad()
    seq.readOid().orBad() // policy
    val imprint = seq.read(Der.TAG_SEQUENCE).orBad()
    val imprintAlg = readAlgorithm(imprint)
    val octets = imprint.read(Der.TAG_OCTET_STRING).orBad().bytes()
    need(imprint.isEmpty)
    need(seq.skip(Der.TAG_INTEGER)) // serial number
    val gen = seq.read(Der.TAG_GENERALIZED_TIME).orBad().bytes()
    val genTime = parseTstTime(String(gen, Charsets.ISO_8859_1)).orBad()
    return TstInfo(version, imprintAlg, octets, genTime)
}

/** YYYYMMDDHHMMSS[.f…]Z, as RFC 3161 allows; the fraction is cut to milliseconds. */
private fun parseTstTime(s: String): Long? {
    if (s.length < 15 || s.last() != 'Z') return null
    if (s.substring(0, 14).any { it !in '0'..'9' }) return null
    val year = s.substring(0, 4).toInt()
    val month = s.substring(4, 6).toInt()
    val day = s.substring(6, 8).toInt()
    val hour = s.substring(8, 10).toInt()
    val minute = s.substring(10, 12).toInt()
    val second = s.substring(12, 14).toInt()
    if (month !in 1..12 || day < 1 || day > java.time.YearMonth.of(year, month).lengthOfMonth() || hour > 23 ||
        minute > 59 || second > 59
    ) {
        return null
    }
    var ms = java.time.LocalDateTime.of(year, month, day, hour, minute, second)
        .toEpochSecond(java.time.ZoneOffset.UTC) * 1000
    val frac = s.substring(14, s.length - 1)
    if (frac.isNotEmpty()) {
        if (frac.length < 2 || frac[0] != '.' || frac.last() == '0') return null
        val digits = frac.substring(1)
        if (digits.any { it !in '0'..'9' }) return null
        ms += (digits + "00").substring(0, 3).toLong()
    }
    return ms
}

// ---------------------------------------------------------------------------------------------------------------
// The profile: what is outside it is UNSUPPORTED_VERSION

/** What the profile check finds in a SignedData. */
private class Profiled(
    val leaf: Cert,
    val kind: SigKind,
    val hash: CmsHash,
    val si: SignerInfo,
    val certs: List<Cert>,
) {
    var digest: ByteArray = ByteArray(0)
    var essHash: CmsHash = CmsHash.SHA256
    var essCertHash: ByteArray = ByteArray(0)
    var signingTime: Long? = null
    var token: Profiled? = null
    var tokenData: SignedData? = null
    var imprintHash: CmsHash? = null

    /** The cryptography of the SignedData over [content]. */
    fun verifies(content: ByteArray): Boolean {
        val signed = si.signedRaw!!.copyOf().also { it[0] = 0x31 }
        return digest.contentEquals(hash.digest(content)) && verifyRaw(leaf.publicKey, kind, hash, signed, si.signature)
    }

    /** signing-certificate-v2: the first ESSCertIDv2's hash algorithm (SHA-256 if absent) and hash. */
    fun readEss(value: ByteArray): Boolean {
        val v = Der(value)
        val sc = v.read(Der.TAG_SEQUENCE) ?: return false
        if (!v.isEmpty) return false
        val ids = sc.read(Der.TAG_SEQUENCE) ?: return false
        val id = ids.read(Der.TAG_SEQUENCE) ?: return false
        essHash = CmsHash.SHA256
        if (id.peek(Der.TAG_SEQUENCE)) {
            val a =
                try {
                    readAlgorithm(id)
                } catch (_: Malformed) {
                    return false
                }
            essHash = plainHash(a) ?: return false
        }
        essCertHash = id.read(Der.TAG_OCTET_STRING)?.bytes() ?: return false
        return true
    }
}

private fun nullOrAbsent(params: ByteArray?): Boolean = params == null || params.contentEquals(DER_NULL)

/** SHA-256, SHA-384 or SHA-512 with absent or NULL parameters. */
private fun plainHash(a: AlgorithmId): CmsHash? = CmsHash.of(a.oid)?.takeIf { nullOrAbsent(a.params) }

private fun checkProfile(sd: SignedData, token: Boolean): Profiled? {
    val wantVersion = if (token) 3L else 1L
    val wantType = if (token) OID_TST_INFO else OID_DATA
    if (sd.version != wantVersion || sd.eContentType != wantType || (sd.eContent != null) != token ||
        sd.certs.any { !it.inProfile } || !sd.hasCertField || sd.otherChoices || sd.hasCrls || sd.signers.size != 1 ||
        sd.digestAlgs.size != 1
    ) {
        return null
    }
    val si = sd.signers[0]
    if (si.version != 1L || !si.byIssuer || si.signedRaw == null) return null
    val h = plainHash(si.digestAlg) ?: return null
    if (sd.digestAlgs[0].oid != si.digestAlg.oid || !nullOrAbsent(sd.digestAlgs[0].params)) return null
    val leaf = sd.certs.firstOrNull { it.rawIssuer.contentEquals(si.issuer) && it.serial == si.serial } ?: return null
    val kind = signatureKind(si.sigAlg, h) ?: return null
    if (!keyFits(kind, leaf.publicKey)) return null
    val p = Profiled(leaf, kind, h, si, sd.certs)
    // the signed attributes: each type once, with one value
    val seen = HashSet<Oid>()
    var hasType = false
    var hasDigest = false
    var hasEss = false
    for (a in si.signed) {
        if (!seen.add(a.oid)) return null
        val isOne = a.values.size == 1
        when {
            a.oid == OID_CONTENT_TYPE -> {
                if (!isOne) return null
                val v = Der(a.values[0])
                if (v.readOid() != wantType || !v.isEmpty) return null
                hasType = true
            }
            a.oid == OID_MESSAGE_DIGEST -> {
                if (!isOne) return null
                val v = Der(a.values[0])
                val md = v.read(Der.TAG_OCTET_STRING) ?: return null
                if (!v.isEmpty) return null
                p.digest = md.bytes()
                hasDigest = true
            }
            a.oid == OID_SIGNING_CERT_V2 && !token -> {
                if (!isOne || !p.readEss(a.values[0])) return null
                hasEss = true
            }
            a.oid == OID_SIGNING_TIME && !token -> {
                if (!isOne) return null
                val v = Der(a.values[0])
                val t = (if (v.peek(Der.TAG_UTC_TIME)) v.readUtcTime() else v.readGeneralizedTime()) ?: return null
                if (!v.isEmpty) return null
                p.signingTime = t
            }
        }
    }
    if (!hasType || !hasDigest || !token && !hasEss) return null
    if (token) {
        val tst = sd.tst ?: return null
        if (tst.version != 1L) return null
        p.imprintHash = plainHash(tst.imprintAlg) ?: return null
        return p
    }
    // unsigned attributes: none, or one timestamp token
    if (si.unsigned.isNotEmpty()) {
        if (si.unsigned.size != 1 || si.unsigned[0].oid != OID_TIME_STAMP_TOKEN || sd.tokens.size != 1) return null
        p.token = checkProfile(sd.tokens[0], true) ?: return null
        p.tokenData = sd.tokens[0]
    }
    return p
}

/** Checks a signatureAlgorithm against the digest algorithm [h]. */
private fun signatureKind(a: AlgorithmId, h: CmsHash): SigKind? {
    hashOf(a.oid, ECDSA_OIDS)?.let { return if (it == h && a.params == null) SigKind.ECDSA else null }
    hashOf(a.oid, RSA_OIDS)?.let { return if (it == h && nullOrAbsent(a.params)) SigKind.PKCS1 else null }
    if (a.oid == OID_RSA) return if (nullOrAbsent(a.params)) SigKind.PKCS1 else null
    if (a.oid != OID_RSA_PSS || a.params == null) return null
    return if (pssHash(a.params) == h) SigKind.PSS else null
}

/**
 * The hash of RSASSA-PSS-params in the profile, of a SignerInfo and of a certificate alike: the hash, MGF1 with the
 * same hash, a salt as long as the hash, the trailer field 1; `null` for other parameters.
 */
internal fun pssHash(params: ByteArray): CmsHash? = try {
    val input = Der(params)
    val seq = input.read(Der.TAG_SEQUENCE).orBad()
    need(input.isEmpty)
    var e = seq.read(Der.context(0)).orBad()
    val h = plainHash(readAlgorithm(e)).orBad()
    need(e.isEmpty)
    e = seq.read(Der.context(1)).orBad()
    val mgf = e.read(Der.TAG_SEQUENCE).orBad()
    need(e.isEmpty && mgf.readOid() == OID_MGF1)
    need(plainHash(readAlgorithm(mgf)) == h && mgf.isEmpty)
    e = seq.read(Der.context(2)).orBad()
    need(e.readInt64() == h.size.toLong() && e.isEmpty)
    if (seq.peek(Der.context(3))) {
        e = seq.read(Der.context(3)).orBad()
        need(e.readInt64() == 1L && e.isEmpty)
    }
    need(seq.isEmpty)
    h
} catch (_: Malformed) {
    null
}

/** Whether a public key (in the profile, or `null`) fits an algorithm: ECDSA for EC keys, PKCS #1 or PSS for RSA. */
private fun keyFits(kind: SigKind, pub: PublicKey?): Boolean = when (pub) {
    is PublicKey.Ec -> kind == SigKind.ECDSA
    is PublicKey.Rsa -> kind == SigKind.PKCS1 || kind == SigKind.PSS
    null -> false
}

// ---------------------------------------------------------------------------------------------------------------
// Signatures, as Go's crypto/ecdsa and crypto/rsa verify them

/** Whether [sig] is [kind] with [hash] over [message] by [pub]. */
private fun verifyRaw(pub: PublicKey?, kind: SigKind, hash: CmsHash, message: ByteArray, sig: ByteArray): Boolean {
    val d = hash.digest(message)
    return when (pub) {
        is PublicKey.Ec -> kind == SigKind.ECDSA && verifyEcdsa(pub, d, sig)
        is PublicKey.Rsa ->
            when (kind) {
                SigKind.PKCS1 -> verifyPkcs1(pub, hash, d, sig)
                SigKind.PSS -> verifyPss(pub, hash, d, sig)
                SigKind.ECDSA -> false
            }
        null -> false
    }
}

/** Go's `ecdsa.VerifyASN1`: a strict DER `Ecdsa-Sig-Value`, r and s in [1, n-1]. */
private fun verifyEcdsa(pub: PublicKey.Ec, digest: ByteArray, sig: ByteArray): Boolean {
    val input = Der(sig)
    val inner = input.read(Der.TAG_SEQUENCE) ?: return false
    if (!input.isEmpty) return false
    val r = inner.readUnsignedBytes() ?: return false
    val s = inner.readUnsignedBytes() ?: return false
    if (!inner.isEmpty) return false
    val params = pub.params
    val n = params.n
    val rv = BigInteger(1, r)
    val sv = BigInteger(1, s)
    if (rv.signum() == 0 || sv.signum() == 0 || rv >= n || sv >= n) return false
    val domain = ECDomainParameters(params.curve, params.g, n, params.h)
    val q = params.curve.createPoint(pub.x, pub.y)
    val v = ECDSASigner()
    v.init(false, ECPublicKeyParameters(q, domain))
    return v.verifySignature(digest, rv, sv)
}

/** The checks of Go's `crypto/rsa` on a public key before it verifies. */
private fun rsaKeyOk(pub: PublicKey.Rsa): Boolean =
    pub.n.bitLength() >= 1024 && pub.n.testBit(0) && pub.e >= 2 && pub.e and 1L == 1L && pub.e <= Int.MAX_VALUE

/** `sig^e mod n` as k bytes, or `null` if [sig] is not k bytes or not below n. */
private fun rsaEncrypt(pub: PublicKey.Rsa, sig: ByteArray): ByteArray? {
    val k = (pub.n.bitLength() + 7) / 8
    if (sig.size != k) return null
    val s = BigInteger(1, sig)
    if (s >= pub.n) return null
    val m = s.modPow(BigInteger.valueOf(pub.e), pub.n).toByteArray()
    val out = ByteArray(k)
    val from = maxOf(0, m.size - k)
    System.arraycopy(m, from, out, k - (m.size - from), m.size - from)
    return out
}

private val DIGEST_INFO_PREFIXES =
    mapOf(
        CmsHash.SHA256 to "3031300d060960864801650304020105000420",
        CmsHash.SHA384 to "3041300d060960864801650304020205000430",
        CmsHash.SHA512 to "3051300d060960864801650304020305000440",
    )

private fun verifyPkcs1(pub: PublicKey.Rsa, hash: CmsHash, digest: ByteArray, sig: ByteArray): Boolean {
    if (!rsaKeyOk(pub)) return false
    val em = rsaEncrypt(pub, sig) ?: return false
    val prefix = fromHex(DIGEST_INFO_PREFIXES.getValue(hash))!!
    val k = em.size
    if (k < prefix.size + digest.size + 11) return false
    val expected = ByteArray(k)
    expected[1] = 1
    for (i in 2 until k - prefix.size - digest.size - 1) expected[i] = 0xff.toByte()
    System.arraycopy(prefix, 0, expected, k - prefix.size - digest.size, prefix.size)
    System.arraycopy(digest, 0, expected, k - digest.size, digest.size)
    return MessageDigest.isEqual(em, expected)
}

private fun mgf1Xor(out: ByteArray, from: Int, len: Int, hash: CmsHash, seed: ByteArray) {
    var counter = 0
    var done = 0
    while (done < len) {
        val md = MessageDigest.getInstance(hash.jcaName)
        md.update(seed)
        md.update(
            byteArrayOf(
                (counter ushr 24).toByte(),
                (counter ushr 16).toByte(),
                (counter ushr 8).toByte(),
                counter.toByte(),
            ),
        )
        val block = md.digest()
        var i = 0
        while (i < block.size && done < len) {
            out[from + done] = (out[from + done].toInt() xor block[i].toInt()).toByte()
            i++
            done++
        }
        counter++
    }
}

/** Go's RSASSA-PSS verification with a salt as long as the hash. */
private fun verifyPss(pub: PublicKey.Rsa, hash: CmsHash, digest: ByteArray, sig: ByteArray): Boolean {
    if (!rsaKeyOk(pub)) return false
    var em = rsaEncrypt(pub, sig) ?: return false
    val emBits = pub.n.bitLength() - 1
    val emLen = (emBits + 7) / 8
    while (em.size > emLen && em.isNotEmpty()) {
        if (em[0].toInt() != 0) return false
        em = em.copyOfRange(1, em.size)
    }
    val hLen = hash.size
    val sLen = hLen
    if (digest.size != hLen) return false
    if (emLen < hLen + sLen + 2) return false
    if (em[emLen - 1].toInt() and 0xff != 0xbc) return false
    val dbLen = emLen - hLen - 1
    val h = em.copyOfRange(dbLen, emLen - 1)
    val bitMask = 0xff ushr (8 * emLen - emBits)
    if (em[0].toInt() and 0xff and bitMask.inv() != 0) return false
    val db = em.copyOfRange(0, dbLen)
    mgf1Xor(db, 0, dbLen, hash, h)
    db[0] = (db[0].toInt() and bitMask).toByte()
    val psLen = emLen - hLen - sLen - 2
    for (i in 0 until psLen) if (db[i].toInt() != 0) return false
    if (db[psLen].toInt() != 1) return false
    val salt = db.copyOfRange(dbLen - sLen, dbLen)
    val md = MessageDigest.getInstance(hash.jcaName)
    md.update(ByteArray(8))
    md.update(digest)
    md.update(salt)
    return MessageDigest.isEqual(md.digest(), h)
}

// ---------------------------------------------------------------------------------------------------------------
// Certification paths

/** [p]'s subject is [c]'s issuer and [p]'s key verifies [c]'s signature (Go's `CheckSignature`). */
private fun issuedBy(c: Cert, p: Cert): Boolean {
    val alg = c.signatureAlgorithm ?: return false
    if (!p.rawSubject.contentEquals(c.rawIssuer)) return false
    val key = p.publicKey ?: return false
    val d = alg.hash.digest(c.rawTbs)
    return when (key) {
        is PublicKey.Ec -> alg.ecdsa && verifyEcdsa(key, d, c.signature)
        is PublicKey.Rsa ->
            when {
                alg.ecdsa -> false
                alg.pss -> verifyPss(key, alg.hash, d, c.signature)
                else -> verifyPkcs1(key, alg.hash, d, c.signature)
            }
    }
}

/**
 * A path built greedily, without backtracking: from the last certificate, the first anchor that issued it ends the
 * path; else the first certificate of [pool] that issued it and is not on the path yet comes next. At most 6
 * certificates with the anchor. The flag is `false` if no anchor was reached; the path is then as far as it got.
 */
private fun buildPath(anchors: List<Cert>, pool: List<Cert>, leaf: Cert): Pair<List<Cert>, Boolean> {
    val path = mutableListOf(leaf)
    while (path.size < MAX_CHAIN_CERTS) {
        val last = path.last()
        anchors.firstOrNull { issuedBy(last, it) }?.let {
            path.add(it)
            return path to true
        }
        val next = pool.firstOrNull { p -> path.none { it.sameAs(p) } && issuedBy(last, p) } ?: return path to false
        path.add(next)
    }
    return path to false
}

private fun unknownCritical(c: Cert): Boolean =
    c.extensions.any { e -> e.critical && KNOWN_CRITICAL.none { it.contentEquals(e.id) } }

/** The constraints of a path, anchor last (of which only name and key count). */
private fun pathAllowed(path: List<Cert>, tsa: Boolean): Boolean {
    val leaf = path[0]
    val usage =
        if (tsa) {
            leaf.extKeyUsage.any { it.contentEquals(OID_TIME_STAMPING) }
        } else {
            !leaf.hasExtension(EXT_KEY_USAGE) || leaf.keyUsage and 0b11 != 0
        }
    if (!usage || unknownCritical(leaf)) return false
    for ((i, c) in path.subList(1, path.size - 1).withIndex()) {
        val limited = c.maxPathLen >= 0
        val certSign = !c.hasExtension(EXT_KEY_USAGE) || c.keyUsage and (1 shl 5) != 0
        if (!c.basicConstraintsValid || !c.isCA || !certSign || unknownCritical(c) || limited && i > c.maxPathLen) {
            return false
        }
    }
    return true
}

/**
 * `null` if every certificate but the anchor is valid at [t] (both ends included, in milliseconds); else, for the
 * first that is not, from the end certificate up, not yet valid or expired by the side of its validity [t] falls on.
 */
private fun pathTimeStatus(path: List<Cert>, t: Long): SignatureStatus? {
    for (c in path.subList(0, path.size - 1)) {
        if (t < c.notBefore) return SignatureStatus.NOT_YET_VALID
        if (t > c.notAfter) return SignatureStatus.EXPIRED
    }
    return null
}

// ---------------------------------------------------------------------------------------------------------------
// Verifying

/** Trust anchors as the caller gives them, and their parsed form. */
internal class Anchors(val given: List<X509Certificate>) {
    val parsed: List<Cert> = given.map { strictCertificate(it, "a trust anchor", false) }

    /** The caller's certificate for [c] if it is an anchor, else one made from its DER. */
    fun certificate(c: Cert): X509Certificate {
        val i = parsed.indexOfFirst { it === c }
        if (i >= 0) return given[i]
        return try {
            org.bouncycastle.jcajce.provider.asymmetric.x509.CertificateFactory()
                .engineGenerateCertificate(ByteArrayInputStream(c.raw)) as X509Certificate
        } catch (e: Exception) {
            throw InternalException("a certificate that verified cannot be represented as an X509Certificate", e)
        }
    }
}

/**
 * Verifies a stored SignedData over [payload] in the order of README 2.10 (spec/Amqhora/Signatures.lean,
 * State.cmsStatus). [now] compares the payload with the container, for a signature that is correct.
 */
internal fun verifyCms(
    der: ByteArray,
    payload: ByteArray,
    anchors: Anchors,
    time: Long?,
    now: () -> SignatureStatus,
): Verification {
    // 1. CORRUPT: size, decoding, number of certificates
    if (der.size > MAX_CMS_BYTES) throw fail(Code.CORRUPT, "the CMS signature is longer than $MAX_CMS_BYTES bytes")
    val sd = decodeContentInfo(der, false) ?: throw fail(Code.CORRUPT, "the CMS signature does not decode")
    if (sd.nCerts > MAX_CMS_CERTS || sd.tokens.any { it.nCerts > MAX_CMS_CERTS }) {
        throw fail(Code.CORRUPT, "the CMS signature has more than $MAX_CMS_CERTS certificates")
    }
    // 2. UNSUPPORTED_VERSION: the profile
    val p =
        checkProfile(sd, false)
            ?: throw fail(Code.UNSUPPORTED_VERSION, "the CMS signature is outside the profile this library supports")
    var res = Verification(SignatureStatus.INVALID, anchors.certificate(p.leaf), signingTime = p.signingTime)
    // 3. invalid: the cryptography, then the payload against the container
    if (!p.verifies(payload) || !p.essCertHash.contentEquals(p.essHash.digest(p.leaf.raw))) return res
    val t = p.token
    val tokenData = p.tokenData
    if (t != null && tokenData != null) {
        val tst = tokenData.tst!!
        res = res.copy(timestamp = tst.genTime)
        if (!t.verifies(tokenData.eContent ?: ByteArray(0)) ||
            !tst.imprint.contentEquals(t.imprintHash!!.digest(p.si.signature))
        ) {
            return res
        }
    }
    val status = now()
    if (status == SignatureStatus.INVALID) return res
    // 4. untrusted: the signer's path, then the TSA's
    res = res.copy(status = SignatureStatus.UNTRUSTED)
    val (path, ok) = buildPath(anchors.parsed, p.certs, p.leaf)
    res = res.copy(chain = path.map { anchors.certificate(it) })
    if (!ok || !pathAllowed(path, false)) return res
    res = res.copy(validatedAt = time)
    if (t != null && tokenData != null) {
        val (tsaPath, tsaOk) = buildPath(anchors.parsed, t.certs, t.leaf)
        res = res.copy(tsaChain = tsaPath.map { anchors.certificate(it) })
        if (!tsaOk || !pathAllowed(tsaPath, true)) return res
        // 5. not_yet_valid or expired: the TSA's path at the caller's time, then the signer's at genTime
        pathTimeStatus(tsaPath, time ?: 0)?.let { return res.copy(status = it) }
        res = res.copy(validatedAt = tokenData.tst!!.genTime)
    }
    return res.copy(status = pathTimeStatus(path, res.validatedAt ?: 0) ?: status)
}
