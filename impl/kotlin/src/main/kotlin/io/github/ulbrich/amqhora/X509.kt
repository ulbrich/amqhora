package io.github.ulbrich.amqhora

import org.bouncycastle.asn1.nist.NISTNamedCurves
import org.bouncycastle.asn1.x9.X9ECParameters
import java.math.BigInteger

// X.509 certificates for CMS signatures (README 2.10), parsed as Go's crypto/x509.ParseCertificate parses them, check
// for check, since Go is the reference for which certificates decode. Only what the path rules need is kept.

/** A public key of a certificate; [Other] for one the profile does not use (Ed25519, DSA, ML-DSA). */
internal sealed class PublicKey {
    class Rsa(val n: BigInteger, val e: Long) : PublicKey()

    class Ec(val curve: String, val params: X9ECParameters, val x: BigInteger, val y: BigInteger) : PublicKey()

    object Other : PublicKey()
}

/** A certificate's signature algorithm, as Go's `x509.SignatureAlgorithm` names those the profile accepts. */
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

/** One extension: its OID, whether it is critical, its value. */
internal class Extension(val id: Oid, val critical: Boolean, val value: ByteArray)

/** A parsed certificate: what Go's `x509.Certificate` has and the path rules use. */
internal class Cert(
    val raw: ByteArray,
    val rawTbs: ByteArray,
    val serial: BigInteger,
    /** `null` for an algorithm outside [CertSignature] (Go's other or unknown algorithms). */
    val signatureAlgorithm: CertSignature?,
    val rawIssuer: ByteArray,
    val rawSubject: ByteArray,
    val notBefore: Long,
    val notAfter: Long,
    /** `null` for an unknown public key algorithm. */
    val publicKey: PublicKey?,
    val extensions: List<Extension>,
    val keyUsage: Int,
    val basicConstraintsValid: Boolean,
    val isCA: Boolean,
    /** -1 without a path length constraint. */
    val maxPathLen: Long,
    val extKeyUsage: List<Oid>,
    val signature: ByteArray,
) {
    fun hasExtension(id: Oid): Boolean = extensions.any { it.id == id }

    fun sameAs(other: Cert): Boolean = raw.contentEquals(other.raw)
}

internal val OID_RSA = Oid(1, 2, 840, 113549, 1, 1, 1)
internal val OID_RSA_PSS = Oid(1, 2, 840, 113549, 1, 1, 10)
internal val OID_MGF1 = Oid(1, 2, 840, 113549, 1, 1, 8)
private val OID_DSA = Oid(1, 2, 840, 10040, 4, 1)
private val OID_EC = Oid(1, 2, 840, 10045, 2, 1)
private val OID_ED25519 = Oid(1, 3, 101, 112)
private val OID_MLDSA44 = Oid(2, 16, 840, 1, 101, 3, 4, 3, 17)
private val OID_MLDSA65 = Oid(2, 16, 840, 1, 101, 3, 4, 3, 18)
private val OID_MLDSA87 = Oid(2, 16, 840, 1, 101, 3, 4, 3, 19)
private val OID_AIA = Oid(1, 3, 6, 1, 5, 5, 7, 1, 1)
internal val OID_TIME_STAMPING = Oid(1, 3, 6, 1, 5, 5, 7, 3, 8)

private val CURVES =
    mapOf(
        Oid(1, 3, 132, 0, 33) to "P-224",
        Oid(1, 2, 840, 10045, 3, 1, 7) to "P-256",
        Oid(1, 3, 132, 0, 34) to "P-384",
        Oid(1, 3, 132, 0, 35) to "P-521",
    )

