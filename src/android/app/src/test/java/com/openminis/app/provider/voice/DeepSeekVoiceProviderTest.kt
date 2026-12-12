package com.openminis.app.provider.voice

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.model.VoiceProviderTemplate
import com.openminis.app.data.model.isVoiceInputCandidate
import com.openminis.app.data.model.isVoiceOutputCandidate
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * [FEAT-261114-09] DeepSeek speech: `/v1/tools/tts` and `/v1/tools/asr`.
 * Expected shapes are the ones agreed for iOS, Android and Windows (the task's
 * contract, taken from DeepSeek's guides). No live account here: these pin the
 * requests this code builds and how it reads the answers.
 */
class DeepSeekVoiceProviderTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private fun deepseek(base: String = "https://api.deepseek.com/v1") = DeepSeekVoiceProvider("ds", base, "sk")
    private fun local() = DeepSeekVoiceProvider("ds", server.url("/v1").toString(), "sk")

    private fun pcm(samples: Int, value: Short = 1000): ByteArray {
        val b = ByteBuffer.allocate(samples * 2).order(ByteOrder.LITTLE_ENDIAN)
        repeat(samples) { b.putShort(value) }
        return b.array()
    }

    private fun wav(seconds: Double, rate: Int = 16_000): ByteArray =
        VoiceProvider.wrapPcm16InWav(pcm((seconds * rate).toInt()), rate)

    private fun stereoWav(frames: Int, left: Short, right: Short, rate: Int): ByteArray {
        val data = ByteBuffer.allocate(frames * 4).order(ByteOrder.LITTLE_ENDIAN)
        repeat(frames) { data.putShort(left); data.putShort(right) }
        val h = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        h.put("RIFF".toByteArray()); h.putInt(36 + frames * 4); h.put("WAVE".toByteArray())
        h.put("fmt ".toByteArray()); h.putInt(16); h.putShort(1); h.putShort(2)
        h.putInt(rate); h.putInt(rate * 4); h.putShort(4); h.putShort(16)
        h.put("data".toByteArray()); h.putInt(frames * 4)
        return h.array() + data.array()
    }

    // ── TTS ──────────────────────────────────────────────────────────────────

    @Test
    fun `snapshot speech request - text, voice_id, pcm, no server markdown filter`() {
        val req = deepseek().buildVoiceOutputRequest(VoiceOutputRequest(input = "Hello", model = "tide", voice = "tide"))
        assertEquals(
            """
            POST https://api.deepseek.com/v1/tools/tts
            Authorization=Bearer sk
            {"filter_markdown":false,"format":"pcm","text":"Hello","voice_id":"tide"}
            """.trimIndent(),
            VoiceSnapshots.of(req),
        )
    }

    @Test
    fun `the voice sent for an entry`() {
        val f = DeepSeekVoiceProtocol::voiceId
        assertEquals("stella", f("stella"))
        assertEquals("tide", f(" tide "))
        assertEquals("nothing chosen is the default voice", "stella", f(null))
        assertEquals("stella", f(""))
        assertEquals("the ASR entry is not a voice", "stella", f("deepseek-asr"))
        assertEquals("a voice added later passes through", "nova", f("nova"))
    }

    @Test
    fun `every chat base is reduced to the host`() {
        for (b in listOf(
            "https://api.deepseek.com", "https://api.deepseek.com/", "https://api.deepseek.com/v1",
            "https://api.deepseek.com/beta", "https://api.deepseek.com/anthropic", "HTTPS://API.DEEPSEEK.COM/v1/",
            "api.deepseek.com/v1",
        )) {
            val p = deepseek(b)
            assertEquals(b, "https://api.deepseek.com/v1/tools/tts", p.composedUrlString(p.voiceOutputEndpointPath()))
            assertEquals(b, "https://api.deepseek.com/v1/tools/asr", p.composedUrlString(p.voiceInputEndpointPath()))
        }
    }

    @Test
    fun `synthesis wraps the 24 kHz pcm in a wav header`() {
        val body = pcm(2400)
        server.enqueue(MockResponse().setBody(Buffer().write(body)))
        val out = runBlocking { local().synthesize(VoiceOutputRequest(input = "Hi", model = "stella", voice = "stella")) }
        assertEquals("/v1/tools/tts", server.takeRequest().path)
        val read = DeepSeekVoiceProtocol.readWav(out)!!
        assertEquals(24_000, read.sampleRate)
        assertEquals(1, read.channels)
        assertArrayEquals(body, read.data)
        // The header holds the real length, not a streaming placeholder.
        assertEquals(body.size, ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN).getInt(40))
    }

    @Test
    fun `an empty or odd-length body`() {
        server.enqueue(MockResponse().setBody(""))
        try {
            runBlocking { local().synthesize(VoiceOutputRequest(input = "Hi")) }
            fail("empty audio must not become a header-only wav")
        } catch (e: VoiceProviderException.NoAudioData) { /* expected */ }

        server.enqueue(MockResponse().setBody(Buffer().write(ByteArray(5) { 1 })))
        val out = runBlocking { local().synthesize(VoiceOutputRequest(input = "Hi")) }
        assertEquals("a cut-off last sample is dropped", 4, DeepSeekVoiceProtocol.readWav(out)!!.data.size)
    }

    // ── ASR ──────────────────────────────────────────────────────────────────

    @Test
    fun `the upload carries the file part and nothing else`() {
        val req = deepseek().buildVoiceInputRequest(
            VoiceInputRequest(audioData = wav(1.0), model = "deepseek-asr", language = "zh-CN", prompt = "names"),
        )
        assertEquals("https://api.deepseek.com/v1/tools/asr", req.url.toString())
        assertEquals("Bearer sk", req.header("Authorization"))
        val text = Buffer().also { req.body!!.writeTo(it) }.readByteString().string(Charsets.ISO_8859_1)
        assertEquals(1, Regex("Content-Disposition: form-data").findAll(text).count())
        assertTrue(text.contains("name=\"file\"; filename=\"voice.wav\""))
        for (absent in listOf("name=\"model\"", "name=\"language\"", "name=\"response_format\"", "name=\"prompt\"", "deepseek-asr")) {
            assertFalse(absent, text.contains(absent))
        }
    }

    @Test
    fun `the answer is text and duration_ms`() {
        val r = DeepSeekVoiceProtocol.parseTranscript("""{"request_id":"r1","text":"你好","duration_ms":1500}""".toByteArray())
        assertEquals("你好", r.text)
        assertEquals(1.5, r.durationSeconds!!, 1e-9)
        assertEquals("silence is an empty text, not an error", "",
            DeepSeekVoiceProtocol.parseTranscript("""{"request_id":"r","text":""}""".toByteArray()).text)
        assertNull(DeepSeekVoiceProtocol.parseTranscript("""{"text":"a"}""".toByteArray()).durationSeconds)
        for (bad in listOf("""{"request_id":"r"}""", "plain text", """{"text":null}""", "")) {
            try {
                DeepSeekVoiceProtocol.parseTranscript(bad.toByteArray())
                fail("accepted: $bad")
            } catch (e: VoiceProviderException.Parse) { /* expected */ }
        }
    }

    @Test
    fun `a wav is read, mixed to mono and brought to 16 kHz`() {
        val stereo = stereoWav(frames = 48_000, left = 1000, right = 3000, rate = 48_000)
        val read = DeepSeekVoiceProtocol.readWav(stereo)!!
        assertEquals(48_000, read.sampleRate)
        assertEquals(2, read.channels)
        val mono = DeepSeekVoiceProtocol.toMono16k(read)
        assertEquals("one second at 16 kHz", 16_000 * 2, mono.size)
        val samples = ByteBuffer.wrap(mono).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals("the channels are averaged", 2000, samples.getShort(0).toInt())
        assertEquals(2000, samples.getShort(mono.size - 2).toInt())

        // The recorder's own format goes through unchanged.
        val own = wav(1.0)
        assertArrayEquals(own, DeepSeekVoiceProtocol.uploadPieces(own).single())
    }

    @Test
    fun `audio that is not 16-bit pcm wav is sent as it is`() {
        val ogg = "OggS".toByteArray() + ByteArray(64)
        assertNull(DeepSeekVoiceProtocol.readWav(ogg))
        assertArrayEquals(ogg, DeepSeekVoiceProtocol.uploadPieces(ogg).single())
        val eightBit = wav(0.1).also { it[34] = 8 }
        assertNull(DeepSeekVoiceProtocol.readWav(eightBit))
    }

    @Test
    fun `a streamed wav with a placeholder length is read to its end`() {
        val w = wav(0.5)
        ByteBuffer.wrap(w).order(ByteOrder.LITTLE_ENDIAN).putInt(40, -1) // 0xFFFFFFFF
        assertEquals(16_000, DeepSeekVoiceProtocol.readWav(w)!!.data.size)
    }

    @Test
    fun `a long take is cut into pieces of at most 110 seconds`() {
        assertEquals(1, DeepSeekVoiceProtocol.uploadPieces(wav(110.0)).size)
        val pieces = DeepSeekVoiceProtocol.uploadPieces(wav(250.0))
        assertEquals(3, pieces.size)
        val seconds = pieces.map { DeepSeekVoiceProtocol.readWav(it)!!.data.size / 32_000.0 }
        assertEquals(listOf(110.0, 110.0, 30.0), seconds)
        assertTrue("every piece is under the 8 MiB limit", pieces.all { it.size < 8 * 1024 * 1024 })
        assertTrue(pieces.all { DeepSeekVoiceProtocol.readWav(it)!!.sampleRate == 16_000 })
    }

    @Test
    fun `pieces are transcribed in order and joined`() {
        server.enqueue(MockResponse().setBody("""{"request_id":"a","text":"hello there","duration_ms":110000}"""))
        server.enqueue(MockResponse().setBody("""{"request_id":"b","text":" general","duration_ms":10000}"""))
        val r = runBlocking { local().transcribe(VoiceInputRequest(audioData = wav(120.0))) }
        assertEquals("hello there general", r.text)
        assertEquals(120.0, r.durationSeconds!!, 1e-9)
        assertEquals(2, server.requestCount)
        assertEquals("/v1/tools/asr", server.takeRequest().path)
    }

    @Test
    fun `joining pieces by script`() {
        val j = DeepSeekVoiceProtocol::joinTranscripts
        assertEquals("今天天气不错", j(listOf("今天天气", "不错")))
        assertEquals("one two", j(listOf("one", "two")))
        assertEquals("Done. Next", j(listOf("Done.", "Next")))
        assertEquals("好的。Next", j(listOf("好的。", "Next")))
        assertEquals("OK好的", j(listOf("OK", "好的")))
        assertEquals("a b", j(listOf(" a ", "", "  ", "b")))
        assertEquals("", j(listOf("", " ")))
    }

    @Test
    fun `a failed piece fails the take - no half transcript`() {
        server.enqueue(MockResponse().setBody("""{"request_id":"a","text":"first half"}"""))
        server.enqueue(MockResponse().setResponseCode(503).setBody("busy"))
        try {
            runBlocking { local().transcribe(VoiceInputRequest(audioData = wav(120.0))) }
            fail("returned a partial transcript")
        } catch (e: VoiceProviderException.Http) {
            assertEquals(503, e.code)
        }
    }

    // ── errors ───────────────────────────────────────────────────────────────

    private fun body(message: String) = """{"error":{"message":"$message","type":"invalid_request_error"}}""".toByteArray()

    @Test
    fun `statuses the user can act on`() {
        val risk = DeepSeekVoiceProtocol.failure(400, body("Content Exists Risk"))
        assertTrue(risk is VoiceProviderException.ContentRejected)
        assertEquals("DeepSeek voice error 400: DeepSeek refused this content (content review).", risk!!.message)

        val other = DeepSeekVoiceProtocol.failure(400, body("text is required"))
        assertTrue(other is VoiceProviderException.Service)
        assertEquals("DeepSeek voice error 400: text is required", other!!.message)

        assertEquals("DeepSeek voice error 408: The audio is too long or too large for DeepSeek.",
            DeepSeekVoiceProtocol.failure(408, null)!!.message)
        assertEquals("DeepSeek voice error 413: The audio is too long or too large for DeepSeek.",
            DeepSeekVoiceProtocol.failure(413, null)!!.message)
        assertEquals("DeepSeek voice error 429: Too many requests at once or too often. Try again shortly.",
            DeepSeekVoiceProtocol.failure(429, body("rate"))!!.message)

        // Left to the existing handling: retried (5xx), or a 400 with nothing to say.
        for (status in listOf(500, 503, 504, 404)) assertNull("$status", DeepSeekVoiceProtocol.failure(status, null))
        assertNull(DeepSeekVoiceProtocol.failure(400, null))
    }

    @Test
    fun `over the wire - content review, rate limit, bad key, server busy`() {
        val p = local()
        fun speak(status: Int, text: String): Throwable {
            server.enqueue(MockResponse().setResponseCode(status).setBody(text))
            return try {
                runBlocking { p.synthesize(VoiceOutputRequest(input = "x")) }
                error("no failure for $status")
            } catch (e: VoiceProviderException) { e }
        }
        assertTrue(speak(400, String(body("Content Exists Risk"))) is VoiceProviderException.ContentRejected)
        assertTrue(speak(429, "") is VoiceProviderException.Service)
        assertTrue("401 stays check-the-key", speak(401, "") is VoiceProviderException.Auth)
        assertTrue("503 stays a retried HTTP error", speak(503, "") is VoiceProviderException.Http)

        server.enqueue(MockResponse().setResponseCode(413).setBody(""))
        try {
            runBlocking { p.transcribe(VoiceInputRequest(audioData = wav(1.0))) }
            fail("413 accepted")
        } catch (e: VoiceProviderException.Service) {
            assertTrue(e.message!!.contains("too long or too large"))
        }
    }

    @Test
    fun `read-aloud does not retry a refused text`() {
        val src = ProductionSources.read("speech/ReadAloudPlayer.kt")
        val retry = src.substringAfter("private suspend fun synthWithRetry(").substringBefore("val chunks = TtsDynamicWindow.splitForRetry(text)")
        val rejected = retry.indexOf("catch (e: com.openminis.app.provider.voice.VoiceProviderException.ContentRejected)")
        val any = retry.indexOf("catch (e: Exception)")
        assertTrue("the refusal is caught before the retrying catch", rejected in 0 until any)
        assertTrue(retry.substring(rejected, any).contains("throw e"))
    }

    // ── factory + template ───────────────────────────────────────────────────

    private fun instance(type: ProviderType, base: String?) = ProviderInstance(
        id = "p", label = "p", providerType = type, credentialType = ProviderCredential.apiKey, customBaseURL = base,
    )

    @Test
    fun `factory routes DeepSeek's own host, on both protocols`() {
        for (b in listOf("https://api.deepseek.com", "https://api.deepseek.com/v1", "https://API.DeepSeek.com/beta")) {
            for (type in listOf(ProviderType.openAI, ProviderType.openAIResponses)) {
                assertTrue("$type $b", VoiceProviderFactory.make(instance(type, b), "k") is DeepSeekVoiceProvider)
            }
        }
        val anthropic = VoiceProviderFactory.make(instance(ProviderType.anthropic, "https://api.deepseek.com/anthropic"), "k")
        assertTrue(anthropic is DeepSeekVoiceProvider)
        assertEquals("https://api.deepseek.com/v1/tools/tts", anthropic!!.composedUrlString(anthropic.voiceOutputEndpointPath()))
        assertTrue(VoiceProviderFactory.supports(instance(ProviderType.anthropic, "https://api.deepseek.com/anthropic"), "k"))
    }

    @Test
    fun `a relay with deepseek in its name is not DeepSeek`() {
        for (b in listOf("https://deepseek.relay.example/v1", "https://relay.example/deepseek/v1", "https://api.openai.com")) {
            assertFalse(b, VoiceProviderFactory.make(instance(ProviderType.openAI, b), "k") is DeepSeekVoiceProvider)
            assertNull(b, VoiceProviderTemplate.template(b)?.takeIf { it.id == "deepseek" })
        }
        assertNull(VoiceProviderFactory.make(instance(ProviderType.anthropic, "https://deepseek.relay.example/anthropic"), "k"))
    }

    @Test
    fun `the template - ids, names and modalities agreed across platforms`() {
        val t = VoiceProviderTemplate.all.last()
        assertEquals("deepseek", t.id)
        assertEquals("DeepSeek", t.name)
        assertEquals(listOf("api.deepseek.com"), t.baseURLMarkers)
        assertEquals(VoiceProviderTemplate.Capability.BOTH, t.capability)
        assertEquals(
            listOf("stella" to "stella（女声）", "tide" to "tide（男声）", "deepseek-asr" to "DeepSeek ASR"),
            t.mockModels.map { it.id to it.displayName },
        )
        assertEquals(listOf(true, true, false), t.mockModels.map { it.isVoiceOutputCandidate })
        assertEquals(listOf(false, false, true), t.mockModels.map { it.isVoiceInputCandidate })
        assertEquals("the first voice is the API's default", DeepSeekVoiceProtocol.DEFAULT_VOICE, t.mockModels.first().id)
        // No price and no promotion in the note: both go out of date.
        val note = t.note!!
        assertTrue(note.contains("by character") && note.contains("counts as 2") && note.contains("audio length"))
        assertFalse(Regex("[0-9]+(\\.[0-9]+)? ?(yuan|CNY|RMB|%)|[¥￥$]|discount|off\\b", RegexOption.IGNORE_CASE).containsMatchIn(note))
    }

    @Test
    fun `an existing DeepSeek chat instance gets the three entries`() {
        for (b in listOf("https://api.deepseek.com/v1", "https://api.deepseek.com/anthropic", "https://api.deepseek.com")) {
            val seeded = VoiceProviderTemplate.mockEntries(instance(ProviderType.openAI, b)).map { it.baseModel.id }
            assertEquals(b, listOf("stella", "tide", "deepseek-asr"), seeded)
        }
        assertTrue(VoiceProviderTemplate.mockEntries(instance(ProviderType.openAI, "https://deepseek.relay.example/v1")).isEmpty())
    }

    /** [FIX-261115-10] The host decides, not the text of the URL. */
    @Test
    fun `a relay whose url only contains the DeepSeek host name is not DeepSeek`() {
        for (b in listOf(
            "https://relay.example.com/api.deepseek.com/v1",
            "https://api.deepseek.com.relay.example.com/v1",
            "https://relay.example.com/v1?upstream=api.deepseek.com",
            "https://myapi.deepseek.com.cn/v1",
            "https://user@relay.example.com/api.deepseek.com",
            "relay.example.com/api.deepseek.com/v1",
            "", "   ", "not a url",
        )) {
            assertFalse(b, DeepSeekVoiceProvider.matches(b))
        }
        assertFalse(DeepSeekVoiceProvider.matches(null))
        for (b in listOf(
            "https://api.deepseek.com", "https://api.deepseek.com/v1", " HTTPS://API.DEEPSEEK.COM/v1/ ",
            "api.deepseek.com/v1", "https://api.deepseek.com:443/beta", "http://api.deepseek.com/anthropic",
        )) {
            assertTrue(b, DeepSeekVoiceProvider.matches(b))
        }
        // A relay keeps its own origin for anything that still asks.
        assertEquals("https://relay.example.com", DeepSeekVoiceProtocol.origin("https://relay.example.com/api.deepseek.com/v1"))
    }
}
