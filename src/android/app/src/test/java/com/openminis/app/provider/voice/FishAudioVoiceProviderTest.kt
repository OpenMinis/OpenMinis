package com.openminis.app.provider.voice

import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.model.VoiceProviderTemplate
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/**
 * [FEAT-261105-01] Fish Audio over its OpenAI-compatible layer. Expected wire
 * shapes come from voice_pack/fishaudio/25_compat_openai.txt (the curl
 * samples) and compat_capabilities.txt; statuses from 29_errors.txt. No live
 * account: these pin the request this code builds, not Fish's acceptance.
 */
class FishAudioVoiceProviderTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private val base = "https://api.fish.audio/compat/v1"
    private fun fish(b: String = base) = FishAudioVoiceProvider("fa", b, "fk")

    private fun speech(model: String?, voice: String? = model, b: String = base, format: VoiceOutputFormat = VoiceOutputFormat.MP3) =
        fish(b).buildVoiceOutputRequest(VoiceOutputRequest(input = "Hello from Fish Audio!", model = model, voice = voice, responseFormat = format))

    // ── TTS request snapshots ────────────────────────────────────────────────

    @Test
    fun `snapshot model entry - voice is sent as an empty string`() {
        assertEquals(
            """
            POST https://api.fish.audio/compat/v1/audio/speech
            Authorization=Bearer fk
            {"input":"Hello from Fish Audio!","model":"fish-audio/s2.1-pro-free","response_format":"mp3","voice":""}
            """.trimIndent(),
            VoiceSnapshots.of(speech("fish-audio/s2.1-pro-free")),
        )
        // The raw body really carries the key, not a dropped field.
        val buf = Buffer().also { speech("fish-audio/s2.1-pro")!!.body!!.writeTo(it) }
        assertTrue(buf.readUtf8().contains("\"voice\":\"\""))
    }

    @Test
    fun `snapshot pasted voice id - default free model, id as the voice`() {
        assertEquals(
            """
            POST https://api.fish.audio/compat/v1/audio/speech
            Authorization=Bearer fk
            {"input":"Hello from Fish Audio!","model":"fish-audio/s2.1-pro-free","response_format":"mp3","voice":"9a9cf47702da476aa4629e2506d4a857"}
            """.trimIndent(),
            VoiceSnapshots.of(speech("9a9cf47702da476aa4629e2506d4a857")),
        )
    }

    @Test
    fun `entry split - models, aliases, voice ids`() {
        val f = CustomVoiceProtocols::fishSpeechModelAndVoice
        assertEquals("fish-audio/s2.1-pro-free" to "", f("fish-audio/s2.1-pro-free", "fish-audio/s2.1-pro-free"))
        assertEquals("fish-audio/s2.1-pro" to "", f("fish-audio/s2.1-pro", "fish-audio/s2.1-pro"))
        // OpenAI aliases of s2.1-pro are models, never sent as a voice.
        for (alias in listOf("tts-1", "tts-1-hd", "gpt-4o-mini-tts", "whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe")) {
            assertEquals(alias, alias to "", f(alias, alias))
        }
        assertEquals("fish-audio/s2.1-pro-free" to "9a9cf47702da476aa4629e2506d4a857",
            f("9a9cf47702da476aa4629e2506d4a857", "9a9cf47702da476aa4629e2506d4a857"))
        assertEquals("pasted id is trimmed", "fish-audio/s2.1-pro-free" to "abc", f(" abc ", " abc "))
        // Nothing chosen: free model, model default voice.
        assertEquals("fish-audio/s2.1-pro-free" to "", f(null, null))
        // A model entry with a separately chosen voice keeps that voice.
        assertEquals("fish-audio/s2.1-pro" to "v1", f("fish-audio/s2.1-pro", "v1"))
        assertTrue(CustomVoiceProtocols.fishIsModelId("Fish-Audio/S2.1-Pro"))
        assertFalse(CustomVoiceProtocols.fishIsModelId("nova"))
    }

    @Test
    fun `aac is refused by fish so mp3 is asked instead, others pass`() {
        assertTrue(VoiceSnapshots.of(speech("tts-1", format = VoiceOutputFormat.AAC)).contains("\"response_format\":\"mp3\""))
        assertTrue(VoiceSnapshots.of(speech("tts-1", format = VoiceOutputFormat.OPUS)).contains("\"response_format\":\"opus\""))
        assertTrue(VoiceSnapshots.of(speech("tts-1", format = VoiceOutputFormat.WAV)).contains("\"response_format\":\"wav\""))
    }

    @Test
    fun `speed is passed as on OpenAI`() {
        val req = fish().buildVoiceOutputRequest(VoiceOutputRequest(input = "x", model = "tts-1", voice = "tts-1", speed = 1.1f))
        assertTrue(VoiceSnapshots.of(req).contains("\"speed\":1.1"))
    }

    // ── paths: never /v1/v1 ──────────────────────────────────────────────────

    @Test
    fun `every documented or edited base reaches the compat paths`() {
        val cases = mapOf(
            "https://api.fish.audio/compat/v1" to "https://api.fish.audio/compat/v1",
            "https://api.fish.audio/compat/v1/" to "https://api.fish.audio/compat/v1",
            "https://api.fish.audio/compat/api/v1" to "https://api.fish.audio/compat/api/v1",
            "https://api.fish.audio/compat/openai/v1" to "https://api.fish.audio/compat/openai/v1",
            "https://api.fish.audio" to "https://api.fish.audio/compat/v1",
            "https://api.fish.audio/" to "https://api.fish.audio/compat/v1",
            "https://api.fish.audio/compat" to "https://api.fish.audio/compat/v1",
            // The native API path has no /audio/speech: the compat layer on the same host.
            "https://api.fish.audio/v1" to "https://api.fish.audio/compat/v1",
            "http://localhost:8080/fish.audio" to "http://localhost:8080/compat/v1",
        )
        for ((b, expected) in cases) {
            val p = fish(b)
            assertEquals(b, "$expected/audio/speech", p.composedUrlString(p.voiceOutputEndpointPath()))
            assertEquals(b, "$expected/audio/transcriptions", p.composedUrlString(p.voiceInputEndpointPath()))
        }
    }

    // ── ASR ──────────────────────────────────────────────────────────────────

    @Test
    fun `asr multipart fields`() {
        val req = fish().buildVoiceInputRequest(VoiceInputRequest(audioData = ByteArray(4), model = null, language = "zh-CN"))
        assertEquals("https://api.fish.audio/compat/v1/audio/transcriptions", req.url.toString())
        assertEquals("Bearer fk", req.header("Authorization"))
        val body = Buffer().also { req.body!!.writeTo(it) }.readUtf8()
        fun field(name: String) = Regex("""name="$name"\r\n(?:[^\r\n]+\r\n)*?\r\n([^\r\n]*)""").find(body)?.groupValues?.get(1)
        assertEquals("fish-audio/transcribe-1", field("model"))
        assertEquals("json", field("response_format"))
        assertEquals("zh", field("language"))
        assertTrue(body.contains("name=\"file\"; filename=\"voice.wav\""))
        // A chosen entry passes through; a blank one falls back.
        val chosen = Buffer().also {
            fish().buildVoiceInputRequest(VoiceInputRequest(audioData = ByteArray(4), model = "whisper-1")).body!!.writeTo(it)
        }.readUtf8()
        assertTrue(chosen.contains("whisper-1"))
        val blank = Buffer().also {
            fish().buildVoiceInputRequest(VoiceInputRequest(audioData = ByteArray(4), model = " ")).body!!.writeTo(it)
        }.readUtf8()
        assertTrue(blank.contains("fish-audio/transcribe-1"))
    }

    // ── errors ───────────────────────────────────────────────────────────────

    private fun compatError(status: Int, message: String, type: String = "provider_error") =
        """{"error":{"code":$status,"message":"$message","type":"$type","metadata":{"provider_name":"fish-audio"}}}"""

    private fun serviceMessage(block: suspend () -> Unit): String {
        try {
            runBlocking { block() }
        } catch (e: VoiceProviderException.Service) {
            return e.message!!
        }
        fail("expected VoiceProviderException.Service")
        throw IllegalStateException()
    }

    @Test
    fun `speech errors are worded per status over the wire`() {
        val p = FishAudioVoiceProvider("fa", server.url("/compat/v1").toString(), "fk")
        val cases = listOf(
            Triple(402, compatError(402, "Insufficient balance"),
                "Fish Audio voice error 402: This model has no credit on the account. Use fish-audio/s2.1-pro-free, or add API credit on fish.audio."),
            Triple(400, compatError(400, "Voice not found", "invalid_request_error"),
                "Fish Audio voice error 400: The voice ID is invalid. Check the ID you entered; preset names such as nova cannot be used."),
            Triple(401, compatError(401, "Invalid Token"), "Fish Audio voice error 401: The API key is invalid."),
            Triple(429, compatError(429, "Too many requests", "rate_limit_error"),
                "Fish Audio voice error 429: Too many requests at once (the Starter tier allows 5). Try again shortly."),
        )
        for ((status, body, expected) in cases) {
            server.enqueue(MockResponse().setResponseCode(status).setBody(body))
            assertEquals(expected, serviceMessage { p.synthesize(VoiceOutputRequest(input = "x", model = "abc", voice = "abc")) })
            val rec = server.takeRequest()
            assertEquals("/compat/v1/audio/speech", rec.path)
        }
        assertEquals(4, server.requestCount) // one request per call: nothing is retried
    }

    @Test
    fun `native error shape and asr statuses`() {
        // The native envelope {"message","status"} (29_errors.txt) words the same: the status decides.
        assertEquals("Fish Audio voice error 400: The voice ID is invalid. Check the ID you entered; preset names such as nova cannot be used.",
            CustomVoiceProtocols.fishFailure(400, """{"message":"Invalid voice","status":400}""".toByteArray(), speech = true))
        assertEquals("Fish Audio voice error 400: The voice ID is invalid. Check the ID you entered; preset names such as nova cannot be used.", CustomVoiceProtocols.fishFailure(400, null, speech = true))
        assertEquals("Fish Audio voice error 402: This model has no credit on the account. Use fish-audio/s2.1-pro-free, or add API credit on fish.audio.", CustomVoiceProtocols.fishFailure(402, null, speech = false))
        // ASR 400 is not about a voice: keep the generic message.
        assertNull(CustomVoiceProtocols.fishFailure(400, null, speech = false))
        // Undocumented-here statuses keep the existing handling.
        for (s in listOf(403, 404, 500, 503)) assertNull("$s", CustomVoiceProtocols.fishFailure(s, null, speech = true))
        // 403 stays an auth failure, as for every other vendor.
        assertTrue(fish().isAuthFailure(403, null))
        assertFalse(fish().isAuthFailure(401, null))
    }

    @Test
    fun `asr 402 over the wire`() {
        val p = FishAudioVoiceProvider("fa", server.url("/compat/v1").toString(), "fk")
        server.enqueue(MockResponse().setResponseCode(402).setBody(compatError(402, "No credit")))
        assertEquals("Fish Audio voice error 402: This model has no credit on the account. Use fish-audio/s2.1-pro-free, or add API credit on fish.audio.",
            serviceMessage { p.transcribe(VoiceInputRequest(audioData = ByteArray(4))) })
        assertEquals("/compat/v1/audio/transcriptions", server.takeRequest().path)
    }

    // ── factory + template ───────────────────────────────────────────────────

    private fun instance(type: ProviderType, base: String?) = ProviderInstance(
        id = "p", label = "p", providerType = type, credentialType = ProviderCredential.apiKey, customBaseURL = base,
    )

    @Test
    fun `factory routes fish bases only`() {
        for (b in listOf("https://api.fish.audio/compat/v1", "https://api.fish.audio", "HTTPS://API.FISH.AUDIO/compat/v1")) {
            val p = VoiceProviderFactory.make(instance(ProviderType.openAI, b), "k")
            assertTrue(b, p is FishAudioVoiceProvider)
            assertTrue(b, p!!.supportsVoiceInput && p.supportsVoiceOutput)
        }
        assertTrue(VoiceProviderFactory.make(instance(ProviderType.openAIResponses, base), "k") is FishAudioVoiceProvider)
        // Neighbours are unchanged.
        assertEquals(VoiceProvider::class, VoiceProviderFactory.make(instance(ProviderType.openAI, "https://api.openai.com/v1"), "k")!!::class)
        assertTrue(VoiceProviderFactory.make(instance(ProviderType.openAI, "https://api.elevenlabs.io"), "k") is ElevenLabsVoiceProvider)
        assertTrue(VoiceProviderFactory.make(instance(ProviderType.openAI, "https://api.groq.com/openai/v1"), "k") is GroqVoiceProvider)
        assertEquals(VoiceProvider::class, VoiceProviderFactory.make(instance(ProviderType.openAI, "https://fishaudio.example.com/v1"), "k")!!::class)
        assertEquals(CustomVoiceProtocols.Vendor.FISHAUDIO, VoiceProviderFactory.customVoiceVendor(instance(ProviderType.openAI, base)))
    }

    @Test
    fun `template prefill, appendV1 off, three entries, no preset voice`() {
        val t = VoiceProviderTemplate.all.single { it.id == "fishaudio" }
        assertEquals("Fish Audio", t.name)
        assertEquals(ProviderType.openAI, t.providerType)
        assertEquals("https://api.fish.audio/compat/v1", t.baseURL)
        assertFalse(t.appendV1)
        assertEquals(VoiceProviderTemplate.Capability.BOTH, t.capability)
        assertEquals(listOf("fish.audio"), t.baseURLMarkers)
        assertEquals(
            listOf(
                Triple("fish-audio/s2.1-pro-free", "Fish S2.1 Pro (Free)", "tts"),
                Triple("fish-audio/s2.1-pro", "Fish S2.1 Pro", "tts"),
                Triple("fish-audio/transcribe-1", "Fish Transcribe-1 (ASR)", "asr"),
            ),
            t.mockModels.map {
                Triple(it.id, it.displayName, if (it.outputModalities?.contains("audio") == true) "tts" else "asr")
            },
        )
        // Every seeded entry is a model, so none is ever sent as a voice id.
        assertTrue(t.mockModels.all { CustomVoiceProtocols.fishIsModelId(it.id) })
        assertTrue(t.note!!.contains("fish-audio/s2.1-pro-free"))
        assertEquals(t, VoiceProviderTemplate.template("https://api.fish.audio"))
        // The seeded ASR entry is not routed to chat-based ASR ("fish-audio" contains "audio").
        assertFalse(fish().usesChatBasedASR(t.mockModels.last()))
    }
}