/** The algorithm a signature AlgorithmIdentifier names, as Go's `getSignatureAlgorithmFromAI`, if in the profile. */
private fun certSignatureOf(oid: Oid, params: ByteArray): CertSignature? {
    if (oid != OID_RSA_PSS) {
        return when (oid) {
            Oid(1, 2, 840, 10045, 4, 3, 2) -> CertSignature.ECDSA_SHA256
            Oid(1, 2, 840, 10045, 4, 3, 3) -> CertSignature.ECDSA_SHA384
            Oid(1, 2, 840, 10045, 4, 3, 4) -> CertSignature.ECDSA_SHA512
            Oid(1, 2, 840, 113549, 1, 1, 11) -> CertSignature.RSA_SHA256
            Oid(1, 2, 840, 113549, 1, 1, 12) -> CertSignature.RSA_SHA384
            Oid(1, 2, 840, 113549, 1, 1, 13) -> CertSignature.RSA_SHA512
            else -> null
        }
    }
    val p = goPssParams(params) ?: return null
    val nullOrEmpty = { b: ByteArray -> b.isEmpty() || b.contentEquals(DER_NULL) }
    if (!nullOrEmpty(p.hashParams) || p.mgf != OID_MGF1 || p.mgfHash != p.hash || !nullOrEmpty(p.mgfHashParams) ||
        p.trailer != 1L
    ) {
        return null
    }
    return when {
        p.hash == CmsHash.SHA256.oid && p.saltLength == 32L -> CertSignature.PSS_SHA256
        p.hash == CmsHash.SHA384.oid && p.saltLength == 48L -> CertSignature.PSS_SHA384
        p.hash == CmsHash.SHA512.oid && p.saltLength == 64L -> CertSignature.PSS_SHA512
        else -> null
    }
}

/** An AlgorithmIdentifier as Go's x509 `parseAI` reads it: the OID and the parameters' TLV (empty if absent). */
private fun parseAI(der: Der): Pair<Oid, ByteArray> {
    val oid = der.readOid().orBad()
    if (der.isEmpty) return oid to ByteArray(0)
    val params = der.readAnyElement().orBad()
    return oid to params.bytes()
}

private fun isPrintable(b: Int): Boolean = b in 'a'.code..'z'.code || b in 'A'.code..'Z'.code ||
    b in '0'.code..'9'.code || b in '\''.code..')'.code || b in '+'.code..'/'.code ||
    b == ' '.code || b == ':'.code || b == '='.code || b == '?'.code || b == '*'.code || b == '&'.code

/** Whether [b] is valid UTF-8 as Go's `utf8.Valid` sees it. */
internal fun validUtf8(b: ByteArray): Boolean {
    var i = 0
    while (i < b.size) {
        val c = b[i].toInt() and 0xff
        val (n, min) =
            when {
                c < 0x80 -> {
                    i++
                    continue
                }
                c in 0xc2..0xdf -> 1 to 0x80
                c in 0xe0..0xef -> 2 to 0x800
                c in 0xf0..0xf4 -> 3 to 0x10000
                else -> return false
            }
        if (i + n >= b.size) return false
        var cp = c and (0x3f shr n)
        for (k in 1..n) {
            val d = b[i + k].toInt() and 0xff
            if (d and 0xc0 != 0x80) return false
            cp = (cp shl 6) or (d and 0x3f)
        }
        if (cp < min || cp > 0x10ffff || cp in 0xd800..0xdfff) return false
        i += n + 1
    }
    return true
}

private fun ia5(b: ByteArray): Boolean = b.all { it >= 0 }

/** An attribute value of a name, as Go's `readASN1Any` checks it. */
private fun checkAttributeValue(der: Der) {
    val full = der.readAnyElement().orBad()
    val tag = der.tag
    when (tag) {
        Der.TAG_T61_STRING -> full.read(tag).orBad()
        Der.TAG_PRINTABLE_STRING -> need(full.read(tag).orBad().bytes().all { isPrintable(it.toInt() and 0xff) })
        Der.TAG_UTF8_STRING -> need(validUtf8(full.read(tag).orBad().bytes()))
        Der.TAG_BMP_STRING -> {
            var v = full.read(tag).orBad().bytes()
            need(v.size % 2 == 0)
            if (v.size >= 2 && v[v.size - 1].toInt() == 0 && v[v.size - 2].toInt() == 0) v = v.copyOf(v.size - 2)
            for (i in v.indices step 2) {
                val point = ((v[i].toInt() and 0xff) shl 8) or (v[i + 1].toInt() and 0xff)
                need(!(point == 0xfffe || point == 0xffff || point in 0xfdd0..0xfdef || point in 0xd800..0xdfff))
            }
        }
        Der.TAG_IA5_STRING -> need(ia5(full.read(tag).orBad().bytes()))
        Der.TAG_NUMERIC_STRING -> need(
            full.read(tag).orBad().bytes().all {
                it.toInt() == ' '.code ||
                    it.toInt() in 0x30..0x39
            },
        )
        Der.TAG_INTEGER -> full.readInt64().orBad()
        Der.TAG_BIT_STRING -> full.readBitString().orBad()
        Der.TAG_OCTET_STRING -> full.read(tag).orBad()
        Der.TAG_OID -> full.readOid().orBad()
        Der.TAG_UTC_TIME, Der.TAG_GENERALIZED_TIME -> readTime(full)
        Der.TAG_BOOLEAN -> full.readBoolean().orBad()
        else -> {} // NULL and every other type: no check
    }
}

