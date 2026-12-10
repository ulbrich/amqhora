package io.github.ulbrich.amqhora

import org.bouncycastle.asn1.nist.NISTNamedCurves
import org.bouncycastle.asn1.x9.X9ECParameters
import java.math.BigInteger

// X.509 certificates for CMS signatures, read by the library's own certificate profile (README 2.10), not by an X.509
// library: a certificate either does not decode (the signature is CORRUPT), or decodes and is in the profile or not
// (UNSUPPORTED_VERSION). Only what the path rules need is kept; the values of extensions other than key usage, basic
// constraints and extended key usage are never read. Object identifiers are kept and compared as their DER content.

/** A public key in the profile: RSA of 2,048 to 8,192 bits, or ECDSA on P-256 or P-384. */
internal sealed class PublicKey {
    class Rsa(val n: BigInteger, val e: Long) : PublicKey()

    class Ec(val curve: String, val params: X9ECParameters, val x: BigInteger, val y: BigInteger) : PublicKey()
}

/** A certificate's signature algorithm in the profile. */
internal enum class CertSignature(val ecdsa: Boolean, val pss: Boolean, val hash: CmsHash) {
    ECDSA_SHA256(true, false, CmsHash.SHA256),
    ECDSA_SHA384(true, false, CmsHash.SHA384),
    ECDSA_SHA512(true, false, CmsHash.SHA512),
    RSA_SHA256(false, false, CmsHash.SHA256),
    RSA_SHA384(false, false, CmsHash.SHA384),
    RSA_SHA512(false, false, CmsHash.SHA512),
    PSS_SHA256(false, true, CmsHash.SHA256),
    PSS_SHA384(false, true, CmsHash.SHA384),
    PSS_SHA512(false, true, CmsHash.SHA512),
}

/** One extension: its OID (DER content), whether it is critical, its value. */
internal class Extension(val id: ByteArray, val critical: Boolean, val value: ByteArray)

/**
 * A certificate that decodes. If it is outside the profile ([inProfile] `false`), only [raw], the names and, if it is
 * in the profile, [publicKey] are meaningful: an anchor needs no more.
 */
internal class Cert(
    val raw: ByteArray,
    val rawTbs: ByteArray,
    val serial: BigInteger,
    /** `null` for an algorithm outside the profile. */
    val signatureAlgorithm: CertSignature?,
    val rawIssuer: ByteArray,
    val rawSubject: ByteArray,
    val notBefore: Long,
    val notAfter: Long,
    /** `null` for a key outside the profile. */
    val publicKey: PublicKey?,
    val extensions: List<Extension>,
    val keyUsage: Int,
    val basicConstraintsValid: Boolean,
    val isCA: Boolean,
    /** -1 without a path length constraint. */
    val maxPathLen: Long,
    val extKeyUsage: List<ByteArray>,
    val signature: ByteArray,
    val inProfile: Boolean,
) {
    fun hasExtension(id: ByteArray): Boolean = extensions.any { it.id.contentEquals(id) }

    fun sameAs(other: Cert): Boolean = raw.contentEquals(other.raw)
}

/** The DER content of an OID, without tag and length. */
internal fun Oid.content(): ByteArray = der().let { it.copyOfRange(2, it.size) }

internal val OID_RSA = Oid(1, 2, 840, 113549, 1, 1, 1)
internal val OID_RSA_PSS = Oid(1, 2, 840, 113549, 1, 1, 10)
internal val OID_MGF1 = Oid(1, 2, 840, 113549, 1, 1, 8)
internal val EXT_KEY_USAGE = Oid(2, 5, 29, 15).content()
internal val EXT_SAN = Oid(2, 5, 29, 17).content()
internal val EXT_BASIC_CONSTRAINTS = Oid(2, 5, 29, 19).content()
internal val EXT_POLICIES = Oid(2, 5, 29, 32).content()
internal val EXT_EXT_KEY_USAGE = Oid(2, 5, 29, 37).content()
internal val OID_TIME_STAMPING = Oid(1, 3, 6, 1, 5, 5, 7, 3, 8).content()

private val RSA_CONTENT = OID_RSA.content()
private val RSA_PSS_CONTENT = OID_RSA_PSS.content()
private val EC_CONTENT = Oid(1, 2, 840, 10045, 2, 1).content()
private val CURVES =
    listOf(
        Oid(1, 2, 840, 10045, 3, 1, 7).der() to "P-256",
        Oid(1, 3, 132, 0, 34).der() to "P-384",
    )
