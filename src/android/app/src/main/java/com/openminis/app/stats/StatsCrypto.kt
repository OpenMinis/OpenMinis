package com.openminis.app.stats

import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * [FEAT-261115-06] The protocol's hashing: proof of work, version-key
 * signatures. Pure JVM, checked byte for byte against the shared test vectors.
 */
internal object StatsCrypto {

    fun hex(bytes: ByteArray): String {
        val out = StringBuilder(bytes.size * 2)
        for (b in bytes) {
            val v = b.toInt() and 0xff
            out.append(HEX[v ushr 4]).append(HEX[v and 0x0f])
        }
        return out.toString()
    }

    /** Lower- or upper-case hex to bytes; null if it is not hex of even length. */
    fun unhex(s: String): ByteArray? {
        if (s.isEmpty() || s.length % 2 != 0) return null
        val out = ByteArray(s.length / 2)
        for (i in out.indices) {
            val hi = Character.digit(s[2 * i], 16)
            val lo = Character.digit(s[2 * i + 1], 16)
            if (hi < 0 || lo < 0) return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    fun sha256Hex(data: ByteArray): String = hex(MessageDigest.getInstance("SHA-256").digest(data))

    fun sha256Hex(text: String): String = sha256Hex(text.toByteArray(Charsets.UTF_8))

    fun hmacSha256(key: ByteArray, data: String): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data.toByteArray(Charsets.UTF_8))
    }

    /** HMAC(master, platform|app_ver): how the build derives a version's key (tests use it). */
    fun deriveVersionKey(master: String, platform: String, appVer: String): ByteArray =
        hmacSha256(master.toByteArray(Charsets.UTF_8), "$platform|$appVer")

    /** X-Minis-Sig: hex(HMAC(version_key, ts.nonce.sha256hex(body))), over the bytes before gzip. */
    fun batchSignature(versionKey: ByteArray, ts: Long, nonce: String, body: ByteArray): String =
        hex(hmacSha256(versionKey, "$ts.$nonce.${sha256Hex(body)}"))

    /** Leading zero bits of a hex digest. */
    fun leadingZeroBits(hexDigest: String): Int {
        var bits = 0
        for (c in hexDigest) {
            val v = Character.digit(c, 16)
            if (v == 0) {
                bits += 4
                continue
            }
            bits += Integer.numberOfLeadingZeros(v) - 28
            break
        }
        return bits
    }

    fun powDigest(installId: String, day: String, nonce: String): String = sha256Hex("$installId|$day|$nonce")

    fun powValid(installId: String, day: String, nonce: String, bits: Int): Boolean =
        leadingZeroBits(powDigest(installId, day, nonce)) >= bits

    /** The smallest decimal nonce that satisfies [bits]; null if [limit] tries are not enough. */
    fun solvePow(installId: String, day: String, bits: Int, limit: Long = 1L shl 28): String? {
        val md = MessageDigest.getInstance("SHA-256")
        val prefix = "$installId|$day|".toByteArray(Charsets.UTF_8)
        var n = 0L
        while (n < limit) {
            md.reset()
            md.update(prefix)
            val digest = md.digest(n.toString().toByteArray(Charsets.UTF_8))
            if (zeroBits(digest) >= bits) return n.toString()
            n++
        }
        return null
    }

    private fun zeroBits(digest: ByteArray): Int {
        var bits = 0
        for (b in digest) {
            val v = b.toInt() and 0xff
            if (v == 0) {
                bits += 8
                continue
            }
            bits += Integer.numberOfLeadingZeros(v) - 24
            break
        }
        return bits
    }

    private val HEX = "0123456789abcdef".toCharArray()
}