/** A Name as Go's `parseName` checks it. */
private fun checkName(raw: Der) {
    val seq = raw.read(Der.TAG_SEQUENCE).orBad()
    while (!seq.isEmpty) {
        val set = seq.read(Der.TAG_SET).orBad()
        while (!set.isEmpty) {
            val atav = set.read(Der.TAG_SEQUENCE).orBad()
            atav.readOid().orBad()
            checkAttributeValue(atav)
        }
    }
}

/** `UTCTime` or `GeneralizedTime`, as Go's `readASN1Time`. */
private fun readTime(der: Der): Long = when {
    der.peek(Der.TAG_UTC_TIME) -> der.readUtcTime().orBad()
    der.peek(Der.TAG_GENERALIZED_TIME) -> der.readGeneralizedTime().orBad()
    else -> throw Malformed()
}

/** A public key as Go's `parsePublicKey` reads it, for the algorithms Go knows; `null` for the others. */
private fun parsePublicKey(oid: Oid, params: ByteArray, key: BitString): PublicKey? {
    val data = key.rightAlign()
    return when (oid) {
        OID_RSA -> {
            need(params.contentEquals(DER_NULL))
            val der = Der(data).read(Der.TAG_SEQUENCE).orBad()
            val n = der.readBigInteger().orBad()
            val e = der.readInt64().orBad()
            need(n.signum() > 0 && e > 0)
            PublicKey.Rsa(n, e)
        }
        OID_EC -> {
            val curveOid = Der(params).readOid().orBad()
            val name = CURVES[curveOid].orBad()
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
        OID_ED25519 -> {
            need(params.isEmpty() && data.size == 32)
            PublicKey.Other
        }
        OID_MLDSA44, OID_MLDSA65, OID_MLDSA87 -> {
            need(params.isEmpty())
            val size =
                when (oid) {
                    OID_MLDSA44 -> 1312
                    OID_MLDSA65 -> 1952
                    else -> 2592
                }
            need(data.size == size)
            PublicKey.Other
        }
        OID_DSA -> {
            val y = Der(data).readBigInteger().orBad()
            val p = Der(params).read(Der.TAG_SEQUENCE).orBad()
            val pp = p.readBigInteger().orBad()
            val q = p.readBigInteger().orBad()
            val g = p.readBigInteger().orBad()
            need(y.signum() > 0 && pp.signum() > 0 && q.signum() > 0 && g.signum() > 0)
            PublicKey.Other
        }
        else -> null
    }
}

/** Parses a certificate as Go's `x509.ParseCertificate`; `null` where Go fails. */
internal fun parseCertificate(der: ByteArray): Cert? = try {
    parseCertificateOrThrow(der)
} catch (_: Malformed) {
    null
}

private class Extensions {
    var keyUsage = 0
    var basicConstraintsValid = false
    var isCA = false
    var maxPathLen = -1L
    var extKeyUsage: List<Oid> = emptyList()
}

private fun parseCertificateOrThrow(der: ByteArray): Cert {
    val all = Der(der)
    val rawElement = all.readElement(Der.TAG_SEQUENCE).orBad()
    need(all.isEmpty) // trailing data
    val raw = rawElement.bytes()
    val input = Der(raw).read(Der.TAG_SEQUENCE).orBad()
    val tbsElement = input.readElement(Der.TAG_SEQUENCE).orBad()
    val rawTbs = tbsElement.bytes()
    val tbs = Der(rawTbs).read(Der.TAG_SEQUENCE).orBad()

    var version = 0L
    if (tbs.peek(Der.context(0))) {
        val v = tbs.read(Der.context(0)).orBad()
        version = v.readInt64().orBad()
        need(v.isEmpty)
    }
    need(version >= 0)
    version++
    need(version <= 3)

    val serial = tbs.readBigInteger().orBad()
    need(serial.signum() >= 0)

    val sigAI = tbs.readElement(Der.TAG_SEQUENCE).orBad().read(Der.TAG_SEQUENCE).orBad()
    val outerSigAI = input.read(Der.TAG_SEQUENCE).orBad()
    need(outerSigAI.bytes().contentEquals(sigAI.bytes()))
    val (sigOid, sigParams) = parseAI(sigAI)
    val signatureAlgorithm = certSignatureOf(sigOid, sigParams)

    val issuer = tbs.readElement(Der.TAG_SEQUENCE).orBad()
    val rawIssuer = issuer.bytes()
    checkName(issuer)

    val validity = tbs.read(Der.TAG_SEQUENCE).orBad()
    val notBefore = readTime(validity)
    val notAfter = readTime(validity)

    val subject = tbs.readElement(Der.TAG_SEQUENCE).orBad()
    val rawSubject = subject.bytes()
    checkName(subject)

    val spki = tbs.readElement(Der.TAG_SEQUENCE).orBad().read(Der.TAG_SEQUENCE).orBad()
    val (pkOid, pkParams) = parseAI(spki.read(Der.TAG_SEQUENCE).orBad())
    val spk = spki.readBitString().orBad()
    val publicKey = parsePublicKey(pkOid, pkParams, spk)

    val extensions = ArrayList<Extension>()
    val e = Extensions()
    if (version > 1) {
        need(tbs.skipOptional(Der.contextPrimitive(1)))
        need(tbs.skipOptional(Der.contextPrimitive(2)))
        if (version == 3L && tbs.peek(Der.context(3))) {
            val list = tbs.read(Der.context(3)).orBad().read(Der.TAG_SEQUENCE).orBad()
            while (!list.isEmpty) {
                val ext = list.read(Der.TAG_SEQUENCE).orBad()
                val id = ext.readOid().orBad()
                var critical = false
                if (ext.peek(Der.TAG_BOOLEAN)) critical = ext.readBoolean().orBad()
                val value = ext.read(Der.TAG_OCTET_STRING).orBad().bytes()
                need(extensions.none { it.id == id })
                extensions.add(Extension(id, critical, value))
            }
            processExtensions(extensions, e)
        }
    }

    val signature = input.readBitString().orBad().rightAlign()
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
        signature,
    )
}