private val SIGNATURES =
    listOf(
        Oid(1, 2, 840, 10045, 4, 3, 2).content() to CertSignature.ECDSA_SHA256,
        Oid(1, 2, 840, 10045, 4, 3, 3).content() to CertSignature.ECDSA_SHA384,
        Oid(1, 2, 840, 10045, 4, 3, 4).content() to CertSignature.ECDSA_SHA512,
        Oid(1, 2, 840, 113549, 1, 1, 11).content() to CertSignature.RSA_SHA256,
        Oid(1, 2, 840, 113549, 1, 1, 12).content() to CertSignature.RSA_SHA384,
        Oid(1, 2, 840, 113549, 1, 1, 13).content() to CertSignature.RSA_SHA512,
    )
private const val MAX_SERIAL_OCTETS = 20
private const val MIN_RSA_BITS = 2048
private const val MAX_RSA_BITS = 8192

/** Parses a certificate by the certificate profile; `null` if it does not decode (outside the profile is a flag). */
internal fun parseCertificate(der: ByteArray): Cert? = try {
    decodeCertificate(der)
} catch (_: Malformed) {
    null
}

/** An OBJECT IDENTIFIER's content: at least one octet, the last below 0x80, no subidentifier starting with 0x80. */
private fun readOidContent(der: Der): ByteArray {
    val b = der.read(Der.TAG_OID).orBad().bytes()
    need(validOid(b))
    return b
}

private fun validOid(b: ByteArray): Boolean {
    if (b.isEmpty() || b[b.size - 1].toInt() and 0x80 != 0) return false
    var start = true
    for (x in b) {
        if (start && x.toInt() and 0xff == 0x80) return false
        start = x.toInt() and 0x80 == 0
    }
    return true
}

/** An AlgorithmIdentifier: the whole element, the OID's content and the parameters' element (`null` if absent). */
private class AlgId(val element: ByteArray, val oid: ByteArray, val params: ByteArray?)

private fun readAlgId(der: Der): AlgId {
    val element = der.readElement(Der.TAG_SEQUENCE).orBad()
    val bytes = element.bytes()
    val seq = element.read(Der.TAG_SEQUENCE).orBad()
    val oid = readOidContent(seq)
    val params = if (seq.isEmpty) null else seq.readAnyElement().orBad().bytes()
    need(seq.isEmpty)
    return AlgId(bytes, oid, params)
}

/** A Name: a SEQUENCE OF SET OF SEQUENCE of an OID and one element, never interpreted. Returns its element. */
private fun readName(der: Der): ByteArray {
    val element = der.readElement(Der.TAG_SEQUENCE).orBad()
    val bytes = element.bytes()
    val seq = element.read(Der.TAG_SEQUENCE).orBad()
    while (!seq.isEmpty) {
        val set = seq.read(Der.TAG_SET).orBad()
        while (!set.isEmpty) {
            val atv = set.read(Der.TAG_SEQUENCE).orBad()
            readOidContent(atv)
            atv.readAnyElement().orBad()
            need(atv.isEmpty)
        }
    }
    return bytes
}

