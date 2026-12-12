package com.openminis.app.provider.voice

import okhttp3.Request

/**
 * [FEAT-261105-01] Fish Audio through its OpenAI-compatible layer
 * (`https://api.fish.audio/compat/v1`, voice_pack/fishaudio/25_compat_openai.txt).
 *
 * The wire shape is the base class's: `POST {base}/audio/speech` with
 * `{model, input, voice, response_format, speed}` and multipart
 * `POST {base}/audio/transcriptions`, Bearer auth. This subclass only changes
 * the defaults, decides what goes in `model` and `voice`, and words Fish's
 * error statuses. The base class is not touched.
 *
 * Read-aloud and Quick Test send the selected entry id as both `model` and
 * `voice`. Fish takes a Fish voice id in `voice` and refuses a model name
 * there (400), so [CustomVoiceProtocols.fishSpeechModelAndVoice] splits them: a model
 * entry sends `voice: ""` (the model's default voice), any other entry is a
 * pasted voice id and is synthesized by the free default model.
 */
class FishAudioVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    /**
     * The template base already ends in `/compat/v1`, which the base class's
     * [composedUrlString] joins with `/v1/audio/...` without doubling the `/v1`.
     * A base edited down to the bare host (or `/compat`) still names Fish but
     * would reach the native API, which has no `/v1/audio/speech`; it is
     * pointed at the compatible layer. Any other path is kept as typed.
     */
    override fun effectiveBaseURL(): String = CustomVoiceProtocols.fishCompatBase(super.effectiveBaseURL())

    override fun defaultVoiceInputModel(): String = CustomVoiceProtocols.FISH_DEFAULT_ASR_MODEL
    override fun defaultVoiceOutputModel(): String = CustomVoiceProtocols.FISH_DEFAULT_TTS_MODEL
    override fun defaultVoiceOutputVoice(): String = ""

    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        val (model, voice) = CustomVoiceProtocols.fishSpeechModelAndVoice(request.model, request.voice)
        return super.buildVoiceOutputRequest(
            request.copy(
                model = model,
                voice = voice,
                responseFormat = CustomVoiceProtocols.fishOutputFormat(request.responseFormat),
            ),
        )
    }

    override fun buildVoiceInputRequest(request: VoiceInputRequest): Request =
        super.buildVoiceInputRequest(request.copy(model = CustomVoiceProtocols.fishAsrModel(request.model)))

    /** Fish's own wording for the statuses it documents; others keep the base handling. */
    override fun isAuthFailure(code: Int, body: ByteArray?): Boolean {
        if (CustomVoiceProtocols.fishFailure(code, body, speech = true) != null) return false
        return super.isAuthFailure(code, body)
    }

    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray = try {
        super.synthesize(request)
    } catch (e: VoiceProviderException.Http) {
        throw CustomVoiceProtocols.fishFailure(e.code, e.body, speech = true)?.let { VoiceProviderException.Service(it) } ?: e
    }

    override suspend fun transcribe(request: VoiceInputRequest): VoiceInputResponse = try {
        super.transcribe(request)
    } catch (e: VoiceProviderException.Http) {
        throw CustomVoiceProtocols.fishFailure(e.code, e.body, speech = false)?.let { VoiceProviderException.Service(it) } ?: e
    }

    companion object {
        /** Factory routing: any base URL on fish.audio (case-insensitive). */
        fun matches(base: String?): Boolean = base?.lowercase()?.contains(CustomVoiceProtocols.FISH_MARKER) == true
    }
}