/** Go's `processExtensions`: the known extensions must parse. */
private fun processExtensions(extensions: List<Extension>, out: Extensions) {
    for (e in extensions) {
        val p = e.id.parts
        if (p.size == 4 && p[0] == 2 && p[1] == 5 && p[2] == 29) {
            val v = Der(e.value)
            when (p[3]) {
                15 -> {
                    val bits = v.readBitString().orBad()
                    var usage = 0
                    for (i in 0 until 9) if (bits.at(i) != 0) usage = usage or (1 shl i)
                    out.keyUsage = usage
                }
                19 -> {
                    val seq = v.read(Der.TAG_SEQUENCE).orBad()
                    var isCA = false
                    if (seq.peek(Der.TAG_BOOLEAN)) isCA = seq.readBoolean().orBad()
                    var maxPathLen = -1L
                    if (seq.peek(Der.TAG_INTEGER)) maxPathLen = seq.readUint63().orBad()
                    out.isCA = isCA
                    out.maxPathLen = maxPathLen
                    out.basicConstraintsValid = true
                }
                17 -> parseSans(v)
                30 -> parseNameConstraints(v)
                31 -> {
                    val list = v.read(Der.TAG_SEQUENCE).orBad()
                    while (!list.isEmpty) {
                        val dp = list.read(Der.TAG_SEQUENCE).orBad()
                        if (!dp.peek(0xa0)) continue
                        val name = dp.read(0xa0).orBad().read(0xa0).orBad()
                        while (!name.isEmpty) {
                            if (!name.peek(0x86)) break
                            name.read(0x86).orBad()
                        }
                    }
                }
                35 -> {
                    need(!e.critical)
                    val akid = v.read(Der.TAG_SEQUENCE).orBad()
                    if (akid.peek(0x80)) akid.read(0x80).orBad()
                }
                36 -> {
                    val seq = v.read(Der.TAG_SEQUENCE).orBad()
                    if (seq.peek(0x80)) seq.readInt64(0x80).orBad()
                    if (seq.peek(0x81)) seq.readInt64(0x81).orBad()
                }
                37 -> {
                    val seq = v.read(Der.TAG_SEQUENCE).orBad()
                    val found = ArrayList<Oid>()
                    while (!seq.isEmpty) found.add(seq.readOid().orBad())
                    out.extKeyUsage = found
                }
                14 -> {
                    need(!e.critical)
                    v.read(Der.TAG_OCTET_STRING).orBad()
                }
                32 -> {
                    val seq = v.read(Der.TAG_SEQUENCE).orBad()
                    val seen = HashSet<String>()
                    while (!seq.isEmpty) {
                        val cp = seq.read(Der.TAG_SEQUENCE).orBad()
                        val oid = cp.read(Der.TAG_OID).orBad().bytes()
                        need(seen.add(oid.toHex()))
                        need(oid.isNotEmpty() && oid[oid.size - 1].toInt() and 0x80 == 0)
                        var start = 0
                        for ((i, b) in oid.withIndex()) {
                            need(!(i == start && b.toInt() and 0xff == 0x80))
                            if (b.toInt() and 0x80 == 0) start = i + 1
                        }
                    }
                }
                33 -> {
                    val seq = v.read(Der.TAG_SEQUENCE).orBad()
                    while (!seq.isEmpty) {
                        val s = seq.read(Der.TAG_SEQUENCE).orBad()
                        s.read(Der.TAG_OID).orBad()
                        s.read(Der.TAG_OID).orBad()
                    }
                }
                54 -> v.readInt64().orBad()
            }
        } else if (e.id == OID_AIA) {
            need(!e.critical)
            val seq = Der(e.value).read(Der.TAG_SEQUENCE).orBad()
            while (!seq.isEmpty) {
                val aia = seq.read(Der.TAG_SEQUENCE).orBad()
                aia.readOid().orBad()
                if (!aia.peek(0x86)) continue
                aia.read(0x86).orBad()
            }
        }
    }
}