/** Days from 1970-01-01 to a date of the proleptic Gregorian calendar. */
private fun daysFromCivil(year: Int, month: Int, day: Int): Long {
    val y = (if (month <= 2) year - 1 else year).toLong()
    val era = Math.floorDiv(y, 400L)
    val yoe = y - era * 400
    val mp = (month + 9) % 12
    val doy = (153 * mp + 2) / 5 + day - 1
    val doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

private fun daysIn(month: Int, year: Int): Int = when (month) {
    2 -> if (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) 29 else 28
    4, 6, 9, 11 -> 30
    else -> 31
}

/** A `UTCTime` `YYMMDDHHMMSSZ` or a `GeneralizedTime` `YYYYMMDDHHMMSSZ`, in Unix milliseconds. */
private fun readTime(der: Der): Long {
    val utc = der.peek(Der.TAG_UTC_TIME)
    val s = der.read(if (utc) Der.TAG_UTC_TIME else Der.TAG_GENERALIZED_TIME).orBad().bytes()
    val n = if (utc) 13 else 15
    need(s.size == n && s[n - 1] == 'Z'.code.toByte())
    for (i in 0 until n - 1) need(s[i] in '0'.code.toByte()..'9'.code.toByte())

    fun num(from: Int, len: Int): Int {
        var v = 0
        for (i in from until from + len) v = v * 10 + (s[i] - '0'.code.toByte())
        return v
    }
    val yearDigits = if (utc) 2 else 4
    var year = num(0, yearDigits)
    if (utc) year += if (year < 50) 2000 else 1900
    val p = yearDigits
    val month = num(p, 2)
    val day = num(p + 2, 2)
    val hour = num(p + 4, 2)
    val minute = num(p + 6, 2)
    val second = num(p + 8, 2)
    need(month in 1..12 && day in 1..daysIn(month, year) && hour <= 23 && minute <= 59 && second <= 59)
    return ((daysFromCivil(year, month, day) * 24 + hour) * 60 + minute) * 60 * 1000 + second * 1000L
}

/** The signature algorithm, if in the profile. */
private fun certSignatureOf(a: AlgId): CertSignature? {
    if (a.oid.contentEquals(RSA_PSS_CONTENT)) {
        return when (pssHash(a.params ?: return null)) {
            CmsHash.SHA256 -> CertSignature.PSS_SHA256
            CmsHash.SHA384 -> CertSignature.PSS_SHA384
            CmsHash.SHA512 -> CertSignature.PSS_SHA512
            null -> null
        }
    }
    val alg = SIGNATURES.firstOrNull { it.first.contentEquals(a.oid) }?.second ?: return null
    val ok = if (alg.ecdsa) a.params == null else a.params == null || a.params.contentEquals(DER_NULL)
    return if (ok) alg else null
}

/** The key, if in the profile. */
private fun profileKey(a: AlgId, key: BitString): PublicKey? {
    if (key.bitLength % 8 != 0) return null
    val data = key.bytes
    return try {
        when {
            a.oid.contentEquals(RSA_CONTENT) -> {
                need(a.params != null && a.params.contentEquals(DER_NULL))
                val outer = Der(data)
                val seq = outer.read(Der.TAG_SEQUENCE).orBad()
                need(outer.isEmpty)
                val n = seq.readBigInteger().orBad()
                val e = seq.readBigInteger().orBad()
                need(seq.isEmpty)
                need(n.signum() > 0 && n.testBit(0) && n.bitLength() in MIN_RSA_BITS..MAX_RSA_BITS)
                need(e.testBit(0) && e >= BigInteger.valueOf(3) && e <= BigInteger.valueOf(Int.MAX_VALUE.toLong()))
                PublicKey.Rsa(n, e.toLong())
            }
            a.oid.contentEquals(EC_CONTENT) -> {
                val params = a.params.orBad()
                val name = CURVES.firstOrNull { it.first.contentEquals(params) }?.second.orBad()
                val curve = NISTNamedCurves.getByName(name)
                val size = (curve.curve.fieldSize + 7) / 8
                need(data.size == 1 + 2 * size && data[0].toInt() == 4)
                val x = BigInteger(1, data.copyOfRange(1, 1 + size))
                val y = BigInteger(1, data.copyOfRange(1 + size, data.size))
                val p = curve.curve.field.characteristic
                need(x < p && y < p)
                val point =
                    try {
                        curve.curve.validatePoint(x, y)
                    } catch (_: IllegalArgumentException) {
                        throw Malformed()
                    }
                need(point.isValid && !point.isInfinity)
                PublicKey.Ec(name, curve, x, y)
            }
            else -> null
        }
    } catch (_: Malformed) {
        null
    }
}

/** What the extensions in the profile say; `ok` is `false` if one is outside it. */
private class Extensions {
    var ok = true
    var keyUsage = 0
    var basicConstraintsValid = false
    var isCA = false
    var maxPathLen = -1L
    var extKeyUsage: List<ByteArray> = emptyList()
}

private fun readExtensions(list: List<Extension>): Extensions {
    val out = Extensions()
    for ((i, e) in list.withIndex()) {
        if (list.subList(0, i).any { it.id.contentEquals(e.id) }) out.ok = false
    }
    for (e in list) {
        val v = Der(e.value)
        try {
            when {
                e.id.contentEquals(EXT_KEY_USAGE) -> {
                    val bits = v.readBitString().orBad()
                    var usage = 0
                    for (i in 0 until 9) if (bits.at(i) != 0) usage = usage or (1 shl i)
                    out.keyUsage = usage
                }
                e.id.contentEquals(EXT_BASIC_CONSTRAINTS) -> {
                    val seq = v.read(Der.TAG_SEQUENCE).orBad()
                    if (seq.peek(Der.TAG_BOOLEAN)) out.isCA = seq.readBoolean().orBad()
                    if (seq.peek(Der.TAG_INTEGER)) {
                        val n = seq.readBigInteger().orBad()
                        need(n.signum() >= 0 && n.bitLength() <= 31)
                        out.maxPathLen = n.toLong()
                    }
                    need(seq.isEmpty)
                    out.basicConstraintsValid = true
                }
                e.id.contentEquals(EXT_EXT_KEY_USAGE) -> {
                    val seq = v.read(Der.TAG_SEQUENCE).orBad()
                    need(!seq.isEmpty)
                    val found = ArrayList<ByteArray>()
                    while (!seq.isEmpty) found.add(readOidContent(seq))
                    out.extKeyUsage = found
                }
                else -> continue // not read
            }
            need(v.isEmpty)
        } catch (_: Malformed) {
            out.ok = false
        }
    }
    return out
}

private fun decodeCertificate(der: ByteArray): Cert {
    val all = Der(der)
    val element = all.readElement(Der.TAG_SEQUENCE).orBad()
    need(all.isEmpty)
    val raw = element.bytes()
    val cert = element.read(Der.TAG_SEQUENCE).orBad()
    val tbsElement = cert.readElement(Der.TAG_SEQUENCE).orBad()
    val rawTbs = tbsElement.bytes()
    val outerAlg = readAlgId(cert)
    val signatureValue = cert.readBitString().orBad()
    need(cert.isEmpty)

    val tbs = tbsElement.read(Der.TAG_SEQUENCE).orBad()
    var version: BigInteger? = null
    if (tbs.peek(Der.context(0))) {
        val v = tbs.read(Der.context(0)).orBad()
        version = v.readBigInteger().orBad()
        need(v.isEmpty)
    }
    val serial = tbs.readBigInteger().orBad()
    val sigAlg = readAlgId(tbs)
    val rawIssuer = readName(tbs)
    val validity = tbs.read(Der.TAG_SEQUENCE).orBad()
    val notBefore = readTime(validity)
    val notAfter = readTime(validity)
    need(validity.isEmpty)
    val rawSubject = readName(tbs)
    val spki = tbs.read(Der.TAG_SEQUENCE).orBad()
    val keyAlg = readAlgId(spki)
    val keyBits = spki.readBitString().orBad()
    need(spki.isEmpty)
    var uniqueIds = false
    if (tbs.peek(Der.contextPrimitive(1))) {
        tbs.read(Der.contextPrimitive(1)).orBad()
        uniqueIds = true
    }
    if (tbs.peek(Der.contextPrimitive(2))) {
        tbs.read(Der.contextPrimitive(2)).orBad()
        uniqueIds = true
    }
    val extensions = ArrayList<Extension>()
    if (tbs.peek(Der.context(3))) {
        val wrapper = tbs.read(Der.context(3)).orBad()
        val list = wrapper.read(Der.TAG_SEQUENCE).orBad()
        need(wrapper.isEmpty && !list.isEmpty)
        while (!list.isEmpty) {
            val ext = list.read(Der.TAG_SEQUENCE).orBad()
            val id = readOidContent(ext)
            val critical = if (ext.peek(Der.TAG_BOOLEAN)) ext.readBoolean().orBad() else false
            val value = ext.read(Der.TAG_OCTET_STRING).orBad().bytes()
            need(ext.isEmpty)
            extensions.add(Extension(id, critical, value))
        }
    }
    need(tbs.isEmpty)

    // the profile
    val signatureAlgorithm = certSignatureOf(sigAlg)
    val publicKey = profileKey(keyAlg, keyBits)
    val e = readExtensions(extensions)
    val inProfile =
        version == BigInteger.TWO &&
            serial.signum() > 0 && serial.toByteArray().size <= MAX_SERIAL_OCTETS &&
            signatureAlgorithm != null && outerAlg.element.contentEquals(sigAlg.element) &&
            signatureValue.bitLength % 8 == 0 &&
            publicKey != null && !uniqueIds && e.ok
    return Cert(
        raw,
        rawTbs,
        serial,
        signatureAlgorithm,
        rawIssuer,
        rawSubject,
        notBefore,
        notAfter,
        publicKey,
        extensions,
        e.keyUsage,
        e.basicConstraintsValid,
        e.isCA,
        e.maxPathLen,
        e.extKeyUsage,
        signatureValue.bytes,
        inProfile,
    )
}
