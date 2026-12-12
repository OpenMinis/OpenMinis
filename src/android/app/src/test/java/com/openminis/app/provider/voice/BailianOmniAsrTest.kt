package com.openminis.app.provider.voice

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.LLMModel
import com.openminis.app.ui.components.PickerModalityFilter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-03] OpenMinis/OpenMinis#545 on Android (iOS fd9113ccd,
 * 081426629): a Bailian Qwen-Omni model picked for voice input is used with
 * the request its docs ask for, and realtime models are not offered for
 * transcription. iOS-only cases in CloudASRProtocolsTests, ported; the shared
 * cloud_asr_vectors.json is unchanged and still passes (CloudAsrProtocolsTest).
 */
class BailianOmniAsrTest {

    @Test
    fun `an omni model is kept, a realtime one falls back`() {
        assertEquals("qwen3.8-omni-flash", CloudAsrProtocols.bailianModel("qwen3.8-omni-flash"))
        assertEquals("qwen3-omni-flash-2025-12-01", CloudAsrProtocols.bailianModel("qwen3-omni-flash-2025-12-01"))
        assertEquals("qwen3-asr-flash", CloudAsrProtocols.bailianModel("qwen3-asr-flash"))
        for (id in listOf(
            "qwen3-asr-flash-realtime", "qwen3-omni-flash-realtime", "qwen-omni-turbo-realtime-2025-05-08",
            "qwen3-asr-flash-realtime-latest", "qwen-plus", "paraformer-realtime-v2", null,
        )) {
            assertEquals(id.toString(), CloudAsrProtocols.BAILIAN_ASR_MODEL, CloudAsrProtocols.bailianModel(id))
        }
    }

    @Test
    fun `predicates`() {
        assertTrue(CloudAsrProtocols.isBailianOmni("Qwen3.5-Omni-Plus"))
        assertFalse(CloudAsrProtocols.isBailianOmni("qwen3-omni-flash-realtime"))
        assertFalse(CloudAsrProtocols.isBailianOmni("gpt-4o-omni"))
        assertTrue(CloudAsrProtocols.isRealtimeModel("gpt-4o-realtime-preview"))
        assertTrue(CloudAsrProtocols.isRealtimeModel("qwen3-asr-flash-Realtime-latest"))
        assertFalse(CloudAsrProtocols.isRealtimeModel("qwen3-asr-flash"))
    }

    @Test
    fun `the omni body is the documented one`() {
        val body = CloudAsrProtocols.bailianOmniBody("qwen3.8-omni-flash", byteArrayOf(1, 2, 3), "zh-CN")
        assertEquals("qwen3.8-omni-flash", body.getString("model"))
        assertTrue(body.getBoolean("stream"))
        assertTrue(body.getJSONObject("stream_options").getBoolean("include_usage"))
        assertEquals("text", body.getJSONArray("modalities").getString(0))
        assertFalse("no ASR-model options", body.has("asr_options"))
        val content = body.getJSONArray("messages").getJSONObject(0).getJSONArray("content")
        val audio = content.getJSONObject(0)
        assertEquals("input_audio", audio.getString("type"))
        assertEquals("data:audio/wav;base64,AQID", audio.getJSONObject("input_audio").getString("data"))
        assertEquals("wav", audio.getJSONObject("input_audio").getString("format"))
        val text = content.getJSONObject(1)
        assertEquals("text", text.getString("type"))
        assertTrue(text.getString("text").startsWith("You are a speech-to-text transcription engine."))
        assertTrue(text.getString("text").endsWith("Language hint: zh."))
        assertTrue(CloudAsrProtocols.bailianOmniInstruction(null).endsWith("Language hint: auto."))
    }

    @Test
    fun `the ASR body is unchanged`() {
        val body = CloudAsrProtocols.bailianBody("qwen3-asr-flash", byteArrayOf(1, 2, 3), null)
        assertFalse(body.getBoolean("stream"))
        assertTrue(body.has("asr_options"))
    }

    @Test
    fun `the streamed answer is read whole`() {
        val sse = """
            data: {"choices":[{"delta":{"role":"assistant","content":""}}]}

            data: {"choices":[{"delta":{"content":"你好"}}]}
            data: {"choices":[{"delta":{"content":"，世界。"}}]}
            data: {"choices":[],"usage":{"total_tokens":12}}
            data: [DONE]
        """.trimIndent()
        assertEquals("你好，世界。", CloudAsrProtocols.bailianStreamParse(sse))
        assertNull(CloudAsrProtocols.bailianStreamParse("{\"error\":{\"message\":\"bad\"}}"))
        assertNull(CloudAsrProtocols.bailianStreamParse(""))
    }

    @Test
    fun `the provider picks the omni body for an omni model`() {
        val src = ProductionSources.read("provider/voice/VoiceProviderVendors.kt")
        val transcribe = src.substringAfter("class AlibabaVoiceProvider").substringAfter("override suspend fun transcribe(")
            .substringBefore("override fun defaultVoiceOutputModel()")
        assertTrue(transcribe.contains("if (CloudAsrProtocols.isBailianOmni(model)) {"))
        assertTrue(transcribe.contains("CloudAsrProtocols.bailianOmniBody(model, request.audioData, request.language)"))
        assertTrue(transcribe.contains("CloudAsrProtocols.bailianStreamParse(text)"))
    }

    private fun model(id: String, voiceRole: String? = null) =
        LLMModel(id = id, displayName = id, provider = "p", inputModalities = listOf("text", "audio"), voiceRole = voiceRole)

    @Test
    fun `the voice input picker leaves realtime models out`() {
        assertFalse(PickerModalityFilter.AUDIO_INPUT.matches(model("qwen3-asr-flash-realtime")))
        assertFalse(PickerModalityFilter.AUDIO_INPUT.matches(model("qwen3-omni-flash-realtime-2025-09-15", "stt")))
        assertTrue(PickerModalityFilter.AUDIO_INPUT.matches(model("qwen3-asr-flash")))
        assertTrue(PickerModalityFilter.AUDIO_INPUT.matches(model("qwen3.8-omni-flash")))
    }
}