private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

/** Subject alternative names as Go's `parseSANExtension` checks them. */
private fun parseSans(v: Der) {
    val seq = v.read(Der.TAG_SEQUENCE).orBad()
    while (!seq.isEmpty) {
        val data = seq.readAny().orBad().bytes()
        when (seq.tag xor 0x80) {
            1, 2 -> need(ia5(data))
            6 -> {
                need(ia5(data))
                val host = goUrlHost(String(data, Charsets.US_ASCII)).orBad()
                need(host.isEmpty() || domainNameValid(host, false))
            }
            7 -> {
                when (data.size) {
                    16 -> need(!isIPv4Mapped(data))
                    4 -> {}
                    else -> throw Malformed()
                }
            }
        }
    }
}

/** An IPv6 address that Go's `To4` turns into an IPv4 one: `::ffff:a.b.c.d`. */
private fun isIPv4Mapped(ip: ByteArray): Boolean =
    (0 until 10).all { ip[it].toInt() == 0 } && ip[10].toInt() and 0xff == 0xff && ip[11].toInt() and 0xff == 0xff

/** Name constraints as Go's `parseNameConstraintsExtension` checks them. */
private fun parseNameConstraints(outer: Der) {
    val top = outer.read(Der.TAG_SEQUENCE).orBad()
    need(outer.isEmpty)
    var permitted: Der? = null
    var excluded: Der? = null
    if (top.peek(0xa0)) permitted = top.read(0xa0).orBad()
    if (top.peek(0xa1)) excluded = top.read(0xa1).orBad()
    need(top.isEmpty)
    need(!(permitted == null && excluded == null))
    need(!((permitted?.size ?: 0) == 0 && (excluded?.size ?: 0) == 0))
    for (subtrees in listOfNotNull(permitted, excluded)) {
        while (!subtrees.isEmpty) {
            val seq = subtrees.read(Der.TAG_SEQUENCE).orBad()
            val value = seq.readAny().orBad().bytes()
            when (seq.tag) {
                0x82 -> {
                    need(ia5(value))
                    need(domainNameValid(String(value, Charsets.US_ASCII), true))
                }
                0x87 -> {
                    val (ip, mask) =
                        when (value.size) {
                            8 -> value.copyOfRange(0, 4) to value.copyOfRange(4, 8)
                            32 -> value.copyOfRange(0, 16) to value.copyOfRange(16, 32)
                            else -> throw Malformed()
                        }
                    need(validIPMask(mask))
                    need(!(ip.size == 16 && isIPv4Mapped(ip)))
                }
                0x81 -> {
                    need(ia5(value))
                    val s = String(value, Charsets.US_ASCII)
                    need(if ('@' in s) rfc2821Mailbox(s) else domainNameValid(s, true))
                }
                0x86 -> {
                    need(ia5(value))
                    val s = String(value, Charsets.US_ASCII)
                    need(goParseIP(s, allowZone = false) == null)
                    need(domainNameValid(s, true))
                }
            }
        }
    }
}

