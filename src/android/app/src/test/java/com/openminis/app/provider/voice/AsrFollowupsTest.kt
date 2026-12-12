package com.openminis.app.provider.voice

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.VoiceProviderTemplate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.Date

/**
 * [FIX-261104-25] #468 / #469 follow-ups on Android: Doubao flash recognition
 * (new 2.0 template entries, 45000030 / 45000292 messages, old-console auth)
 * and iFlytek dictation (URL-encoded authorization, error codes, 403
 * handshake, close 1000).
 *
 * `before …` tests hold what the code produced BEFORE this change (printed
 * from the unchanged sources); the ones that still hold assert equality, the
 * ones this task changes on purpose say so.
 *
 * Robolectric: the signed URL goes through android.util.Base64.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AsrFollowupsTest {

    // ── C1 Doubao ────────────────────────────────────────────────────────────

    @Test
    fun `before - new-console key and resource headers are unchanged`() {
        val req = DoubaoVoiceProvider("d", "abc").buildVoiceInputRequest(
            VoiceInputRequest(audioData = "RIFF".toByteArray(), model = "bigmodel"))
        assertEquals("X-Api-Key=abc, X-Api-Resource-Id=volc.bigasr.auc_turbo, X-Api-Sequence=-1",
            req.headers.names().sorted().filter { it != "X-Api-Request-Id" }.joinToString { "$it=${req.header(it)}" })
        assertTrue(req.header("X-Api-Request-Id")!!.isNotEmpty())
    }

    @Test
    fun `old console key sends the app key and access key pair`() {
        // asr_pack/02_flash_doc.txt, 旧版本控制台 header table
        val req = DoubaoVoiceProvider("d", "123456789;your-access-key").buildVoiceInputRequest(
            VoiceInputRequest(audioData = "RIFF".toByteArray(), model = "volc.seedasr.sauc.duration"))
        assertEquals("X-Api-Access-Key=your-access-key, X-Api-App-Key=123456789, " +
            "X-Api-Resource-Id=volc.seedasr.sauc.duration, X-Api-Sequence=-1",
            req.headers.names().sorted().filter { it != "X-Api-Request-Id" }.joinToString { "$it=${req.header(it)}" })
        assertNull(req.header("X-Api-Key"))
    }

    @Test
    fun `Doubao TTS auth is untouched by the old-console split`() {
        val req = DoubaoVoiceProvider("d", "a;b").buildVoiceOutputRequest(VoiceOutputRequest("hi"))
        assertEquals("a;b", req.header("X-Api-Key"))
    }

    @Test
    fun `before - unchanged failure messages`() {
        assertEquals("Doubao ASR failed (45000010): Invalid X-Api-Key. Check the API Key (Volcengine new console).",
            CloudAsrProtocols.doubaoFailure("45000010", "Invalid X-Api-Key", 401, "volc.bigasr.auc_turbo"))
        assertEquals("Doubao ASR failed (HTTP 500)", CloudAsrProtocols.doubaoFailure(null, null, 500, "r"))
        assertEquals("Doubao ASR failed (20000003). No speech was detected.",
            CloudAsrProtocols.doubaoFailure("20000003", "", 200, "r"))
        assertEquals("Doubao ASR failed (55000031): server busy",
            CloudAsrProtocols.doubaoFailure("55000031", "server busy", 503, "volc.bigasr.auc_turbo"))
    }

    @Test
    fun `45000030 and 45000292 say what to do (texts from the live responses)`() {
        // Before: 45000030 suggested "enable recording file recognition (flash)";
        // 45000292 had no hint at all.
        assertEquals(
            "Doubao ASR failed (45000030): [resource_id=volc.nonexistent.x] requested resource not granted. " +
                "The \"volc.nonexistent.x\" resource is not enabled for this account: enable the service in the " +
                "Volcengine console, or set the model to a resource ID you have enabled (e.g. volc.seedasr.sauc.duration).",
            CloudAsrProtocols.doubaoFailure("45000030", "[resource_id=volc.nonexistent.x] requested resource not granted", 403, "volc.nonexistent.x"))
        assertEquals(
            "Doubao ASR failed (45000292): quota exceeded for types: concurrency. Not enough concurrency quota: " +
                "the concurrent edition must be bought in the Volcengine console; individual users should use the " +
                "hourly edition volc.seedasr.sauc.duration instead.",
            CloudAsrProtocols.doubaoFailure("45000292", "quota exceeded for types: concurrency", 429, "volc.seedasr.sauc.concurrent"))
        // HTTP status alone, without the header code.
        assertEquals(CloudAsrProtocols.DoubaoFailureKind.NOT_GRANTED, CloudAsrProtocols.doubaoFailureKind(null, null, 403))
        assertEquals(CloudAsrProtocols.DoubaoFailureKind.CONCURRENCY, CloudAsrProtocols.doubaoFailureKind(null, null, 429))
    }

    @Test
    fun `template keeps bigmodel first and adds the 2_0 resources`() {
        val doubao = VoiceProviderTemplate.all.first { it.id == "doubao" }
        val asr = doubao.mockModels.filter { it.inputModalities?.contains("audio") == true }.map { it.id to it.displayName }
        assertEquals(listOf(
            "bigmodel" to "Doubao ASR (bigmodel)",
            "volc.seedasr.sauc.duration" to "Doubao ASR 2.0 (hourly)",
            "volc.seedasr.auc" to "Doubao ASR 2.0 (file)",
        ), asr)
        assertTrue(doubao.note!!.contains("APP ID;Access Token"))
        assertTrue(doubao.note!!.contains("volc.seedasr.sauc.concurrent"))
        // The model ids are their own resource ids.
        assertEquals("volc.seedasr.sauc.duration", CloudAsrProtocols.doubaoResource("volc.seedasr.sauc.duration"))
        assertEquals("volc.bigasr.auc_turbo", CloudAsrProtocols.doubaoResource("bigmodel"))
    }

    // ── C2 iFlytek ───────────────────────────────────────────────────────────

    private fun signed(host: String, path: String, date: Date): String {
        val m = XunfeiVoiceProvider::class.java.getDeclaredMethod("buildSignedURL", String::class.java, String::class.java, Date::class.java)
        m.isAccessible = true
        return m.invoke(XunfeiVoiceProvider("x", "app", "key", "secret"), host, path, date) as String
    }

    @Test
    fun `authorization is URL-encoded, date and host as before`() {
        // Before (printed from the unchanged code): the base64 went out raw.
        val before = "https://iat-api.xfyun.cn/v2/iat?authorization=YXBpX2tleT0ia2V5IiwgYWxnb3JpdGhtPSJobWFjLXNoYTI1NiIsIGhlYWRlcnM9Imhvc3QgZGF0ZSByZXF1ZXN0LWxpbmUiLCBzaWduYXR1cmU9Ino0c1g4L3JydWNjNUcwMHVCajgrVHRkS3hsU25JN3JCaTliek5pMHBCWlU9Ig==&date=Wed%2C+10+Jul+2019+07%3A35%3A43+GMT&host=iat-api.xfyun.cn"
        val after = signed("iat-api.xfyun.cn", "/v2/iat", Date(1562744143000L))
        assertEquals(before.replace("==&date", "%3D%3D&date"), after)
        // The same builder serves /v2/tts.
        assertTrue(signed("tts-api.xfyun.cn", "/v2/tts", Date(1562744143000L)).startsWith("https://tts-api.xfyun.cn/v2/tts?authorization="))
    }

    @Test
    fun `the query is encoded like the docs' Go url Values Encode`() {
        // asr_pack/06_xfyun_iat_v2_doc.txt: v.Add authorization/date/host, v.Encode()
        // -> keys sorted, values form-encoded (space -> +, + / = , : escaped).
        assertEquals(
            "wss://iat-api.xfyun.cn/v2/iat?authorization=a%2Bb%2Fc%3D%3D&date=Wed%2C+10+Jul+2019+07%3A35%3A43+GMT&host=iat-api.xfyun.cn",
            CloudAsrProtocols.xunfeiSignedURL("wss", "iat-api.xfyun.cn", "/v2/iat", "a+b/c==", "Wed, 10 Jul 2019 07:35:43 GMT"),
        )
    }

    @Test
    fun `dictation error codes from the docs' table`() {
        val f = CloudAsrProtocols::xunfeiFailure
        // Before: 10005 / 11200 / 10313 shared one hint; 10005 / 10313 keep it.
        assertEquals("iFlytek error 10005: licc failed (check the App ID, API Key and API Secret, and that dictation is enabled)", f(10005, "licc failed"))
        assertEquals("iFlytek error 10313: appid cannot be empty (check the App ID, API Key and API Secret, and that dictation is enabled)", f(10313, "appid cannot be empty"))
        assertTrue(f(11200, "no auth").contains("authorisation expired"))
        assertTrue(f(11201, "x").contains("daily request limit"))
        assertTrue(f(11202, "x").contains("per-second request limit"))
        assertTrue(f(11203, "x").contains("authorisation expired"))
        for (c in listOf(10010, 10110)) assertTrue(f(c, "x").contains("open a ticket in the iFlytek console"))
        for (c in listOf(10114, 10165, 10200, 10160, 10161, 10163)) assertTrue("$c", f(c, "x").contains("please report it"))
        assertEquals("iFlytek error 10700: engine timeout", f(10700, "engine timeout"))
    }

    @Test
    fun `403 handshake is the clock or the IP whitelist, 401 stays an auth error`() {
        // asr_pack/06_xfyun_iat_v2_doc.txt handshake table
        assertTrue(CloudAsrProtocols.xunfeiHandshakeFailure(403,
            """{"message":"HMAC signature cannot be verified, a valid date or x-date header is required for HMAC Authentication"}""")!!
            .contains("device time"))
        assertTrue(CloudAsrProtocols.xunfeiHandshakeFailure(403, """{"message":"Your IP address is not allowed"}""")!!
            .contains("whitelist"))
        assertTrue(CloudAsrProtocols.xunfeiHandshakeFailure(403, null)!!.contains("device time and the IP whitelist"))
        assertNull(CloudAsrProtocols.xunfeiHandshakeFailure(401, """{"message":"HMAC signature does not match"}"""))
        assertNull(CloudAsrProtocols.xunfeiHandshakeFailure(500, null))
    }

    @Test
    fun `dictation closes with 1000 and only 401 is an auth error`() {
        val src = ProductionSources.read("provider/voice/VoiceProviderVendors.kt")
        val dictate = src.substringAfter("private suspend fun dictate(").substringBefore("override suspend fun synthesize(")
        assertTrue(dictate.contains("socket.close(1000, null)\n            finished = true"))
        assertTrue(dictate.contains("if (!finished) socket.cancel()"))
        assertFalse(dictate.contains("code == 401 || code == 403"))
        assertTrue(dictate.contains("code == 401 -> VoiceProviderException.Auth()"))
    }
}
