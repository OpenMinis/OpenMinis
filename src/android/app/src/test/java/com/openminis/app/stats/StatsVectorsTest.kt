package com.openminis.app.stats

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261115-06] The shared test vectors (stats/vectors.json, the same file
 * the server and the other clients check): PoW, the version key derivation and
 * X-Minis-Sig must match byte for byte. The master key in the file is the
 * public test value, not a real one.
 */
class StatsVectorsTest {

    private val v = JSONObject(javaClass.classLoader!!.getResource("stats/vectors.json")!!.readText())

    @Test
    fun `pow - the vector's nonce is valid and is the first one the solver finds`() {
        val p = v.getJSONObject("pow")
        val id = p.getString("install_id")
        val day = p.getString("day")
        val bits = p.getInt("bits")
        val nonce = p.getString("nonce")
        assertEquals(p.getString("sha256"), StatsCrypto.powDigest(id, day, nonce))
        assertTrue(StatsCrypto.powValid(id, day, nonce, bits))
        assertFalse(StatsCrypto.powValid(id, day, (nonce.toLong() - 1).toString(), bits))
        assertEquals(nonce, StatsCrypto.solvePow(id, day, bits))
    }

    @Test
    fun `version key - HMAC of platform and version with the test master key`() {
        val k = v.getJSONObject("version_key")
        val key = StatsCrypto.deriveVersionKey(k.getString("master_key"), k.getString("platform"), k.getString("app_ver"))
        assertEquals(k.getString("hex"), StatsCrypto.hex(key))
    }

    @Test
    fun `batch signature - byte for byte`() {
        val k = v.getJSONObject("version_key")
        val key = StatsCrypto.unhex(k.getString("hex"))!!
        val s = v.getJSONObject("batch_sig")
        val body = s.getString("body").toByteArray(Charsets.UTF_8)
        assertEquals(s.getString("body_sha256"), StatsCrypto.sha256Hex(body))
        val sig = StatsCrypto.batchSignature(key, s.getLong("ts"), s.getString("nonce"), body)
        assertEquals(s.getString("signature"), sig)
        assertEquals("79561e906566a98ea97afcf9f5bb7bc0fb72363b077ad56f5bc266bc0f49cb03", sig)
    }

    @Test
    fun `leading zero bits and hex round trip`() {
        assertEquals(16, StatsCrypto.leadingZeroBits("0000ff"))
        assertEquals(19, StatsCrypto.leadingZeroBits("00001f"))
        assertEquals(0, StatsCrypto.leadingZeroBits("f000"))
        assertEquals("00ff10", StatsCrypto.hex(StatsCrypto.unhex("00FF10")!!))
        assertEquals(null, StatsCrypto.unhex("abc"))
        assertEquals(null, StatsCrypto.unhex("zz"))
    }
}