private fun validIPMask(mask: ByteArray): Boolean {
    var seenZero = false
    for (b in mask) {
        val v = b.toInt() and 0xff
        if (seenZero) {
            if (v != 0) return false
            continue
        }
        when (v) {
            0x00, 0x80, 0xc0, 0xe0, 0xf0, 0xf8, 0xfc, 0xfe -> seenZero = true
            0xff -> {}
            else -> return false
        }
    }
    return true
}

/** Go's x509 `domainNameValid`, of a string of bytes (here ASCII). */
private fun domainNameValid(input: String, constraint: Boolean): Boolean {
    if (input.isEmpty()) return true
    if (input.last() == '.') return false
    var s = input
    if (constraint && s[0] == '.') s = s.substring(1)
    var lastDot = -1
    for (i in 0..s.length) {
        if (i < s.length && (s[i].code < 33 || s[i].code > 126)) return false
        if (i == s.length || s[i] == '.') {
            var labelLen = i
            if (lastDot >= 0) labelLen -= lastDot + 1
            if (labelLen == 0) return false
            lastDot = i
        }
    }
    return true
}

/** Go's x509 `parseRFC2821Mailbox`: whether it parses. */
private fun rfc2821Mailbox(input: String): Boolean {
    if (input.isEmpty()) return false
    var s = input
    val local = StringBuilder()
    if (s[0] == '"') {
        s = s.substring(1)
        while (true) {
            if (s.isEmpty()) return false
            val c = s[0].code
            s = s.substring(1)
            when {
                c == '"'.code -> break
                c == '\\'.code -> {
                    if (s.isEmpty()) return false
                    val d = s[0].code
                    if (d == 11 || d == 12 || d in 1..9 || d in 14..127) {
                        local.append(s[0])
                        s = s.substring(1)
                    } else {
                        return false
                    }
                }
                c == 11 || c == 12 || c == 32 || c == 33 || c == 127 || c in 1..8 || c in 14..31 || c in 35..91 ||
                    c in 93..126 -> local.append(c.toChar())
                else -> return false
            }
        }
    } else {
        while (s.isNotEmpty()) {
            val c = s[0]
            if (c == '\\') {
                s = s.substring(1)
                if (s.isEmpty()) return false
                local.append(s[0])
                s = s.substring(1)
                continue
            }
            if (c in '0'..'9' || c in 'a'..'z' || c in 'A'..'Z' || c in "!#$%&'*+-/=?^_`{|}~.") {
                local.append(c)
                s = s.substring(1)
            } else {
                break
            }
        }
        if (local.isEmpty()) return false
        if (local.first() == '.' || local.last() == '.' || local.contains("..")) return false
    }
    if (s.isEmpty() || s[0] != '@') return false
    s = s.substring(1)
    if (!domainNameValid(s, false)) return false
    return '@' !in s
}

// ---------------------------------------------------------------------------------------------------------------
// Go's net/url.Parse and net/netip.ParseAddr, as far as x509 uses them for URIs in certificates; ASCII input

private fun isHex(c: Char): Boolean = c in '0'..'9' || c in 'a'..'f' || c in 'A'..'F'

private fun unhex(c: Char): Int = when (c) {
    in '0'..'9' -> c - '0'
    in 'a'..'f' -> c - 'a' + 10
    else -> c - 'A' + 10
}

private enum class UrlMode { PATH, HOST, ZONE, USER, FRAGMENT }

/** Go's url `shouldEscape` for [UrlMode.HOST] and [UrlMode.ZONE]. */
private fun hostShouldEscape(c: Int): Boolean {
    if (c in 'a'.code..'z'.code || c in 'A'.code..'Z'.code || c in '0'.code..'9'.code) return false
    if (c.toChar() in "!$&'()*+,;=:[]<>\"") return false
    if (c.toChar() in "-_.~") return false
    return true
}

