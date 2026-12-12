package com.openminis.app.sandbox.offload

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.VoiceProviderTemplate
import com.openminis.app.provider.voice.DeepSeekVoiceProtocol
import com.openminis.app.provider.voice.DeepSeekVoiceProvider
import com.openminis.app.provider.voice.VoiceProvider
import com.openminis.app.provider.voice.VoiceProviderException
import com.openminis.app.ui.components.QuickTestKind
import com.openminis.app.ui.components.applicableKinds
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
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
 * [FIX-261114-38] `minis-model-use run --model deepseek-asr` with an
 * `input_audio` block was sent to DeepSeek's chat completions and answered
 * HTTP 422 "unknown variant `input_audio`, expected one of `text`,
 * `image_url`, `file`" (device log 2026-11-14 19:28:27). A recognition entry
 * now goes to the vendor's recognition endpoint.
 */
class ModelUseSpeechRouteTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private fun seed(templateId: String, modelId: String): LLMModel =
        VoiceProviderTemplate.all.first { it.id == templateId }.mockModels.first { it.id == modelId }

    /** The reported clip's format: 22.05 kHz mono 16-bit, as espeak-ng writes it. */
    private fun clip(seconds: Double, rate: Int = 22_050): ByteArray {
        val n = (seconds * rate).toInt()
        val pcm = ByteBuffer.allocate(n * 2).order(ByteOrder.LITTLE_ENDIAN)
        repeat(n) { pcm.putShort((it % 200).toShort()) }
        return VoiceProvider.wrapPcm16InWav(pcm.array(), rate)
    }

    @Test
    fun `recognition entries are told from chat models that hear audio`() {
        val f = ModelUseSpeechRoute::isDedicatedRecognition
        assertTrue(f(seed("deepseek", "deepseek-asr")))
        assertTrue(f(seed("doubao", "bigmodel")))
        assertTrue(f(seed("fishaudio", "fish-audio/transcribe-1")))
        assertTrue(f(seed("alibaba", "qwen3-asr-flash")))
        // Voices are not recognition models.
        assertFalse(f(seed("deepseek", "stella")))
        // An audio chat model answers the caller's prompt and keeps the chat path.
        assertFalse(f(LLMModel(id = "gpt-4o-audio-preview", displayName = "a", provider = "openai",
            inputModalities = listOf("text", "audio"), outputModalities = listOf("text"))))
        assertFalse(f(LLMModel(id = "qwen-omni", displayName = "o", provider = "alibaba",
            inputModalities = listOf("text", "audio", "image"))))
        assertFalse(f(LLMModel(id = "deepseek-flash", displayName = "d", provider = "deepseek")))
    }

    @Test
    fun `the reported run reaches the recognition endpoint, not chat completions`() {
        server.enqueue(MockResponse().setBody("""{"request_id":"r","text":"你好，皮卡丘","duration_ms":6100}"""))
        val voice = DeepSeekVoiceProvider("ds", server.url("/v1").toString(), "sk")
        val t = runBlocking { ModelUseSpeechRoute.transcribe(voice, seed("deepseek", "deepseek-asr"), listOf(clip(6.1))) }
        assertEquals("你好，皮卡丘", t.text)
        assertEquals(6.1, t.seconds!!, 1e-9)

        val sent = server.takeRequest()
        assertEquals("POST", sent.method)
        assertEquals("/v1/tools/asr", sent.path)
        assertTrue(sent.getHeader("Content-Type")!!.startsWith("multipart/form-data"))
        val body = sent.body.readByteString().string(Charsets.ISO_8859_1)
        assertTrue(body.contains("name=\"file\""))
        for (absent in listOf("input_audio", "\"messages\"", "deepseek-asr", "name=\"model\"")) {
            assertFalse(absent, body.contains(absent))
        }
        // The 22.05 kHz clip went up as 16 kHz mono.
        val wavAt = body.indexOf("RIFF")
        val wav = body.substring(wavAt).toByteArray(Charsets.ISO_8859_1)
        assertEquals(16_000, DeepSeekVoiceProtocol.readWav(wav)!!.sampleRate)
    }

    @Test
    fun `several clips are one transcript, and a failed clip fails the run`() {
        server.enqueue(MockResponse().setBody("""{"request_id":"a","text":" one "}"""))
        server.enqueue(MockResponse().setBody("""{"request_id":"b","text":""}"""))
        server.enqueue(MockResponse().setBody("""{"request_id":"c","text":"three"}"""))
        val voice = DeepSeekVoiceProvider("ds", server.url("/v1").toString(), "sk")
        val model = seed("deepseek", "deepseek-asr")
        val t = runBlocking { ModelUseSpeechRoute.transcribe(voice, model, listOf(clip(1.0), clip(1.0), clip(1.0))) }
        assertEquals("one\nthree", t.text)
        assertNull("no duration reported", t.seconds)

        server.enqueue(MockResponse().setBody("""{"request_id":"a","text":"one"}"""))
        server.enqueue(MockResponse().setResponseCode(503))
        try {
            runBlocking { ModelUseSpeechRoute.transcribe(voice, model, listOf(clip(1.0), clip(1.0))) }
            fail("a partial transcript was returned")
        } catch (e: VoiceProviderException.Http) {
            assertEquals(503, e.code)
        }
    }

    @Test
    fun `the result and the messages a caller reads`() {
        val body = ModelUseSpeechRoute.resultBody("deepseek-asr", ModelUseSpeechRoute.Transcript("hi", 1.5), "/var/minis/workspace/t.txt")
        assertEquals("deepseek-asr", body.getString("model"))
        assertEquals("hi", body.getString("text"))
        assertEquals("speech_recognition", body.getString("endpoint"))
        assertEquals(1.5, body.getDouble("audio_seconds"), 1e-9)
        assertEquals("/var/minis/workspace/t.txt", body.getString("output_file"))
        val bare = ModelUseSpeechRoute.resultBody("m", ModelUseSpeechRoute.Transcript("", null), null)
        assertFalse(bare.has("audio_seconds") || bare.has("output_file"))

        val noAudio = ModelUseSpeechRoute.noAudioMessage("DeepSeek ASR")
        assertTrue(noAudio.contains("speech recognition model") && noAudio.contains("input_audio") && noAudio.contains("android-speech transcribe"))
        assertTrue(ModelUseSpeechRoute.noAdapterMessage("X").contains("no speech recognition endpoint"))
    }

    @Test
    fun `run takes the route before any chat provider is built`() {
        val src = ProductionSources.read("sandbox/offload/ModelUseOffloadHandler.kt")
        val run = src.substringAfter("private fun cmdRun(").substringBefore("private fun runSpeechRecognition(")
        val route = run.indexOf("if (ModelUseSpeechRoute.isDedicatedRecognition(entry.model)) {")
        val chat = run.indexOf("val provider = ProviderFactory.create(")
        assertTrue("the route exists and comes first", route in 0 until chat)
        val fn = src.substringAfter("private fun runSpeechRecognition(").substringBefore("private data class ImageGenConfig")
        assertTrue(fn.contains("if (audios.isEmpty()) return fail(2, \"audio_input_required\""))
        assertTrue(fn.contains("VoiceProviderFactory.make(instance, apiKey)"))
        assertFalse("never the chat path", fn.contains("sendMessage"))
        // The help says so, and no longer says multipart STT cannot be done.
        assertTrue(src.contains("SPEECH RECOGNITION models (audio is their only modality"))
        assertFalse(src.contains("For speech-to-text today, use a chat-protocol audio"))
    }

    @Test
    fun `quick test does not send a recognition entry to chat`() {
        fun kinds(m: LLMModel) = applicableKinds(ModelEntry(providerInstanceId = "p", baseModel = m))
        assertEquals(listOf(QuickTestKind.TRANSCRIPTION), kinds(seed("deepseek", "deepseek-asr")))
        assertEquals(listOf(QuickTestKind.SPEECH_OUT), kinds(seed("deepseek", "stella")))
        // A chat model with no declared modalities still gets its text test.
        assertEquals(listOf(QuickTestKind.TEXT), kinds(LLMModel(id = "deepseek-flash", displayName = "d", provider = "deepseek")))
        assertEquals(
            listOf(QuickTestKind.TRANSCRIPTION, QuickTestKind.TEXT),
            kinds(LLMModel(id = "gpt-4o-audio-preview", displayName = "a", provider = "openai",
                inputModalities = listOf("text", "audio"), outputModalities = listOf("text"))),
        )
    }
}
