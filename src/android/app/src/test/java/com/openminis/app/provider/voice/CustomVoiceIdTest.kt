package com.openminis.app.provider.voice

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.util.Base64
import java.util.Date

/**
 * [FEAT-261104-05] Custom (vendor-cloned) voices on Android, aligned with iOS
 * 761e26fde (FEAT-261104-04, MinisTests/Standalone/CustomVoiceIdTests.swift).
 *
 * Three kinds of checks, as the task requires:
 *  1. `snapshot …` - built-in voice requests are byte-for-byte what the code at
 *     HEAD 84870e8b2-era (before this change) built. The expected texts were
 *     printed by running the same [VoiceSnapshots] harness on the unchanged
 *     sources; two entries differ on purpose and say so.
 *  2. custom branches - request/URL/headers taken from the vendor docs
 *     (voice_pack/<vendor>/…, cited per test).
 *  3. error codes -> messages (English: no app context in a JVM test).
 */
class CustomVoiceIdTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private fun mockBase(path: String = "") = server.url(path).toString().trimEnd('/')

    private fun serviceMessage(block: suspend () -> Unit): String {
        try {
            runBlocking { block() }
        } catch (e: VoiceProviderException.Service) {
            return e.message!!
        }
        fail("expected VoiceProviderException.Service")
        throw IllegalStateException()
    }

    // ── 1. snapshots of the built-in requests (pre-change output) ─────────────

    private fun snap(expected: String, req: okhttp3.Request) = assertEquals(expected.trimIndent(), VoiceSnapshots.of(req))

    private val mm = MiniMaxVoiceProvider("mm", "https://api.minimaxi.com/v1", "k")
    private val db = DoubaoVoiceProvider("db", "k")
    private val ali = AlibabaVoiceProvider("ali", "https://dashscope.aliyuncs.com/compatible-mode/v1", "k")
    private val zp = ZhipuVoiceProvider("zp", "https://open.bigmodel.cn/api/paas/v4", "k")

    @Test
    fun `snapshot minimax built-in requests`() {
        snap("""
            POST https://api.minimaxi.com/v1/t2a_v2
            Authorization=Bearer k
            {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-hd","stream":false,"text":"你好","voice_setting":{"pitch":0,"speed":100,"voice_id":"female-shaonv","vol":100}}
        """, mm.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "speech-2.8-hd", voice = "speech-2.8-hd")))
        snap("""
            POST https://api.minimaxi.com/v1/t2a_v2
            Authorization=Bearer k
            {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-turbo","stream":false,"text":"你好","voice_setting":{"pitch":0,"speed":125,"voice_id":"female-tianmei","vol":100}}
        """, mm.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "speech-2.8-turbo", voice = "female-tianmei", speed = 1.25f)))
        snap("""
            POST https://api.minimaxi.com/v1/t2a_v2
            Authorization=Bearer k
            {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-hd","stream":false,"text":"hi","voice_setting":{"pitch":0,"speed":100,"voice_id":"female-shaonv","vol":100}}
        """, mm.buildVoiceOutputRequest(VoiceOutputRequest("hi")))
        snap("""
            POST https://api.minimax.io/v1/t2a_v2
            Authorization=Bearer k
            {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-hd","stream":false,"text":"hi","voice_setting":{"pitch":0,"speed":100,"voice_id":"female-shaonv","vol":100}}
        """, MiniMaxVoiceProvider("mm", "https://api.minimax.io/anthropic", "k")
            .buildVoiceOutputRequest(VoiceOutputRequest("hi", model = "speech-2.8-hd", voice = "speech-2.8-hd")))
    }

    @Test
    fun `snapshot doubao built-in requests`() {
        snap("""
            POST https://openspeech.bytedance.com/api/v3/tts/unidirectional
            Connection=keep-alive;X-Api-Key=k;X-Api-Resource-Id=seed-tts-2.0
            {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"zh_female_cancan_uranus_bigtts","text":"你好"}}
        """, db.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "zh_female_cancan_uranus_bigtts", voice = "zh_female_cancan_uranus_bigtts")))
        snap("""
            POST https://openspeech.bytedance.com/api/v3/tts/unidirectional
            Connection=keep-alive;X-Api-Key=k;X-Api-Resource-Id=seed-tts-1.0
            {"req_params":{"audio_params":{"format":"wav","sample_rate":24000},"speaker":"zh_female_shuangkuaisisi_moon_bigtts","text":"你好"}}
        """, db.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "zh_female_shuangkuaisisi_moon_bigtts",
            voice = "zh_female_shuangkuaisisi_moon_bigtts", responseFormat = VoiceOutputFormat.WAV)))
        snap("""
            POST https://openspeech.bytedance.com/api/v3/tts/unidirectional
            Connection=keep-alive;X-Api-Key=k;X-Api-Resource-Id=seed-tts-2.0
            {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"saturn_zh_female_keainvsheng_tob","text":"你好"}}
        """, db.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "saturn_zh_female_keainvsheng_tob")))
        snap("""
            POST https://openspeech.bytedance.com/api/v3/tts/unidirectional
            Connection=keep-alive;X-Api-Key=k;X-Api-Resource-Id=seed-tts-2.0
            {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"zh_female_cancan_uranus_bigtts","text":"你好"}}
        """, db.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "seed-tts-2.0", voice = "seed-tts-2.0")))
        // Built-in requests never carry the new path's X-Api-Request-Id.
        assertNull(db.buildVoiceOutputRequest(VoiceOutputRequest("x", model = "zh_female_cancan_uranus_bigtts")).header("X-Api-Request-Id"))
    }

    @Test
    fun `snapshot alibaba built-in requests stay on compatible mode`() {
        snap("""
            POST https://dashscope.aliyuncs.com/compatible-mode/v1/audio/speech
            Authorization=Bearer k
            {"input":"你好","model":"cosyvoice-v2","response_format":"mp3","voice":"cosyvoice-v2"}
        """, ali.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "cosyvoice-v2", voice = "cosyvoice-v2")))
        snap("""
            POST https://dashscope.aliyuncs.com/compatible-mode/v1/audio/speech
            Authorization=Bearer k
            {"input":"你好","model":"cosyvoice-v2","response_format":"mp3","voice":"longxiaochun"}
        """, ali.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "cosyvoice-v2", voice = "longxiaochun")))
        snap("""
            POST https://ws123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/audio/speech
            Authorization=Bearer k
            {"input":"你好","model":"qwen3-tts-flash","response_format":"mp3","voice":"Cherry"}
        """, AlibabaVoiceProvider("ali", "https://ws123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", "k")
            .buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "qwen3-tts-flash", voice = "Cherry")))
        // A system voice still goes to compatible mode when synthesizing.
        server.enqueue(MockResponse().setBody("mp3"))
        runBlocking {
            AlibabaVoiceProvider("ali", mockBase("/compatible-mode/v1"), "k")
                .synthesize(VoiceOutputRequest("你好", model = "cosyvoice-v2", voice = "longxiaochun"))
        }
        assertEquals("/compatible-mode/v1/audio/speech", server.takeRequest().path)
    }

    @Test
    fun `snapshot zhipu - the model entry is unchanged, the default model is now glm-tts`() {
        snap("""
            POST https://open.bigmodel.cn/api/paas/v4/audio/speech
            Authorization=Bearer k
            {"input":"你好","model":"glm-tts","response_format":"wav","voice":"tongtong"}
        """, zp.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "glm-tts", voice = "glm-tts")))
        // INTENDED CHANGE: before, a request without a model sent "cogtts", which
        // the docs do not allow (voice_pack/zhipu/02_文本转语音API.txt: model glm-tts).
        snap("""
            POST https://open.bigmodel.cn/api/paas/v4/audio/speech
            Authorization=Bearer k
            {"input":"你好","model":"glm-tts","response_format":"wav","voice":"tongtong"}
        """, zp.buildVoiceOutputRequest(VoiceOutputRequest("你好")))
    }

    @Test
    fun `snapshot elevenlabs built-in request`() {
        for (base in listOf("", "/v1")) {
            server.enqueue(MockResponse().setBody("mp3"))
            runBlocking {
                ElevenLabsVoiceProvider("el", mockBase(base), "k")
                    .synthesize(VoiceOutputRequest("hello", model = "21m00Tcm4TlvDq8ikWAM", voice = "21m00Tcm4TlvDq8ikWAM"))
            }
            assertEquals("""
                POST /v1/text-to-speech/21m00Tcm4TlvDq8ikWAM
                Accept=audio/mpeg;Connection=Keep-Alive;Content-Type=application/json; charset=utf-8;xi-api-key=k
                {"model_id":"eleven_multilingual_v2","text":"hello","voice_settings":{"similarity_boost":0.75,"stability":0.5}}
            """.trimIndent(), VoiceSnapshots.of(server.takeRequest()))
        }
    }

    @Test
    fun `snapshot minimax hex audio still decodes`() {
        server.enqueue(MockResponse().setBody("""{"data":{"audio":"494433","status":2},"base_resp":{"status_code":0,"status_msg":"success"}}"""))
        val audio = runBlocking { MiniMaxVoiceProvider("mm", mockBase(), "k").synthesize(VoiceOutputRequest("hi")) }
        assertArrayEquals(byteArrayOf(0x49, 0x44, 0x33), audio)
    }

    @Test
    fun `snapshot xunfei v2 tts request is the HEAD source, and the clone branch comes first`() {
        val src = ProductionSources.read("provider/voice/VoiceProviderVendors.kt")
        val v2 = """
        val signedUrl = buildSignedURL(host = "tts-api.xfyun.cn", path = "/v2/tts", date = Date())
            .replaceFirst("https://", "wss://")
        val voice = request.voice?.takeIf { it.isNotEmpty() } ?: DEFAULT_TTS_VOICE
        val textB64 = Base64.encodeToString(request.input.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)
        val payload = JSONObject()
            .put("common", JSONObject().put("app_id", appId))
            .put(
                "business",
                JSONObject()
                    .put("aue", "raw")
                    .put("auf", "audio/L16;rate=16000")
                    .put("vcn", voice)
                    .put("tte", "UTF8"),
            )
            .put("data", JSONObject().put("status", 2).put("text", textB64))
            .toString()
"""
        assertTrue(src.contains(v2))
        assertTrue(src.indexOf("CustomVoiceProtocols.xunfeiClone(request.voice)") in 0 until src.indexOf(v2))
        // [FIX-261104-25] Intended change: the signed URL (shared by /v2/tts and
        // dictation) now URL-encodes authorization; see AsrFollowupsTest.
        assertTrue(src.contains("""return CloudAsrProtocols.xunfeiSignedURL("https", host, path, authB64, dateStr)"""))
    }

    @Test
    fun `the shared VoiceProvider base is not touched`() {
        val base = ProductionSources.read("provider/voice/VoiceProvider.kt")
        assertFalse(base.contains("CustomVoice"))
        assertFalse(base.contains("FEAT-261104"))
    }

    // ── 2. custom branches ───────────────────────────────────────────────────

    // voice_pack/minimax/01_t2a_http_en.txt: voice_setting.voice_id
    @Test
    fun `minimax custom voice id is the voice_id and the default model synthesizes it`() {
        snap("""
            POST https://api.minimaxi.com/v1/t2a_v2
            Authorization=Bearer k
            {"audio_setting":{"bitrate":128000,"format":"mp3","sample_rate":32000},"model":"speech-2.8-hd","stream":false,"text":"你好","voice_setting":{"pitch":0,"speed":100,"voice_id":"MyVoice_2026a","vol":100}}
        """, mm.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "MyVoice_2026a", voice = "MyVoice_2026a")))
        assertEquals(null, CustomVoiceProtocols.miniMaxCustomVoiceId("speech-02-turbo"))
        assertEquals("MyVoice_2026a", CustomVoiceProtocols.miniMaxCustomVoiceId(" MyVoice_2026a "))
    }

    // voice_pack/minimax/02_voice_clone_en.txt: naming rules (hint only)
    @Test
    fun `minimax voice id naming hint`() {
        assertTrue(CustomVoiceProtocols.miniMaxVoiceIdLooksValid("MiniMax001"))
        assertTrue(CustomVoiceProtocols.miniMaxVoiceIdLooksValid("a-b_c-12"))
        assertFalse(CustomVoiceProtocols.miniMaxVoiceIdLooksValid("short1"))
        assertFalse(CustomVoiceProtocols.miniMaxVoiceIdLooksValid("1startsWithDigit"))
        assertFalse(CustomVoiceProtocols.miniMaxVoiceIdLooksValid("endsWithDash-"))
        assertFalse(CustomVoiceProtocols.miniMaxVoiceIdLooksValid("has space x"))
        assertFalse(CustomVoiceProtocols.miniMaxVoiceIdLooksValid("a".repeat(257)))
    }

    // voice_pack/doubao/01_1329505.txt:1012 + 09_…http.txt
    @Test
    fun `doubao cloned speakers use seed-icl-2 and a request id`() {
        for (id in listOf("S_abcdefgh1", "icl_xyz123")) {
            val req = db.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = id, voice = id))
            snap("""
                POST https://openspeech.bytedance.com/api/v3/tts/unidirectional
                Connection=keep-alive;X-Api-Key=k;X-Api-Resource-Id=seed-icl-2.0
                {"req_params":{"audio_params":{"format":"mp3","sample_rate":24000},"speaker":"$id","text":"你好"}}
            """, req)
            assertTrue(req.header("X-Api-Request-Id")!!.matches(Regex("[0-9a-f-]{36}")))
        }
    }

    // voice_pack/alibaba/02_voice-clone-design-http-api.txt
    @Test
    fun `alibaba clone id parsing`() {
        val p = CustomVoiceProtocols::alibabaCloneTargetModel
        assertEquals("qwen-audio-3.0-tts-flash", p("qwen-audio-3.0-tts-flash-myvoice-xxxxxx"))
        assertEquals("cosyvoice-v3.5-plus", p("cosyvoice-v3.5-plus-abc123-0123456789abcdef"))
        assertEquals("cosyvoice-v3-plus", p("cosyvoice-v3-plus-myvoice-abc"))
        assertEquals("cosyvoice-v2", p("cosyvoice-v2-x-1"))
        assertNull(p("cosyvoice-v2"))                      // the model itself
        assertNull(p("longxiaochun"))                      // a system voice
        assertNull(p("cosyvoice-v2-prefixtoolong1-abc"))   // prefix > 10
        assertNull(p("cosyvoice-v2-my_voice-abc"))         // prefix not alphanumeric
        assertNull(p("cosyvoice-v2-myvoice-"))             // no unique part
        assertNull(p("qwen3-tts-flash-myvoice-abc"))       // not a known target model
    }

    // voice_pack/alibaba/19_cosyvoice-tts-http-api.txt
    @Test
    fun `alibaba cloned voice goes to SpeechSynthesizer and downloads output audio url`() {
        val voice = "cosyvoice-v3-plus-myvoice-abc123"
        server.enqueue(MockResponse().setBody(
            """{"output":{"finish_reason":"stop","audio":{"url":"${mockBase("/audio/x.mp3")}","expires_at":1}},"request_id":"r"}"""))
        server.enqueue(MockResponse().setBody("MP3DATA"))
        val audio = runBlocking {
            AlibabaVoiceProvider("ali", mockBase("/compatible-mode/v1"), "k")
                .synthesize(VoiceOutputRequest("你好", model = voice, voice = voice))
        }
        assertEquals("MP3DATA", String(audio))
        val synth = server.takeRequest()
        assertEquals("POST /api/v1/services/audio/tts/SpeechSynthesizer", "${synth.method} ${synth.path}")
        assertEquals("Bearer k", synth.getHeader("Authorization"))
        assertEquals("""{"input":{"format":"mp3","text":"你好","voice":"$voice"},"model":"cosyvoice-v3-plus"}""",
            VoiceSnapshots.canonical(synth.body.readUtf8()))
        val download = server.takeRequest()
        assertEquals("GET /audio/x.mp3", "${download.method} ${download.path}")
        assertNull("no key is sent to the audio URL", download.getHeader("Authorization"))
    }

    @Test
    fun `alibaba synthesizer url keeps the configured host`() {
        assertEquals("https://ws1.cn-beijing.maas.aliyuncs.com/api/v1/services/audio/tts/SpeechSynthesizer",
            CustomVoiceProtocols.alibabaSynthesizerURL("https://ws1.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"))
        assertEquals("https://dashscope.aliyuncs.com/api/v1/services/audio/tts/SpeechSynthesizer",
            CustomVoiceProtocols.alibabaSynthesizerURL("https://dashscope.aliyuncs.com/compatible-mode/v1"))
        assertEquals("wav", CustomVoiceProtocols.alibabaFormat("wav"))
        assertEquals("mp3", CustomVoiceProtocols.alibabaFormat("aac"))
    }

    // voice_pack/zhipu/02_文本转语音API.txt: voice takes system and cloned voices
    @Test
    fun `zhipu cloned voice is sent verbatim with glm-tts`() {
        snap("""
            POST https://open.bigmodel.cn/api/paas/v4/audio/speech
            Authorization=Bearer k
            {"input":"你好","model":"glm-tts","response_format":"wav","voice":"voice_clone_20240315_143052_001"}
        """, zp.buildVoiceOutputRequest(VoiceOutputRequest("你好", model = "voice_clone_20240315_143052_001",
            voice = "voice_clone_20240315_143052_001")))
        // A request naming a system voice with the model entry keeps the voice.
        assertEquals("glm-tts" to "chuichui", CustomVoiceProtocols.zhipuModelAndVoice("glm-tts", "chuichui"))
    }

    // voice_pack/xunfei/01_, 05_, demo_standard_python/.../tts.py
    @Test
    fun `xunfei clone entries`() {
        assertEquals(CustomVoiceProtocols.XunfeiClone("x5_clone", "abc123"), CustomVoiceProtocols.xunfeiClone("x5_clone:abc123"))
        assertEquals(CustomVoiceProtocols.XunfeiClone("x6_clone", "R1"), CustomVoiceProtocols.xunfeiClone("x6_clone: R1 "))
        assertNull(CustomVoiceProtocols.xunfeiClone("xiaoyan"))
        assertNull(CustomVoiceProtocols.xunfeiClone("x5_clone:"))
        assertNull(CustomVoiceProtocols.xunfeiClone("x7_clone:abc"))
    }

    @Test
    fun `xunfei authorization and url encoding follow the docs example`() {
        // voice_pack/xunfei/05_general_url_authentication.txt 1.2.2 step 6 / 1.2.3
        val auth = CustomVoiceProtocols.xunfeiAuthorization("addd2272b6d8b7c8abdd79531420ca3b", "z5gHdu3pxVV4ADMyk467wOWDQ9q6BQzR3nfMTjc/DaQ=")
        assertEquals("YXBpX2tleT0iYWRkZDIyNzJiNmQ4YjdjOGFiZGQ3OTUzMTQyMGNhM2IiLCBhbGdvcml0aG09ImhtYWMtc2hhMjU2IiwgaGVhZGVycz0iaG9zdCBkYXRlIHJlcXVlc3QtbGluZSIsIHNpZ25hdHVyZT0iejVnSGR1M3B4VlY0QURNeWs0Njd3T1dEUTlxNkJRelIzbmZNVGpjL0RhUT0i", auth)
        assertEquals(
            "wss://spark-api.xf-yun.com/v1.1/chat?authorization=YXBpX2tleT0iYWRkZDIyNzJiNmQ4YjdjOGFiZGQ3OTUzMTQyMGNhM2IiLCBhbGdvcml0aG09ImhtYWMtc2hhMjU2IiwgaGVhZGVycz0iaG9zdCBkYXRlIHJlcXVlc3QtbGluZSIsIHNpZ25hdHVyZT0iejVnSGR1M3B4VlY0QURNeWs0Njd3T1dEUTlxNkJRelIzbmZNVGpjL0RhUT0i&date=Fri%2C+05+May+2023+10%3A43%3A39+GMT&host=spark-api.xf-yun.com",
            CustomVoiceProtocols.xunfeiSignedURL("spark-api.xf-yun.com", "/v1.1/chat", auth, "Fri, 05 May 2023 10:43:39 GMT"),
        )
        assertEquals("host: spark-api.xf-yun.com\ndate: Fri, 05 May 2023 10:43:39 GMT\nGET /v1.1/chat HTTP/1.1",
            CustomVoiceProtocols.xunfeiSignatureOrigin("spark-api.xf-yun.com", "Fri, 05 May 2023 10:43:39 GMT", "/v1.1/chat"))
        assertEquals("Fri, 05 May 2023 10:43:39 GMT", CustomVoiceProtocols.xunfeiDate(Date(1683283419000L)))
        val url = CustomVoiceProtocols.xunfeiCloneURL("key", "secret", Date(1683283419000L))
        assertTrue(url, url.startsWith("wss://cn-huabei-1.xf-yun.com/v1/private/voice_clone?authorization="))
        assertTrue(url, url.endsWith("&date=Fri%2C+05+May+2023+10%3A43%3A39+GMT&host=cn-huabei-1.xf-yun.com"))
    }

    @Test
    fun `xunfei clone frame matches the official demo`() {
        val frame = CustomVoiceProtocols.xunfeiCloneFrame("app1", "res9", "x5_clone", "你好")
        val b64 = Base64.getEncoder().encodeToString("你好".toByteArray())
        assertEquals(
            """{"header":{"app_id":"app1","res_id":"res9","status":2},"parameter":{"tts":{"audio":{"bit_depth":16,"channels":1,"encoding":"lame","frame_size":0,"sample_rate":16000},"bgs":0,"pitch":50,"pybuf":{"compress":"raw","encoding":"utf8","format":"plain"},"pybuffer":1,"rdn":0,"reg":0,"rhy":0,"speed":50,"vcn":"x5_clone","volume":50}},"payload":{"text":{"compress":"raw","encoding":"utf8","format":"plain","seq":0,"status":2,"text":"$b64"}}}""",
            VoiceSnapshots.canonical(frame.toString()),
        )
    }

    @Test
    fun `xunfei clone answers`() {
        val a1 = CustomVoiceProtocols.xunfeiCloneAccept("""{"header":{"code":0,"status":1},"payload":{"audio":{"audio":"SUQz","status":1}}}""")
        assertTrue(a1 is CustomVoiceProtocols.XunfeiCloneAnswer.Audio && !a1.last && String(a1.bytes) == "ID3")
        val a2 = CustomVoiceProtocols.xunfeiCloneAccept("""{"header":{"code":0,"status":2},"payload":{"audio":{"audio":"","status":2}}}""")
        assertTrue(a2 is CustomVoiceProtocols.XunfeiCloneAnswer.Audio && a2.last)
        assertEquals(CustomVoiceProtocols.XunfeiCloneAnswer.Other,
            CustomVoiceProtocols.xunfeiCloneAccept("""{"header":{"code":0,"status":1}}"""))
        assertEquals(
            CustomVoiceProtocols.XunfeiCloneAnswer.Failure("iFlytek voice error 26004: The res_id is invalid. It only works with the App ID it was trained under."),
            CustomVoiceProtocols.xunfeiCloneAccept("""{"header":{"code":26004,"message":"res_id invalid"}}"""),
        )
    }

    // ── 3. error codes -> messages ───────────────────────────────────────────

    @Test
    fun `elevenlabs error codes are named and a 403 is not a bad key`() {
        val cases = listOf(
            404 to "voice_not_found" to "ElevenLabs voice error 404 voice_not_found: The voice ID does not exist in this account. Copy the voice_id again from Voices on elevenlabs.io.",
            400 to "invalid_voice_id" to "ElevenLabs voice error 400 invalid_voice_id: The voice ID does not exist in this account. Copy the voice_id again from Voices on elevenlabs.io.",
            403 to "subscription_required" to "ElevenLabs voice error 403 subscription_required: This needs a paid ElevenLabs subscription.",
            403 to "voice_access_denied" to "ElevenLabs voice error 403 voice_access_denied: This account is not allowed to use this voice.",
            403 to "model_access_denied" to "ElevenLabs voice error 403 model_access_denied: This account is not allowed to use this model.",
            402 to "insufficient_credits" to "ElevenLabs voice error 402 insufficient_credits: Not enough balance or credits on the account.",
            429 to "concurrent_limit_exceeded" to "ElevenLabs voice error 429 concurrent_limit_exceeded: Too many requests at once for this plan. Try again shortly.",
        )
        for ((pair, expected) in cases) {
            val (status, code) = pair
            server.enqueue(MockResponse().setResponseCode(status)
                .setBody("""{"detail":{"type":"x","code":"$code","message":"m","request_id":"r"}}"""))
            assertEquals(expected, serviceMessage {
                ElevenLabsVoiceProvider("el", mockBase(), "k").synthesize(VoiceOutputRequest("hi", model = "abc"))
            })
        }
        // A plain 401 is still "check the API key".
        server.enqueue(MockResponse().setResponseCode(401).setBody("""{"detail":{"code":"invalid_api_key"}}"""))
        try {
            runBlocking { ElevenLabsVoiceProvider("el", mockBase(), "k").synthesize(VoiceOutputRequest("hi")) }
            fail()
        } catch (_: VoiceProviderException.Auth) {}
    }

    @Test
    fun `minimax error codes`() {
        val expected = mapOf(
            2054 to "MiniMax voice error 2054: The voice ID does not exist in this account. Check the ID you entered.",
            2042 to "MiniMax voice error 2042: Only the account that created this voice can use it.",
            2043 to "MiniMax voice error 2043: This model does not support this voice ID.",
            2038 to "MiniMax voice error 2038: The account has not completed real-name verification.",
            1004 to "MiniMax voice error 1004: The API key is invalid.",
            2049 to "MiniMax voice error 2049: The API key is invalid.",
            1008 to "MiniMax voice error 1008: Not enough balance or credits on the account.",
            2053 to "MiniMax voice error 2053: Not enough balance or credits on the account.",
            1002 to "MiniMax voice error 1002: rate limited",
        )
        for ((code, message) in expected) {
            server.enqueue(MockResponse().setBody("""{"base_resp":{"status_code":$code,"status_msg":"rate limited"}}"""))
            assertEquals(message, serviceMessage {
                MiniMaxVoiceProvider("mm", mockBase(), "k").synthesize(VoiceOutputRequest("hi", model = "MyVoice_2026a"))
            })
        }
    }

    // voice_pack/doubao/FINDINGS_live_tests.md: failures arrive in an HTTP 200 body
    @Test
    fun `doubao failure frames raise their code, built-in voices included`() {
        val cases = mapOf(
            """{"code":55000000,"message":"resource ID is mismatched with speaker related resource"}""" to
                "Doubao voice error 55000000: The voice does not match its resource. A cloned voice (S_…) must have finished training and belong to this account.",
            """{"code":45000000,"message":"speaker permission denied: get resource id: access denied"}""" to
                "Doubao voice error 45000000: This account is not allowed to use this voice.",
            """{"code":45000000,"message":"quota exceeded for types: concurrency"}""" to
                "Doubao voice error 45000000: Too many requests at once for this plan. Try again shortly.",
            """{"code":40402003,"message":"TTSExceededTextLimit"}""" to
                "Doubao voice error 40402003: The text is too long for one request.",
            """{"code":40000000,"message":"something else"}""" to "Doubao voice error 40000000: something else",
        )
        for ((frame, expected) in cases) {
            assertEquals(expected, serviceMessage { db.audioFromFrames(frame.toByteArray(), "seed-tts-2.0") })
        }
        // The closing frame alone is not an error (no audio -> the old parse failure).
        try {
            db.audioFromFrames("""{"code":20000000,"message":"ok","data":null}""".toByteArray(), "seed-tts-2.0")
            fail()
        } catch (e: VoiceProviderException.Parse) {}
    }

    @Test
    fun `zhipu 1214 and other error bodies`() {
        server.enqueue(MockResponse().setResponseCode(400).setBody("""{"error":{"code":"1214","message":"音色id不存在"}}"""))
        assertEquals("Zhipu voice error 1214: The voice ID does not exist in this account. Check the ID you entered.",
            serviceMessage { ZhipuVoiceProvider("zp", mockBase(), "k").synthesize(VoiceOutputRequest("hi", model = "voice_clone_x")) })
        server.enqueue(MockResponse().setResponseCode(401).setBody("""{"error":{"code":1001,"message":"Header中未收到Authentication参数"}}"""))
        assertEquals("Zhipu voice error 1001: Header中未收到Authentication参数",
            serviceMessage { ZhipuVoiceProvider("zp", mockBase(), "k").synthesize(VoiceOutputRequest("hi")) })
    }

    @Test
    fun `alibaba failure body`() {
        server.enqueue(MockResponse().setResponseCode(400).setBody("""{"code":"InvalidParameter","message":"voice not found","request_id":"r"}"""))
        assertEquals("Alibaba Bailian voice error 400 InvalidParameter: voice not found", serviceMessage {
            AlibabaVoiceProvider("ali", mockBase("/compatible-mode/v1"), "k")
                .synthesize(VoiceOutputRequest("hi", model = "cosyvoice-v2-abc-123", voice = "cosyvoice-v2-abc-123"))
        })
    }

    @Test
    fun `xunfei codes and handshake`() {
        val f = CustomVoiceProtocols::xunfeiFailure
        assertEquals("iFlytek voice error 10010: No licence for this service, or the licence is used up.", f(10010, ""))
        assertEquals("iFlytek voice error 11200: This feature is not enabled for the App ID.", f(11200, ""))
        assertEquals("iFlytek voice error 11201: The App ID has reached its daily limit.", f(11201, ""))
        assertEquals("iFlytek voice error 10313: The App ID and API key do not match.", f(10313, ""))
        for (c in listOf(10114, 26005, 26006)) assertEquals("iFlytek voice error $c: The session timed out. Try again.", f(c, ""))
        assertEquals("iFlytek voice error 10160: json bad", f(10160, "json bad"))
        assertEquals("iFlytek voice error HTTP 401: The signature was rejected. Check the API Key and API Secret.",
            CustomVoiceProtocols.xunfeiHandshakeFailure(401))
        assertEquals("iFlytek voice error HTTP 403: Rejected. Check the device clock and the IP whitelist.",
            CustomVoiceProtocols.xunfeiHandshakeFailure(403))
        assertNull(CustomVoiceProtocols.xunfeiHandshakeFailure(500))
    }

    // ── add-page hint routing ────────────────────────────────────────────────

    private fun instance(type: ProviderType, base: String?) = ProviderInstance(
        id = "p", label = "p", providerType = type, credentialType = ProviderCredential.apiKey, customBaseURL = base,
    )

    @Test
    fun `hint vendor follows the voice routing`() {
        val cases = listOf(
            instance(ProviderType.openAI, "https://api.elevenlabs.io") to CustomVoiceProtocols.Vendor.ELEVENLABS,
            instance(ProviderType.openAI, "https://api.minimaxi.com/v1") to CustomVoiceProtocols.Vendor.MINIMAX,
            instance(ProviderType.anthropic, "https://api.minimax.io/anthropic") to CustomVoiceProtocols.Vendor.MINIMAX,
            instance(ProviderType.openAI, "https://openspeech.bytedance.com") to CustomVoiceProtocols.Vendor.DOUBAO,
            instance(ProviderType.openAI, "https://dashscope.aliyuncs.com/compatible-mode/v1") to CustomVoiceProtocols.Vendor.ALIBABA,
            instance(ProviderType.openAI, "https://open.bigmodel.cn/api/paas/v4") to CustomVoiceProtocols.Vendor.ZHIPU,
            instance(ProviderType.openAI, "https://tts-api.xfyun.cn") to CustomVoiceProtocols.Vendor.XUNFEI,
            // [FEAT-261105-01]
            instance(ProviderType.openAI, "https://api.fish.audio/compat/v1") to CustomVoiceProtocols.Vendor.FISHAUDIO,
            instance(ProviderType.openAI, "https://api.openai.com/v1") to null,
            instance(ProviderType.anthropic, null) to null,
            instance(ProviderType.openRouter, "https://openrouter.ai/api") to null,
        )
        for ((inst, expected) in cases) {
            assertEquals(inst.customBaseURL, expected, VoiceProviderFactory.customVoiceVendor(inst))
        }
    }

    @Test
    fun `resources match the english source text`() {
        val res = java.io.File("src/main/res/values/strings.xml").readText()
        for (s in listOf(
            """<string name="custom_voice_error">%1${'$'}s voice error %2${'$'}s: %3${'$'}s</string>""",
            """<string name="custom_voice_reason_voice_not_found">The voice ID does not exist in this account. Check the ID you entered.</string>""",
            """<string name="custom_voice_reason_doubao_mismatch">The voice does not match its resource. A cloned voice (S_…) must have finished training and belong to this account.</string>""",
        )) assertTrue(s, res.contains(s))
        val hints = listOf("elevenlabs", "minimax", "doubao", "alibaba", "zhipu", "xunfei", "fishaudio")
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val text = java.io.File("src/main/res/$dir/strings.xml").readText()
            // 29 from FEAT-261104-05 + 4 Fish Audio strings (FEAT-261105-01)
            // + 3 DeepSeek failure reasons (FEAT-261114-09).
            assertEquals(dir, 36, Regex("""<string name="custom_voice_[a-z0-9_]+">""").findAll(text).count())
            for (h in hints) assertTrue("$dir $h", text.contains("name=\"custom_voice_hint_$h\""))
        }
    }

}