/** Go's url `unescape`: the unescaped text, or `null` for a bad escape or (host, zone) a character not allowed. */
private fun goUnescape(s: String, mode: UrlMode): String? {
    var i = 0
    var n = 0
    while (i < s.length) {
        when (s[i]) {
            '%' -> {
                n++
                if (i + 2 >= s.length || !isHex(s[i + 1]) || !isHex(s[i + 2])) return null
                if (mode == UrlMode.HOST && unhex(s[i + 1]) < 8 && s.substring(i, i + 3) != "%25") return null
                if (mode == UrlMode.ZONE) {
                    val v = (unhex(s[i + 1]) shl 4) or unhex(s[i + 2])
                    if (s.substring(i, i + 3) != "%25" && v != ' '.code && hostShouldEscape(v)) return null
                }
                i += 3
            }
            else -> {
                if ((mode == UrlMode.HOST || mode == UrlMode.ZONE) && s[i].code < 0x80 && hostShouldEscape(s[i].code)) {
                    return null
                }
                i++
            }
        }
    }
    if (n == 0) return s
    val t = StringBuilder()
    i = 0
    while (i < s.length) {
        if (s[i] == '%') {
            t.append(((unhex(s[i + 1]) shl 4) or unhex(s[i + 2])).toChar())
            i += 3
        } else {
            t.append(s[i++])
        }
    }
    return t.toString()
}

private fun validOptionalPort(port: String): Boolean {
    if (port.isEmpty()) return true
    if (port[0] != ':') return false
    return port.substring(1).all { it in '0'..'9' }
}

/** Go's url `parseHost`: the host, or `null`. */
private fun goParseHost(scheme: String, host: String): String? {
    val open = host.lastIndexOf('[')
    if (open > 0) return null
    if (open == 0) {
        val close = host.lastIndexOf(']')
        if (close < 0) return null
        val colonPort = host.substring(close + 1)
        if (!validOptionalPort(colonPort)) return null
        val port = goUnescape(colonPort, UrlMode.HOST) ?: return null
        val hostname = host.substring(1, close)
        val zone = hostname.indexOf("%25")
        val unescaped =
            if (zone >= 0) {
                (goUnescape(hostname.substring(0, zone), UrlMode.HOST) ?: return null) +
                    (goUnescape(hostname.substring(zone), UrlMode.ZONE) ?: return null)
            } else {
                goUnescape(hostname, UrlMode.HOST) ?: return null
            }
        if (goParseIP(unescaped, allowZone = true) != 6) return null
        return "[$unescaped]$port"
    }
    var i = host.indexOf(':')
    if (i != -1) {
        val last = host.lastIndexOf(':')
        if (last != i && scheme != "http" && scheme != "https") i = last
        if (!validOptionalPort(host.substring(i))) return null
    }
    return goUnescape(host, UrlMode.HOST)
}

private fun validUserinfo(s: String): Boolean =
    s.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it in "-._:~!$&'()*+,;=%@" }

/** The host Go's `url.Parse` finds in [raw] ("" without one), or `null` if Go fails to parse it. */
internal fun goUrlHost(raw: String): String? {
    val hash = raw.indexOf('#')
    val u = if (hash >= 0) raw.substring(0, hash) else raw
    val frag = if (hash >= 0) raw.substring(hash + 1) else ""
    val host = goUrlParse(u) ?: return null
    if (frag.isNotEmpty() && goUnescape(frag, UrlMode.FRAGMENT) == null) return null
    return host
}

