package com.openminis.app.sandbox.offload

import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.isVoiceInputCandidate
import com.openminis.app.data.model.isVoiceTemplateSeedShape
import com.openminis.app.provider.voice.VoiceInputRequest
import com.openminis.app.provider.voice.VoiceProvider
import org.json.JSONObject

/**
 * [FIX-261114-38] `minis-model-use run` on a dedicated speech-recognition
 * entry.
 *
 * Such an entry (DeepSeek ASR, Doubao bigmodel, Fish Transcribe, iFlytek IAT,
 * ...) is not a chat model: its vendor has a recognition endpoint of its own
 * and no chat model of that name. `run` used to send it to chat completions
 * with an `input_audio` part like an audio chat model, because the entry
 * declares audio input. DeepSeek answered that with HTTP 422 "unknown variant
 * `input_audio`" (its chat API takes text, image_url and file parts only),
 * while the same entry worked in voice input and in Quick Test, which go
 * through the voice provider.
 *
 * These entries are now transcribed by the instance's [VoiceProvider], the
 * path voice input uses, and the transcript is the run's `text`.
 */
internal object ModelUseSpeechRoute {

    /** What the result's `endpoint` field says for this route. */
    const val ENDPOINT = "speech_recognition"

    /**
     * An entry that can only turn audio into text: audio is its one input and
     * it declares no output. That is the exact shape voice templates seed for
     * recognition models, and what a recognition model added by hand has. An
     * audio CHAT model (gpt-4o-audio, Qwen-Omni) also lists text and keeps the
     * chat path, where the caller's own prompt is answered.
     */
    fun isDedicatedRecognition(model: LLMModel): Boolean =
        model.isVoiceTemplateSeedShape && model.isVoiceInputCandidate

    class Transcript(val text: String, val seconds: Double?)

    /** Every audio block of the request, in order, as one transcript. */
    suspend fun transcribe(voice: VoiceProvider, model: LLMModel, audios: List<ByteArray>): Transcript {
        val texts = ArrayList<String>(audios.size)
        var seconds = 0.0
        var timed = false
        for (audio in audios) {
            val answer = voice.transcribe(VoiceInputRequest(audioData = audio, model = model.id, resolvedModel = model))
            texts.add(answer.text.trim())
            answer.durationSeconds?.let { seconds += it; timed = true }
        }
        return Transcript(texts.filter { it.isNotEmpty() }.joinToString("\n"), if (timed) seconds else null)
    }

    fun resultBody(modelId: String, transcript: Transcript, outputPath: String?): JSONObject = JSONObject().apply {
        put("model", modelId)
        put("text", transcript.text)
        put("endpoint", ENDPOINT)
        transcript.seconds?.let { put("audio_seconds", it) }
        if (outputPath != null) put("output_file", outputPath)
    }

    fun error(code: String, message: String): JSONObject = JSONObject().put("error", code).put("message", message)

    /** A recognition entry was run with nothing to recognize. */
    fun noAudioMessage(displayName: String): String =
        "'$displayName' is a speech recognition model: it transcribes audio and cannot answer a text prompt. " +
            "Add an input_audio block to a user message " +
            "({\"type\":\"input_audio\",\"input_audio\":{\"data\":\"<base64>\",\"format\":\"wav\"}}), " +
            "or use `android-speech transcribe --engine provider --source <file>` for the Voice Input model."

    fun noAdapterMessage(displayName: String): String =
        "'$displayName' is a speech recognition model, but its provider has no speech recognition " +
            "endpoint Minis can call. Pick another model with `minis-model-use list --modality audio`."
}