private fun goUrlParse(raw: String): String? {
    if (raw.any { it.code < 0x20 || it.code == 0x7f }) return null
    if (raw == "*") return ""
    // the scheme
    var scheme = ""
    var rest = raw
    for ((i, c) in raw.withIndex()) {
        if (c in 'a'..'z' || c in 'A'..'Z') continue
        if (c in '0'..'9' || c == '+' || c == '-' || c == '.') {
            if (i == 0) break
            continue
        }
        if (c == ':') {
            if (i == 0) return null
            scheme = raw.substring(0, i).lowercase()
            rest = raw.substring(i + 1)
        }
        break
    }
    rest =
        if (rest.endsWith("?") && rest.count { it == '?' } == 1) {
            rest.dropLast(1)
        } else {
            rest.substringBefore('?')
        }
    if (!rest.startsWith("/")) {
        if (scheme.isNotEmpty()) return ""
        if (':' in rest.substringBefore('/')) return null
    }
    var host = ""
    if ((scheme.isNotEmpty() || !rest.startsWith("///")) && rest.startsWith("//")) {
        var authority = rest.substring(2)
        rest = ""
        val slash = authority.indexOf('/')
        if (slash >= 0) {
            rest = authority.substring(slash)
            authority = authority.substring(0, slash)
        }
        val at = authority.lastIndexOf('@')
        host = goParseHost(scheme, if (at < 0) authority else authority.substring(at + 1)) ?: return null
        if (at >= 0) {
            val userinfo = authority.substring(0, at)
            if (!validUserinfo(userinfo)) return null
            val colon = userinfo.indexOf(':')
            if (colon < 0) {
                goUnescape(userinfo, UrlMode.USER) ?: return null
            } else {
                goUnescape(userinfo.substring(0, colon), UrlMode.USER) ?: return null
                goUnescape(userinfo.substring(colon + 1), UrlMode.USER) ?: return null
            }
        }
    }
    goUnescape(rest, UrlMode.PATH) ?: return null
    return host
}

/**
 * Go's `netip.ParseAddr`: 4 or 6 for an IPv4 or IPv6 address, `null` if it fails (or, without [allowZone], has a
 * zone, as `net.ParseIP`).
 */
private fun goParseIP(s: String, allowZone: Boolean): Int? {
    for (c in s) {
        when (c) {
            '.' -> return if (parseIPv4Fields(s) != null) 4 else null
            ':' -> {
                val zone = parseIPv6(s) ?: return null
                return if (zone.isNotEmpty() && !allowZone) null else 6
            }
            '%' -> return null
        }
    }
    return null
}

private fun parseIPv4Fields(s: String): IntArray? {
    val fields = IntArray(4)
    var v = 0
    var pos = 0
    var digLen = 0
    for (i in s.indices) {
        val c = s[i]
        if (c in '0'..'9') {
            if (digLen == 1 && v == 0) return null
            v = v * 10 + (c - '0')
            digLen++
            if (v > 255) return null
        } else if (c == '.') {
            if (i == 0 || i == s.length - 1 || s[i - 1] == '.') return null
            if (pos == 3) return null
            fields[pos++] = v
            v = 0
            digLen = 0
        } else {
            return null
        }
    }
    if (pos < 3) return null
    fields[3] = v
    return fields
}

/** Go's `parseIPv6`: the zone ("" without one), or `null` if it fails. */
private fun parseIPv6(input: String): String? {
    var s = input
    var zone = ""
    val pct = s.indexOf('%')
    if (pct != -1) {
        zone = s.substring(pct + 1)
        s = s.substring(0, pct)
        if (zone.isEmpty()) return null
    }
    var ellipsis = -1
    if (s.length >= 2 && s[0] == ':' && s[1] == ':') {
        ellipsis = 0
        s = s.substring(2)
        if (s.isEmpty()) return zone
    }
    var i = 0
    while (i < 16) {
        var off = 0
        var acc = 0
        while (off < s.length) {
            val c = s[off]
            acc =
                when (c) {
                    in '0'..'9' -> (acc shl 4) + (c - '0')
                    in 'a'..'f' -> (acc shl 4) + (c - 'a' + 10)
                    in 'A'..'F' -> (acc shl 4) + (c - 'A' + 10)
                    else -> break
                }
            if (off > 3) return null
            if (acc > 0xffff) return null
            off++
        }
        if (off == 0) return null
        if (off < s.length && s[off] == '.') {
            if (ellipsis < 0 && i != 12) return null
            if (i + 4 > 16) return null
            parseIPv4Fields(s) ?: return null
            s = ""
            i += 4
            break
        }
        i += 2
        s = s.substring(off)
        if (s.isEmpty()) break
        if (s[0] != ':') return null
        if (s.length == 1) return null
        s = s.substring(1)
        if (s[0] == ':') {
            if (ellipsis >= 0) return null
            ellipsis = i
            s = s.substring(1)
            if (s.isEmpty()) break
        }
    }
    if (s.isNotEmpty()) return null
    if (i < 16) {
        if (ellipsis < 0) return null
    } else if (ellipsis >= 0) {
        return null
    }
    return zone
}
