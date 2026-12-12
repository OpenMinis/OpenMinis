package com.openminis.app.provider.voice

import android.util.Base64
import android.util.Log
import com.openminis.app.data.model.hasAudioOutput
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * [T-android-provider-voice] Vendor subclasses — Android port of iOS
 * VoiceProvider+Vendors.swift. Each vendor overrides only what differs from
 * the OpenAI-compatible base: default model names, endpoint paths, request
 * bodies, response envelopes, or auth.
 */

// -- Groq (ASR only, OpenAI-compatible, only the default model differs) -------

class GroqVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {
    override val supportsVoiceOutput: Boolean get() = false
    override fun defaultVoiceInputModel() = "whisper-large-v3-turbo"
}

// -- Alibaba Bailian (OpenAI-compatible TTS; ASR on chat completions) ---------

class AlibabaVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {
    override fun defaultVoiceInputModel() = CloudAsrProtocols.BAILIAN_ASR_MODEL

    /**
     * [FIX-261022-06, OpenMinis#469] The compatible mode has no
     * /audio/transcriptions (404); its ASR is qwen3-asr-flash on
     * /chat/completions with the clip in an `input_audio` part. The old
     * default, paraformer-realtime-v2, is WebSocket-only.
     */
    override suspend fun transcribe(request: VoiceInputRequest): VoiceInputResponse {
        val model = CloudAsrProtocols.bailianModel(request.model)
        // [PAR-261111-03, OpenMinis#545] A Qwen-Omni model the user picked is
        // used, not swapped for qwen3-asr-flash: its own request (data URL +
        // format, the transcription instruction, streamed), read back whole.
        if (CloudAsrProtocols.isBailianOmni(model)) {
            val omni = Request.Builder()
                .url(composedUrlString("/v1/chat/completions"))
                .post(
                    CloudAsrProtocols.bailianOmniBody(model, request.audioData, request.language).toString()
                        .toRequestBody("application/json".toMediaType()),
                )
            applyVoiceAuth(omni)
            val text = String(executeRequest(omni.build()), Charsets.UTF_8)
            val transcript = CloudAsrProtocols.bailianStreamParse(text)
                ?: CloudAsrProtocols.bailianParse(text)?.first
                ?: throw VoiceProviderException.Parse("Unexpected Bailian Omni response format")
            return VoiceInputResponse(text = transcript, language = request.language, durationSeconds = null)
        }
        val body = CloudAsrProtocols.bailianBody(model, request.audioData, request.language)
        val builder = Request.Builder()
            .url(composedUrlString("/v1/chat/completions"))
            .post(body.toString().toRequestBody("application/json".toMediaType()))
        applyVoiceAuth(builder)
        val data = executeRequest(builder.build())
        val (text, seconds) = CloudAsrProtocols.bailianParse(String(data, Charsets.UTF_8))
            ?: throw VoiceProviderException.Parse("Unexpected Bailian ASR response format")
        return VoiceInputResponse(text = text, language = request.language, durationSeconds = seconds)
    }
    override fun defaultVoiceOutputModel() = "cosyvoice-v2"
    override fun defaultVoiceOutputVoice() = "longxiaochun"

    // -- [FEAT-261104-05] Cloned voices ---------------------------------------
    //
    // The compatible mode's /audio/speech is not documented for cloned voices,
    // so a cloned voice id (`{target_model}-{prefix}-{unique}`) goes to the
    // native SpeechSynthesizer with the model it was created for. Every other
    // id keeps the compatible-mode request, unchanged.

    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val voiceId = listOfNotNull(request.voice, request.model)
            .firstOrNull { CustomVoiceProtocols.alibabaCloneTargetModel(it) != null }
            ?: return super.synthesize(request)
        val target = CustomVoiceProtocols.alibabaCloneTargetModel(voiceId)!!
        return synthesizeClonedVoice(
            text = request.input, voiceId = voiceId, model = target,
            format = CustomVoiceProtocols.alibabaFormat(request.responseFormat.wireValue),
        )
    }

    private suspend fun synthesizeClonedVoice(text: String, voiceId: String, model: String, format: String): ByteArray {
        val url = CustomVoiceProtocols.alibabaSynthesizerURL(effectiveBaseURL())
            ?: throw VoiceProviderException.Parse("Invalid Bailian base URL")
        val builder = Request.Builder()
            .url(url)
            .post(
                CustomVoiceProtocols.alibabaSynthesizerBody(model, voiceId, text, format).toString()
                    .toRequestBody("application/json".toMediaType()),
            )
        applyVoiceAuth(builder)
        Log.i("BailianTTS", "cloned voice: SpeechSynthesizer model=$model host=${url.substringAfter("://").substringBefore('/')}")
        return withContext(Dispatchers.IO) {
            val audioUrl = httpClient.newCall(builder.build()).execute().use { response ->
                val body = response.body?.bytes()
                if (!response.isSuccessful) {
                    Log.e("BailianTTS", "SpeechSynthesizer failed: HTTP ${response.code}")
                    CustomVoiceProtocols.alibabaFailure(response.code, body)?.let { throw VoiceProviderException.Service(it) }
                    if (isAuthFailure(response.code, body)) throw VoiceProviderException.Auth()
                    throw VoiceProviderException.Http(response.code, body)
                }
                CustomVoiceProtocols.alibabaAudioURL(body ?: ByteArray(0))
                    ?: CustomVoiceProtocols.alibabaFailure(response.code, body)?.let { throw VoiceProviderException.Service(it) }
                    ?: throw VoiceProviderException.Parse("Bailian SpeechSynthesizer: no output.audio.url")
            }
            // The audio itself is at a temporary (24 h) URL; no key is sent there.
            httpClient.newCall(Request.Builder().url(audioUrl).get().build()).execute().use { response ->
                val audio = response.body?.bytes()
                if (!response.isSuccessful || audio == null || audio.isEmpty()) {
                    Log.e("BailianTTS", "audio download failed: HTTP ${response.code}")
                    throw VoiceProviderException.Http(response.code, null)
                }
                audio
            }
        }
    }
}

// -- Zhipu / BigModel (OpenAI-shaped voice under /api/paas/v4) ----------------

/**
 * [T-android-zhipu-tts] Zhipu (open.bigmodel.cn, international api.z.ai).
 *
 * Reported (OPPO PEHM00, model entry `glm-tts`): read-aloud was silent. With no
 * Zhipu adapter the instance fell to the generic [VoiceProvider], which joins
 * the configured chat base `https://open.bigmodel.cn/api/paas/v4` with the
 * OpenAI path `/v1/audio/speech` — `…/api/paas/v4/v1/audio/speech`, a 404
 * ([composedUrlString] only folds a base ending in /v1–/v3). Read-aloud then
 * fell back to the system engine, which was itself unusable on that device
 * (see [T-android-tts-engine-visibility] in the manifest).
 *
 * UNVERIFIED — written without a Zhipu key; confirm each point with a real key
 * before relying on it:
 *   - endpoint `POST {origin}/api/paas/v4/audio/speech`, OpenAI-shaped body
 *     (model / input / voice / response_format), Bearer auth;
 *   - model id: [FEAT-261104-05] always `glm-tts`, the only value the docs
 *     allow (voice_pack/zhipu/02_文本转语音API.txt); it was `cogtts` here;
 *   - voice ids (`tongtong` as the default); an entry id that is not a
 *     `glm-tts…` model is a cloned voice and is sent as the voice verbatim
 *     (cloned ids have no documented shape);
 *   - response formats: `wav` / `pcm` only (documented), so WAV is always
 *     requested. WAV rather than PCM because the players hand the bytes to
 *     MediaPlayer, which needs a container; raw PCM would not play;
 *   - ASR at `/api/paas/v4/audio/transcriptions` with model `glm-asr`
 *     (OpenAI multipart). Kept enabled on that guess rather than switched off:
 *     the previous generic route 404'd anyway, so a wrong guess costs nothing
 *     that worked before.
 */
class ZhipuVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    /**
     * Origin only (scheme + host [+ port]): users configure the CHAT base,
     * whose path varies (`/api/paas/v4`, `/api/coding/paas/v4`, `/v4` …), and
     * trimming suffixes off it mangles the variants. The voice paths below are
     * absolute from the origin.
     */
    override fun effectiveBaseURL(): String {
        val url = super.effectiveBaseURL().toHttpUrlOrNull() ?: return DEFAULT_ORIGIN
        val port = if (url.port == HttpUrl.defaultPort(url.scheme)) "" else ":${url.port}"
        return "${url.scheme}://${url.host}$port"
    }

    override fun voiceOutputEndpointPath() = "/api/paas/v4/audio/speech"
    override fun voiceInputEndpointPath() = "/api/paas/v4/audio/transcriptions"
    override fun defaultVoiceOutputModel() = CustomVoiceProtocols.ZHIPU_MODEL
    override fun defaultVoiceOutputVoice() = CustomVoiceProtocols.ZHIPU_DEFAULT_VOICE
    override fun defaultVoiceInputModel() = "glm-asr"

    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        // Read-aloud and Quick Test pass the MODEL id as `voice` (model entries
        // double as voices, [T-voice-minimax-quicktest-2054]): the glm-tts model
        // entry falls back to the default voice, and any other entry id is a
        // cloned voice ([FEAT-261104-05], same rule as iOS).
        val (model, voice) = CustomVoiceProtocols.zhipuModelAndVoice(request.model, request.voice)
        return super.buildVoiceOutputRequest(
            request.copy(model = model, voice = voice, responseFormat = VoiceOutputFormat.WAV),
        )
    }

    /** [FEAT-261104-05] A 401/403 carrying Zhipu's own error code keeps its message. */
    override fun isAuthFailure(code: Int, body: ByteArray?): Boolean {
        if (CustomVoiceProtocols.zhipuFailure(body) != null) return false
        return super.isAuthFailure(code, body)
    }

    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray = try {
        executeRequest(buildVoiceOutputRequest(request))   // WAV bytes
    } catch (e: VoiceProviderException.Http) {
        // [FEAT-261104-05] `{"error":{"code","message"}}`, e.g. 1214 unknown voice.
        throw CustomVoiceProtocols.zhipuFailure(e.body)?.let { VoiceProviderException.Service(it) } ?: e
    }

    companion object {
        const val DEFAULT_ORIGIN = "https://open.bigmodel.cn"

        /** Base URLs routed here by [VoiceProviderFactory]. */
        fun matches(normalizedBase: String): Boolean =
            normalizedBase.contains("open.bigmodel.cn") ||
                normalizedBase.contains("api.z.ai") ||
                normalizedBase.contains("zhipu")
    }
}

// -- xAI (ASR endpoint path differs: /v1/stt) ---------------------------------

class XAIVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {
    override fun voiceInputEndpointPath() = "/v1/stt"
    override fun defaultVoiceInputModel() = "grok-stt"
    override fun defaultVoiceOutputModel() = "grok-tts-1"
    override fun defaultVoiceOutputVoice() = "eve"
}

// -- MiniMax (TTS only, distinct body, base64-nested response) ----------------

class MiniMaxVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    override val supportsVoiceInput: Boolean get() = false

    /**
     * [T-voice-minimax-tts-404] MiniMax's NATIVE TTS endpoint (/v1/t2a_v2)
     * lives at the API host ROOT — not under the /anthropic chat-proxy path
     * users configure for chat. Strip trailing /v1 and /anthropic segments.
     */
    override fun effectiveBaseURL(): String {
        var base = super.effectiveBaseURL().trimEnd('/')
        for (suffix in listOf("/v1", "/anthropic")) {
            if (base.endsWith(suffix)) base = base.dropLast(suffix.length)
        }
        return base.trimEnd('/')
    }

    override fun voiceOutputEndpointPath() = "/v1/t2a_v2"
    override fun defaultVoiceOutputModel() = "speech-2.8-hd"
    override fun defaultVoiceOutputVoice() = "female-shaonv"

    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        val url = composedUrlString(voiceOutputEndpointPath())
        // MiniMax-specific shape: speed becomes an integer 0~200.
        val speedInt = ((request.speed ?: 1.0f) * 100).toInt()
        // [T-voice-minimax-quicktest-2054] The picker (where model entries
        // double as voices) passes the MODEL id in `voice`. MiniMax voice ids
        // are a SEPARATE namespace, so sending the model id as voice_id fails
        // with 2054 "voice id not exist" — which is exactly what Quick Test hit
        // on speech-2.8-hd / -turbo while iOS passed. Treat voice == model as
        // "no voice selected" and fall back to the default. Port of the iOS
        // guard in VoiceProvider+Vendors.swift.
        // [FEAT-261104-05] A custom voice entry: its id is the voice_id and
        // read-aloud sends it as the model too. Any entry id that is not a
        // `speech-…` model is such a voice, so it goes in voice_setting and the
        // default model synthesizes it. Model ids keep the path above as is.
        val customVoice = CustomVoiceProtocols.miniMaxCustomVoiceId(request.model)
        val requestedVoice = customVoice ?: if (request.voice == request.model) null else request.voice
        val body = JSONObject().apply {
            put("model", if (customVoice != null) defaultVoiceOutputModel() else request.model ?: defaultVoiceOutputModel())
            put("text", request.input)
            put("stream", false)
            put(
                "voice_setting",
                JSONObject()
                    .put("voice_id", requestedVoice ?: defaultVoiceOutputVoice())
                    .put("speed", speedInt)
                    .put("vol", 100)
                    .put("pitch", 0),
            )
            put(
                "audio_setting",
                JSONObject()
                    .put("sample_rate", 32000)
                    .put("bitrate", 128000)
                    .put("format", request.responseFormat.wireValue),
            )
        }
        val builder = Request.Builder()
            .url(url)
            .post(body.toString().toRequestBody("application/json".toMediaType()))
        applyVoiceAuth(builder)
        return builder.build()
    }

    // Response: { "audio": { "audio": "base64..." }, "base_resp": { status_code, status_msg } }
    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val raw = executeRequest(buildVoiceOutputRequest(request))
        val json = runCatching { JSONObject(String(raw, Charsets.UTF_8)) }.getOrNull()
        // Surface MiniMax's own error (base_resp) instead of a generic parse
        // failure — on failure t2a_v2 returns NO audio, only base_resp.
        json?.optJSONObject("base_resp")?.let { base ->
            val code = base.optInt("status_code", 0)
            if (code != 0) {
                // [FEAT-261104-05] Named reasons for the codes a custom voice_id
                // meets (2054 / 2042 / 2043 / 2038, key, balance).
                throw VoiceProviderException.Service(
                    CustomVoiceProtocols.miniMaxFailure(code, base.optString("status_msg").ifBlank { "" }),
                )
            }
        }
        // [T-voice-minimax-quicktest-2054] Current t2a_v2 (api.minimaxi.com,
        // verified on iOS 2026-07-24) nests HEX-encoded audio at `data.audio`;
        // older deployments returned base64 at `audio.audio`. Android only knew
        // the legacy shape, so even a request that succeeded upstream would
        // have failed to parse. Try hex first, then base64, matching iOS.
        json?.optJSONObject("data")?.optString("audio")?.takeIf { it.isNotEmpty() }?.let { enc ->
            decodeHex(enc)?.let { return it }
            runCatching { Base64.decode(enc, Base64.DEFAULT) }.getOrNull()?.let { return it }
            throw VoiceProviderException.Parse("MiniMax TTS: data.audio is neither hex nor base64")
        }
        val b64 = json?.optJSONObject("audio")?.optString("audio")
            ?.takeIf { it.isNotEmpty() }
            ?: throw VoiceProviderException.Parse("Unexpected MiniMax TTS response format")
        return runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull()
            ?: throw VoiceProviderException.Parse("Unexpected MiniMax TTS response format")
    }

    /** Hex string → bytes, or null when the string isn't valid hex. */
    private fun decodeHex(s: String): ByteArray? {
        if (s.length % 2 != 0 || s.isEmpty()) return null
        val out = ByteArray(s.length / 2)
        for (i in out.indices) {
            val hi = Character.digit(s[i * 2], 16)
            val lo = Character.digit(s[i * 2 + 1], 16)
            if (hi < 0 || lo < 0) return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }
}

// -- Doubao / Volcano (TTS + ASR, X-Api-Key auth, distinct formats) -----------

class DoubaoVoiceProvider(providerId: String, apiKey: String?) :
    VoiceProvider(providerId, "https://openspeech.bytedance.com", apiKey) {

    override fun applyVoiceAuth(builder: Request.Builder) {
        val key = apiKey?.takeIf { it.isNotEmpty() } ?: return
        builder.header("X-Api-Key", key)
    }

    // TTS (v3 unidirectional streaming) ---------------------------------------

    override fun voiceOutputEndpointPath() = "/api/v3/tts/unidirectional"
    override fun defaultVoiceInputModel() = "bigmodel"
    override fun defaultVoiceOutputModel() = "zh_female_cancan_uranus_bigtts"
    override fun defaultVoiceOutputVoice() = "zh_female_cancan_uranus_bigtts"

    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        val url = composedUrlString(voiceOutputEndpointPath())
        val raw = request.model ?: request.voice ?: defaultVoiceOutputVoice()
        val speaker = if (raw.startsWith("seed-tts-")) defaultVoiceOutputVoice() else raw
        // [FEAT-261104-05] A cloned voice (S_… / icl_…) is served by the
        // voice-cloning resource; the service checks speaker against resource.
        val cloned = CustomVoiceProtocols.doubaoIsClonedSpeaker(speaker)
        val resourceId = if (cloned) {
            CustomVoiceProtocols.DOUBAO_CLONE_RESOURCE_ID
        } else if (speaker.contains("_uranus_") || speaker.startsWith("saturn_")) {
            "seed-tts-2.0"
        } else {
            "seed-tts-1.0"
        }
        val body = JSONObject().put(
            "req_params",
            JSONObject()
                .put("text", request.input)
                .put("speaker", speaker)
                .put(
                    "audio_params",
                    JSONObject()
                        .put("format", if (request.responseFormat == VoiceOutputFormat.WAV) "wav" else "mp3")
                        .put("sample_rate", 24000),
                ),
        )
        val builder = Request.Builder()
            .url(url)
            .post(body.toString().toRequestBody("application/json".toMediaType()))
            .header("X-Api-Resource-Id", resourceId)
            .header("Connection", "keep-alive")
        if (cloned) {
            // Required by the docs (voice_pack/doubao/09_…http.txt); sent only
            // on the new path so built-in voices keep their exact request.
            builder.header("X-Api-Request-Id", UUID.randomUUID().toString())
        }
        applyVoiceAuth(builder)
        return builder.build()
    }

    // v3 TTS returns HTTP chunked: each line a JSON frame with base64 audio.
    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val req = buildVoiceOutputRequest(request)
        return audioFromFrames(executeRequest(req), req.header("X-Api-Resource-Id").orEmpty())
    }

    internal fun audioFromFrames(raw: ByteArray, resource: String): ByteArray {
        val out = ByteArrayOutputStream()
        for (line in String(raw, Charsets.UTF_8).split('\n')) {
            val frame = runCatching { JSONObject(line) }.getOrNull() ?: continue
            // [FEAT-261104-05] Failures arrive as a frame inside an HTTP 200
            // (55000000 voice/resource mismatch, 45000000 permission or
            // concurrency): report the vendor's code and reason. Applies to
            // built-in voices too, as on iOS.
            if (frame.opt("code") is Number) {
                val code = frame.optInt("code")
                CustomVoiceProtocols.doubaoFrameFailure(code, frame.optString("message", ""))?.let {
                    Log.e("DoubaoTTS", "TTS frame error code=$code resource=$resource")
                    throw VoiceProviderException.Service(it)
                }
            }
            if (frame.optInt("code", -1) != 0) continue
            val b64 = frame.optString("data").takeIf { it.isNotEmpty() } ?: continue
            val chunk = runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull() ?: continue
            out.write(chunk)
        }
        val audio = out.toByteArray()
        if (audio.isEmpty()) {
            val preview = String(raw.copyOfRange(0, minOf(raw.size, 500)), Charsets.UTF_8)
            throw VoiceProviderException.Parse("Doubao v3 TTS: no audio frames in response. Raw: $preview")
        }
        return audio
    }

    // ASR (v3 bigmodel flash recognize) ---------------------------------------

    override fun voiceInputEndpointPath() = "/api/v3/auc/bigmodel/recognize/flash"

    override fun buildVoiceInputRequest(request: VoiceInputRequest): Request {
        val builder = Request.Builder()
            .url(composedUrlString(voiceInputEndpointPath()))
            .post(CloudAsrProtocols.doubaoBody(request.audioData).toString().toRequestBody("application/json".toMediaType()))
            .header("X-Api-Resource-Id", CloudAsrProtocols.doubaoResource(request.model))
            .header("X-Api-Request-Id", UUID.randomUUID().toString())
            .header("X-Api-Sequence", "-1")
        // [FIX-261104-25] New console: X-Api-Key, as before. Old console:
        // "APP ID;Access Token" -> X-Api-App-Key + X-Api-Access-Key.
        for ((name, value) in CloudAsrProtocols.doubaoAuthHeaders(apiKey)) builder.header(name, value)
        return builder.build()
    }

    /**
     * [FIX-261022-06, OpenMinis#468] The service answers in the
     * X-Api-Status-Code / X-Api-Message headers (20000000 = OK) and may send an
     * empty body on failure, so those are read here instead of reporting every
     * failure as an unexpected response format.
     */
    override suspend fun transcribe(request: VoiceInputRequest): VoiceInputResponse {
        val req = buildVoiceInputRequest(request)
        val resource = req.header("X-Api-Resource-Id").orEmpty()
        return withContext(Dispatchers.IO) {
            httpClient.newCall(req).execute().use { response ->
                val status = response.header("X-Api-Status-Code")
                val message = response.header("X-Api-Message")
                val body = response.body?.bytes() ?: ByteArray(0)
                if (status == "20000003") {
                    // Silence: nothing to transcribe, not an error.
                    return@withContext VoiceInputResponse(text = "", language = request.language)
                }
                if (!response.isSuccessful || (status != null && status != "20000000")) {
                    Log.e("DoubaoASR", "flash failed: HTTP ${response.code} status=$status message=$message")
                    if (response.code == 401 || status == "45000010") throw VoiceProviderException.Auth()
                    throw VoiceProviderException.Service(
                        CloudAsrProtocols.doubaoFailure(status, message, response.code, resource),
                    )
                }
                parseVoiceInputResponse(body, request)
            }
        }
    }

    // v3 ASR response: { "result": { "text": "..." }, "audio_info": { duration } }
    override fun parseVoiceInputResponse(data: ByteArray, request: VoiceInputRequest): VoiceInputResponse {
        val json = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull()
        val text = json?.optJSONObject("result")?.optString("text")
            ?: throw VoiceProviderException.Parse("Unexpected Doubao v3 ASR response format")
        val durationMs = json.optJSONObject("audio_info")?.optDouble("duration")
            ?.takeIf { !it.isNaN() }
        return VoiceInputResponse(
            text = text,
            language = request.language,
            durationSeconds = durationMs?.div(1000),
        )
    }
}

// -- iFlytek / Xunfei (ASR with HMAC-SHA256 signed URL; TTS over WebSocket) ---

class XunfeiVoiceProvider(
    providerId: String,
    private val appId: String,
    apiKey: String,
    private val apiSecret: String,
) : VoiceProvider(providerId, "https://iat-api.xfyun.cn", apiKey) {

    companion object {
        private const val DEFAULT_TTS_VOICE = "xiaoyan"
    }

    // Xunfei authenticates via a signed URL, not a header.
    override fun applyVoiceAuth(builder: Request.Builder) {}

    /**
     * [FIX-261022-06, OpenMinis#469] Dictation is the v2 WebSocket API
     * (wss://iat-api.xfyun.cn/v2/iat): 16 kHz mono PCM in frames paced like a
     * live microphone, then `{"data":{"status":2}}`. The clip was POSTed as one
     * HTTP JSON in another API's shape (and as WAV bytes labelled raw PCM),
     * which never worked. A session takes at most 60 s, so longer clips run as
     * several sessions whose text is joined.
     */
    override suspend fun transcribe(request: VoiceInputRequest): VoiceInputResponse {
        val pcm = CloudAsrProtocols.pcm16kMono(request.audioData)
            ?: throw VoiceProviderException.Parse("iFlytek dictation needs WAV (PCM) audio")
        val language = CloudAsrProtocols.xunfeiLanguage(request.language)
        val text = StringBuilder()
        for (segment in CloudAsrProtocols.xunfeiSegments(pcm)) {
            text.append(dictate(CloudAsrProtocols.xunfeiFrames(segment, appId, language)))
        }
        return VoiceInputResponse(
            text = text.toString(),
            language = request.language,
            durationSeconds = pcm.size / (2.0 * CloudAsrProtocols.PCM_RATE),
        )
    }

    /** One dictation session: sends [frames] at the live pace and collects the result. */
    private suspend fun dictate(frames: List<String>): String {
        val url = buildSignedURL(host = "iat-api.xfyun.cn", path = "/v2/iat", date = Date())
            .replaceFirst("https://", "wss://")
        val result = CloudAsrProtocols.XunfeiResult()
        val done = kotlinx.coroutines.CompletableDeferred<String>()
        val socket = httpClient.newWebSocket(
            Request.Builder().url(url).build(),
            object : WebSocketListener() {
                override fun onMessage(webSocket: WebSocket, text: String) {
                    try {
                        if (result.accept(text)) {
                            webSocket.close(1000, null)
                            done.complete(result.text)
                        }
                    } catch (e: CloudAsrProtocols.XunfeiResult.Failure) {
                        webSocket.close(1000, null)
                        done.completeExceptionally(
                            VoiceProviderException.Service(CloudAsrProtocols.xunfeiFailure(e.code, e.detail)),
                        )
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                    done.complete(result.text)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    val code = response?.code
                    // [FIX-261104-25] 403 is the device clock or the IP
                    // whitelist, not the key; the handshake body says which.
                    val handshake = code?.let { c ->
                        CloudAsrProtocols.xunfeiHandshakeFailure(c, runCatching { response.peekBody(4096).string() }.getOrNull())
                    }
                    done.completeExceptionally(
                        when {
                            handshake != null -> VoiceProviderException.Service(handshake)
                            code == 401 -> VoiceProviderException.Auth()
                            else -> t
                        },
                    )
                }
            },
        )
        var finished = false
        try {
            // OkHttp queues sends until the handshake completes.
            for (frame in frames) {
                if (done.isCompleted) break
                socket.send(frame)
                kotlinx.coroutines.delay(CloudAsrProtocols.XUNFEI_CHUNK_INTERVAL_MS)
            }
            val text = kotlinx.coroutines.withTimeout(30_000) { done.await() }
            // [FIX-261104-25] A finished session ends with a normal close
            // (1000), not an abrupt cancel; close() is a no-op when the
            // listener already closed it.
            socket.close(1000, null)
            finished = true
            return text
        } finally {
            // A failure, timeout or cancellation still drops the socket at once.
            if (!finished) socket.cancel()
        }
    }

    /**
     * Xunfei TTS is a WebSocket endpoint (tts-api.xfyun.cn/v2/tts) streaming
     * base64 PCM frames, signed with the same HMAC scheme as ASR. Collect all
     * frames and wrap the 16k PCM in a WAV header.
     */
    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        // [FEAT-261104-05] "x5_clone:<res_id>" / "x6_clone:<res_id>" entries are
        // cloned voices, served by another WebSocket; everything else stays on
        // /v2/tts below.
        (CustomVoiceProtocols.xunfeiClone(request.voice) ?: CustomVoiceProtocols.xunfeiClone(request.model))?.let {
            return synthesizeClonedVoice(request.input, it.vcn, it.resId)
        }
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

        return suspendCancellableCoroutine { cont ->
            val pcm = ByteArrayOutputStream()
            val wsRequest = Request.Builder().url(signedUrl).build()
            val socket = httpClient.newWebSocket(
                wsRequest,
                object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) {
                        webSocket.send(payload)
                    }

                    override fun onMessage(webSocket: WebSocket, text: String) {
                        val json = runCatching { JSONObject(text) }.getOrNull() ?: return
                        val code = json.optInt("code", 0)
                        if (code != 0) {
                            webSocket.cancel()
                            if (cont.isActive) {
                                cont.resumeWithException(
                                    VoiceProviderException.Parse(
                                        "Xunfei TTS error code $code: ${json.optString("message")}",
                                    ),
                                )
                            }
                            return
                        }
                        val dataObj = json.optJSONObject("data") ?: return
                        dataObj.optString("audio").takeIf { it.isNotEmpty() }?.let { b64 ->
                            runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull()
                                ?.let(pcm::write)
                        }
                        if (dataObj.optInt("status", 0) == 2) {   // last frame
                            webSocket.close(1000, null)
                            if (cont.isActive) {
                                val bytes = pcm.toByteArray()
                                if (bytes.isEmpty()) {
                                    cont.resumeWithException(VoiceProviderException.Parse("Xunfei TTS empty audio"))
                                } else {
                                    cont.resume(wrapPcm16InWav(bytes, sampleRate = 16000))
                                }
                            }
                        }
                    }

                    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                        if (cont.isActive) cont.resumeWithException(t)
                    }
                },
            )
            cont.invokeOnCancellation { socket.cancel() }
        }
    }

    /**
     * [FEAT-261104-05] One-sentence voice cloning synthesis
     * (wss://cn-huabei-1.xf-yun.com/v1/private/voice_clone): one request frame,
     * then MP3 frames until the one marked last. No retry here: a failure
     * reports iFlytek's code. 30 s for the whole exchange, as dictation.
     */
    private suspend fun synthesizeClonedVoice(text: String, vcn: String, resId: String): ByteArray {
        val url = CustomVoiceProtocols.xunfeiCloneURL(apiKey ?: "", apiSecret, Date())
        val frame = CustomVoiceProtocols.xunfeiCloneFrame(appId, resId, vcn, text).toString()
        val done = kotlinx.coroutines.CompletableDeferred<ByteArray>()
        val mp3 = ByteArrayOutputStream()
        val socket = httpClient.newWebSocket(
            Request.Builder().url(url).build(),
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    webSocket.send(frame)
                    Log.i("XunfeiClone", "voice clone: sent vcn=$vcn textChars=${text.length}")
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    when (val answer = CustomVoiceProtocols.xunfeiCloneAccept(text)) {
                        is CustomVoiceProtocols.XunfeiCloneAnswer.Failure -> {
                            Log.e("XunfeiClone", "voice clone failed: ${answer.message}")
                            webSocket.close(1000, null)
                            done.completeExceptionally(VoiceProviderException.Service(answer.message))
                        }
                        is CustomVoiceProtocols.XunfeiCloneAnswer.Audio -> {
                            mp3.write(answer.bytes)
                            if (answer.last) {
                                webSocket.close(1000, null)
                                val bytes = mp3.toByteArray()
                                if (bytes.isEmpty()) {
                                    done.completeExceptionally(VoiceProviderException.Parse("iFlytek voice clone: empty audio"))
                                } else {
                                    done.complete(bytes)
                                }
                            }
                        }
                        CustomVoiceProtocols.XunfeiCloneAnswer.Other -> Unit
                    }
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    webSocket.close(1000, null)
                    done.completeExceptionally(VoiceProviderException.Parse("iFlytek voice clone: closed before the last frame"))
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    val handshake = response?.code?.let(CustomVoiceProtocols::xunfeiHandshakeFailure)
                    done.completeExceptionally(handshake?.let { VoiceProviderException.Service(it) } ?: t)
                }
            },
        )
        try {
            return kotlinx.coroutines.withTimeout(30_000) { done.await() }
        } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
            throw VoiceProviderException.Service(
                CustomVoiceProtocols.failure("iFlytek", "timeout", CustomVoiceProtocols.reasonTimeout),
            )
        } finally {
            socket.cancel()
        }
    }

    // HMAC-SHA256 URL signature -----------------------------------------------

    private fun buildSignedURL(host: String, path: String, date: Date): String {
        val formatter = SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss z", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("GMT")
        }
        val dateStr = formatter.format(date)
        val signatureOrigin = "host: $host\ndate: $dateStr\nGET $path HTTP/1.1"
        val signatureB64 = hmacSha256Base64(signatureOrigin, apiSecret)
        val authOrigin = "api_key=\"${apiKey ?: ""}\", " +
            "algorithm=\"hmac-sha256\", " +
            "headers=\"host date request-line\", " +
            "signature=\"$signatureB64\""
        val authB64 = Base64.encodeToString(authOrigin.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)
        // [FIX-261104-25] authorization is URL-encoded now (it was raw).
        return CloudAsrProtocols.xunfeiSignedURL("https", host, path, authB64, dateStr)
    }

    private fun hmacSha256Base64(data: String, key: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        return Base64.encodeToString(mac.doFinal(data.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
    }
}

// -- Google Gemini (native TTS via generateContent + AUDIO modality) ----------

/**
 * Gemini TTS is NOT OpenAI-compatible: POST {base}/v1beta/models/{model}:
 * generateContent with the key in ?key= and base64 raw PCM (24 kHz mono) in
 * candidates[0].content.parts[].inlineData.data. Wrap the PCM in WAV.
 */
class GeminiVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    companion object {
        private val KNOWN_VOICES = setOf("Kore", "Puck", "Charon", "Fenrir", "Aoede", "Zephyr", "Leda", "Orus")
        private fun geminiVoice(requested: String?): String {
            val v = requested?.takeIf { it.isNotEmpty() } ?: return "Kore"
            return if (v in KNOWN_VOICES) v else "Kore"
        }

        private fun sampleRate(fromMime: String): Int {
            val idx = fromMime.indexOf("rate=")
            if (idx < 0) return 24000
            return fromMime.substring(idx + 5).takeWhile { it.isDigit() }.toIntOrNull() ?: 24000
        }
    }

    override val supportsVoiceInput: Boolean get() = false
    override fun defaultVoiceOutputModel() = "gemini-2.5-flash-preview-tts"

    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        val model = request.model ?: defaultVoiceOutputModel()
        var base = effectiveBaseURL()
        if (!base.contains("/v1beta")) base = base.trimEnd('/') + "/v1beta"
        val url = "$base/models/$model:generateContent?key=${apiKey ?: ""}"
        val body = JSONObject()
            .put(
                "contents",
                JSONArray().put(
                    JSONObject().put("parts", JSONArray().put(JSONObject().put("text", request.input))),
                ),
            )
            .put(
                "generationConfig",
                JSONObject()
                    .put("responseModalities", JSONArray().put("AUDIO"))
                    .put(
                        "speechConfig",
                        JSONObject().put(
                            "voiceConfig",
                            JSONObject().put(
                                "prebuiltVoiceConfig",
                                JSONObject().put("voiceName", geminiVoice(request.voice)),
                            ),
                        ),
                    ),
            )
        return Request.Builder()
            .url(url)
            .post(body.toString().toRequestBody("application/json".toMediaType()))
            .build()
    }

    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val raw = executeRequest(buildVoiceOutputRequest(request))
        val json = runCatching { JSONObject(String(raw, Charsets.UTF_8)) }.getOrNull()
            ?: throw VoiceProviderException.Parse("Unexpected Gemini TTS response")
        val parts = json.optJSONArray("candidates")
            ?.optJSONObject(0)
            ?.optJSONObject("content")
            ?.optJSONArray("parts")
            ?: throw VoiceProviderException.Parse("Unexpected Gemini TTS response")
        for (i in 0 until parts.length()) {
            val inline = parts.optJSONObject(i)?.optJSONObject("inlineData") ?: continue
            val b64 = inline.optString("data").takeIf { it.isNotEmpty() } ?: continue
            val pcm = runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull() ?: continue
            val mime = inline.optString("mimeType").ifBlank { "audio/L16;rate=24000" }
            if (mime.lowercase().contains("wav")) return pcm
            return wrapPcm16InWav(pcm, sampleRate(mime))
        }
        throw VoiceProviderException.Parse("No audio in Gemini TTS response")
    }
}

// -- ElevenLabs (TTS) — REST, xi-api-key header, returns MP3 ------------------

/**
 * ElevenLabs TTS. The model entry `id` carries the ElevenLabs voice_id; a fixed
 * model_id (eleven_multilingual_v2) drives synthesis.
 * POST {base}/v1/text-to-speech/{voice_id} → audio/mpeg.
 */
class ElevenLabsVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    companion object {
        private const val DEFAULT_VOICE_ID = "21m00Tcm4TlvDq8ikWAM" // Rachel
        private const val MODEL_ID = "eleven_multilingual_v2"
    }

    override val supportsVoiceInput: Boolean get() = false

    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        // The selected model entry id is the ElevenLabs voice_id.
        val voiceId = request.model?.takeIf { it.isNotEmpty() }
            ?: request.voice?.takeIf { it.isNotEmpty() }
            ?: DEFAULT_VOICE_ID
        var base = effectiveBaseURL()
        if (!base.contains("/v1")) base += "/v1"
        val body = JSONObject()
            .put("text", request.input)
            .put("model_id", MODEL_ID)
            .put(
                "voice_settings",
                JSONObject().put("stability", 0.5).put("similarity_boost", 0.75),
            )
        val req = Request.Builder()
            .url("$base/text-to-speech/$voiceId")
            .post(body.toString().toRequestBody("application/json".toMediaType()))
            .header("xi-api-key", apiKey ?: "")
            .header("Accept", "audio/mpeg")
            .build()
        return try {
            executeRequest(req)   // MP3 bytes
        } catch (e: VoiceProviderException.Http) {
            // [FEAT-261104-05] A pasted voice_id that is wrong, not in the
            // account, or needs a paid plan: say which, with ElevenLabs' code.
            throw CustomVoiceProtocols.elevenLabsFailure(e.code, e.body)?.let { VoiceProviderException.Service(it) } ?: e
        }
    }

    /**
     * [FEAT-261104-05] A 403 such as `voice_access_denied` or
     * `subscription_required` is not a bad key: keep it out of "check the API
     * key" so its own message shows.
     */
    override fun isAuthFailure(code: Int, body: ByteArray?): Boolean {
        if (CustomVoiceProtocols.elevenLabsFailure(code, body) != null) return false
        return super.isAuthFailure(code, body)
    }
}

// -- Deepgram — ASR (/v1/listen) + TTS Aura (/v1/speak), Token header ---------

class DeepgramVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    companion object {
        private const val DEFAULT_ASR_MODEL = "nova-2"
        private const val DEFAULT_TTS_MODEL = "aura-asteria-en"
    }

    private fun dgBase(): String {
        var base = effectiveBaseURL()
        if (!base.contains("/v1")) base += "/v1"
        return base
    }

    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val model = request.model?.takeIf { it.isNotEmpty() } ?: DEFAULT_TTS_MODEL
        val req = Request.Builder()
            .url("${dgBase()}/speak?model=$model")
            .post(
                JSONObject().put("text", request.input).toString()
                    .toRequestBody("application/json".toMediaType()),
            )
            .header("Authorization", "Token ${apiKey ?: ""}")
            .build()
        return executeRequest(req)
    }

    override fun buildVoiceInputRequest(request: VoiceInputRequest): Request {
        val model = request.model?.takeIf { it.isNotEmpty() } ?: DEFAULT_ASR_MODEL
        var qs = "model=$model&smart_format=true"
        request.language?.takeIf { it.isNotEmpty() }?.let { qs += "&language=$it" }
        return Request.Builder()
            .url("${dgBase()}/listen?$qs")
            .post(request.audioData.toRequestBody("audio/wav".toMediaType()))
            .header("Authorization", "Token ${apiKey ?: ""}")
            .build()
    }

    override fun parseVoiceInputResponse(data: ByteArray, request: VoiceInputRequest): VoiceInputResponse {
        val transcript = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull()
            ?.optJSONObject("results")
            ?.optJSONArray("channels")
            ?.optJSONObject(0)
            ?.optJSONArray("alternatives")
            ?.optJSONObject(0)
            ?.optString("transcript")
            ?: throw VoiceProviderException.Parse("Unexpected Deepgram ASR response")
        return VoiceInputResponse(text = transcript, language = request.language)
    }
}

// -- Azure TTS (REST API, Ocp-Apim-Subscription-Key auth) ---------------------

class AzureTTSVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    override val supportsVoiceInput: Boolean get() = false
    override fun defaultVoiceOutputModel() = "azure-tts"
    override fun defaultVoiceOutputVoice() = "zh-CN-XiaoxiaoNeural"

    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        val url = composedUrlString("/cognitiveservices/v1")
        val voice = request.voice ?: defaultVoiceOutputVoice()
        val parts = voice.split("-")
        val lang = if (parts.size >= 2) "${parts[0]}-${parts[1]}" else "en-US"
        val escaped = request.input
            .replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
        val ssml = "<speak version=\"1.0\" xmlns=\"http://www.w3.org/2001/10/synthesis\" xml:lang=\"$lang\">" +
            "<voice name=\"$voice\">$escaped</voice></speak>"
        val builder = Request.Builder()
            .url(url)
            .post(ssml.toRequestBody("application/ssml+xml".toMediaType()))
            .header("X-Microsoft-OutputFormat", "audio-24khz-48kbitrate-mono-mp3")
        apiKey?.takeIf { it.isNotEmpty() }?.let { builder.header("Ocp-Apim-Subscription-Key", it) }
        return builder.build()
    }
}

// -- Xiaomi MiMo (ASR + TTS, both ride on /v1/chat/completions) ---------------

class MimoVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    companion object {
        private const val TAG = "MimoVoice"
        private val API_MODELS = setOf("mimo-v2.5-tts", "mimo-v2.5-tts-voicedesign", "mimo-v2.5-tts-voiceclone")
    }

    override fun defaultVoiceInputModel() = "mimo-v2.5-asr"
    override fun defaultVoiceOutputModel() = "mimo-v2.5-tts"
    override fun defaultVoiceOutputVoice() = "mimo_default"

    // ASR ----------------------------------------------------------------------

    override suspend fun transcribe(request: VoiceInputRequest): VoiceInputResponse {
        val url = composedUrlString("/v1/chat/completions")
        val audioBase64 = Base64.encodeToString(request.audioData, Base64.NO_WRAP)
        val lang = iso6391(request.language) ?: "auto"
        val body = JSONObject().apply {
            put("model", request.model ?: defaultVoiceInputModel())
            put(
                "messages",
                JSONArray().put(
                    JSONObject()
                        .put("role", "user")
                        .put(
                            "content",
                            JSONArray().put(
                                JSONObject()
                                    .put("type", "input_audio")
                                    .put(
                                        "input_audio",
                                        JSONObject().put("data", audioBase64).put("format", "wav"),
                                    ),
                            ),
                        ),
                ),
            )
            put("asr_options", JSONObject().put("language", lang))
        }
        val builder = Request.Builder()
            .url(url)
            .post(body.toString().toRequestBody("application/json".toMediaType()))
        applyVoiceAuth(builder)

        val data = executeRequest(builder.build())
        val json = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull()
        val text = json?.optJSONArray("choices")
            ?.optJSONObject(0)
            ?.optJSONObject("message")
            ?.optString("content")
            ?: throw VoiceProviderException.Parse("Unexpected MiMo ASR response format")
        val seconds = json.optJSONObject("usage")?.optDouble("seconds")?.takeIf { !it.isNaN() }
        return VoiceInputResponse(text = text, durationSeconds = seconds)
    }

    // TTS ----------------------------------------------------------------------

    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val url = composedUrlString("/v1/chat/completions")
        val rawModel = request.model ?: defaultVoiceOutputModel()
        val apiModel: String
        val voiceId: String?
        if (rawModel in API_MODELS) {
            apiModel = rawModel
            voiceId = request.voice
        } else {
            apiModel = "mimo-v2.5-tts"
            voiceId = rawModel
        }
        val audioParams = JSONObject().put("format", "wav")
        if (apiModel != "mimo-v2.5-tts-voicedesign" && voiceId != null) {
            audioParams.put("voice", voiceId)
        }
        val body = JSONObject().apply {
            put("model", apiModel)
            put(
                "messages",
                JSONArray()
                    .put(JSONObject().put("role", "user").put("content", ""))
                    .put(JSONObject().put("role", "assistant").put("content", request.input)),
            )
            put("audio", audioParams)
        }
        val builder = Request.Builder()
            .url(url)
            .post(body.toString().toRequestBody("application/json".toMediaType()))
        applyVoiceAuth(builder)

        val data = executeRequest(builder.build())
        val b64 = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull()
            ?.optJSONArray("choices")
            ?.optJSONObject(0)
            ?.optJSONObject("message")
            ?.optJSONObject("audio")
            ?.optString("data")
            ?.takeIf { it.isNotEmpty() }
            ?: throw VoiceProviderException.Parse("Unexpected MiMo TTS response format")
        return runCatching { Base64.decode(b64, Base64.DEFAULT) }.getOrNull()
            ?: throw VoiceProviderException.Parse("Unexpected MiMo TTS response format")
    }
}

// -- OpenRouter (dedicated voice endpoints + chat-audio) ----------------------

/**
 * OpenRouter voice — Android port of iOS `OpenRouterVoiceProvider`
 * (iOS 1946b0b2 for TTS, 1f23fd02 for ASR; OpenMinis#280 for the catalog
 * roles). Must be kept in step with iOS.
 *
 * OpenRouter serves voice on three routes, each taking a DISJOINT model set:
 *   - `POST /v1/audio/speech` — the models listed by
 *     `GET /models?output_modalities=speech` (fish-audio, minimax speech,
 *     kokoro, …; voiceRole "tts");
 *   - `POST /v1/audio/transcriptions` — the models listed by
 *     `?output_modalities=transcription` (whisper, gpt-4o-transcribe, nova-3,
 *     qwen3-asr, voxtral, …; voiceRole "stt");
 *   - `POST /v1/chat/completions` — chat models: audio-preview output for
 *     TTS (gpt-audio family only), an `input_audio` part for ASR.
 *
 * Sending a model to another set's route fails, and on OpenRouter that
 * failure can be a 401 whose body is NOT about the key (OpenMinis#280) — see
 * [isAuthFailure]. So routing follows the catalog tag
 * ([com.openminis.app.data.model.LLMModel.voiceRole]), and model-name
 * guessing is only the fallback for untagged models. (An earlier version of
 * this comment claimed `/v1/audio/speech` does not exist. It does; the ids
 * probed then simply were not speech models.)
 */
class OpenRouterVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    /** Where a TTS request goes. */
    enum class TtsRoute { SPEECH_ENDPOINT, CHAT_AUDIO, UNSUPPORTED }

    companion object {
        /**
         * OpenAI's audio-preview models emit 24 kHz mono PCM16 and OpenRouter
         * proxies that stream unchanged. No response field announces the rate,
         * so it is fixed here — a wrong value plays at the wrong pitch, which
         * is immediately audible if it ever changes.
         */
        private const val PCM_SAMPLE_RATE = 24000

        /**
         * The voices OpenAI's audio-preview models accept, as returned verbatim
         * in their own 400 ("Supported values are: …"). Used only to RECOGNISE
         * a valid name on the CHAT-AUDIO route, never to pick one — and never
         * applied to dedicated speech models, whose voices are their own.
         */
        private val KNOWN_VOICES = setOf(
            "alloy", "echo", "fable", "onyx", "nova", "shimmer", "coral",
            "verse", "ballad", "ash", "sage", "marin", "cedar",
        )

        /**
         * Response-body phrases OpenRouter uses when the credential itself is
         * rejected. Only these make a 401/403 an auth error; see [isAuthFailure].
         */
        private val AUTH_FAILURE_PHRASES = listOf(
            "user not found", "no auth credentials", "invalid api key", "invalid_api_key",
        )

        /**
         * FALLBACK ONLY, for models with no catalog tag (custom entries, models
         * saved before OpenMinis#280): ids that look like transcription models.
         * Tagged models route by voiceRole — 12 of the 22 live transcription
         * models (qwen3-asr, voxtral, parakeet, chirp-3, …) contain none of
         * these words.
         *
         * Deepgram is matched VENDOR-qualified, never by the bare engine name:
         * a bare "nova-2"/"nova-3" also matches `amazon/nova-2-lite-v1`, a chat
         * model that would then be misrouted.
         */
        fun isDedicatedTranscriptionModel(modelId: String): Boolean {
            val id = modelId.lowercase(Locale.ROOT)
            return id.contains("whisper") ||
                id.contains("transcribe") || // gpt-4o[-mini]-transcribe
                id.contains("deepgram/")
        }

        /** Pre-#280 name rule for chat-audio TTS, kept for untagged models. */
        private fun looksLikeChatAudio(modelId: String): Boolean {
            val id = modelId.lowercase(Locale.ROOT)
            if (!id.contains("audio")) return false
            return id.contains("gpt") || id.contains("openai")
        }

        /**
         * [T-openrouter-voice-catalog] Pick the TTS route. Tagged models go by
         * tag: "tts" → speech endpoint, the chat-audio allowlist → chat, any
         * other tag (a chat model such as Lyria, an ASR model) → UNSUPPORTED,
         * raised as a clear error instead of a request that can only fail.
         * Untagged models keep the old name rule for chat-audio. Otherwise they
         * go to the speech endpoint when they declare audio output (they passed
         * the picker's gate) or their name says TTS.
         */
        fun ttsRoute(modelId: String, model: com.openminis.app.data.model.LLMModel?): TtsRoute {
            if (modelId in com.openminis.app.data.model.VoiceRole.OPENROUTER_CHAT_AUDIO_MODELS) {
                return TtsRoute.CHAT_AUDIO
            }
            when (model?.voiceRole) {
                com.openminis.app.data.model.VoiceRole.TTS -> return TtsRoute.SPEECH_ENDPOINT
                null -> Unit
                else -> return TtsRoute.UNSUPPORTED
            }
            if (looksLikeChatAudio(modelId)) return TtsRoute.CHAT_AUDIO
            val declaresAudioOut = model?.hasAudioOutput == true
            val nameSaysTts = com.openminis.app.data.model.VoiceModality
                .inferDedicatedVoiceModality(modelId, model?.displayName ?: modelId)
                ?.second == listOf("audio")
            return if (declaresAudioOut || nameSaysTts) TtsRoute.SPEECH_ENDPOINT else TtsRoute.UNSUPPORTED
        }

        /**
         * [T-openrouter-voice-catalog] ASR route: true = chat/completions. A
         * tagged model goes by tag ("stt" → transcriptions endpoint, a chat
         * model → chat); the name rule is only the fallback for untagged ids.
         */
        fun routesAsrThroughChat(model: com.openminis.app.data.model.LLMModel): Boolean {
            if (model.id in com.openminis.app.data.model.VoiceRole.OPENROUTER_CHAT_AUDIO_MODELS) return true
            model.voiceRole?.let { return it != com.openminis.app.data.model.VoiceRole.STT }
            return !isDedicatedTranscriptionModel(model.id)
        }

        /**
         * `voice` for the speech endpoint: forwarded as-is, because each
         * vendor's voices are its own (fish-audio reference ids, minimax
         * voice_ids, kokoro names) and OpenAI's list says nothing about them.
         * Omitted when empty, or when it is just the model id — Quick Test and
         * read-aloud pass the entry id as the voice (the convention for vendors
         * whose catalog entries ARE voices), and a model id is never a voice.
         */
        fun speechVoice(requested: String?, modelId: String): String? =
            requested?.trim()?.takeIf { it.isNotEmpty() && it != modelId }

        /** True only when the body says the credential was rejected. */
        fun isAuthFailureBody(code: Int, body: ByteArray?): Boolean {
            if (code != 401 && code != 403) return false
            val text = body?.toString(Charsets.UTF_8)?.lowercase(Locale.ROOT) ?: return false
            return AUTH_FAILURE_PHRASES.any { text.contains(it) }
        }
    }

    /**
     * [T-openrouter-voice-catalog] OpenMinis#280. A 401 on OpenRouter is not
     * always about the key: sending a model to a route it is not served on
     * also came back 401, and reporting that as "check the API key" sent users
     * hunting for a credential problem that did not exist. Only a body that
     * actually says so is an auth error; anything else keeps its status and
     * OpenRouter's own message ([VoiceProviderException.Http]).
     */
    override fun isAuthFailure(code: Int, body: ByteArray?): Boolean = isAuthFailureBody(code, body)

    /** Same attribution headers the models request already sends. */
    override fun applyVoiceAuth(builder: Request.Builder) {
        super.applyVoiceAuth(builder)
        builder.header("HTTP-Referer", "https://github.com/OpenMinis/OpenMinis")
        builder.header("X-Title", "Minis App")
    }

    // -- ASR ------------------------------------------------------------------

    override fun usesChatBasedASR(model: com.openminis.app.data.model.LLMModel): Boolean =
        routesAsrThroughChat(model)

    // -- TTS ------------------------------------------------------------------

    /**
     * Pick the `audio.voice` value for the CHAT-AUDIO route.
     *
     * Callers disagree on what [VoiceOutputRequest.voice] means: for vendors
     * where a catalog entry IS a voice (ElevenLabs voice_id, Doubao speaker)
     * the entry id is passed straight through, and Quick Test follows that
     * convention. For chat-audio the model and the voice are separate axes, so
     * that convention arrives as `voice: "openai/gpt-audio"` and the upstream
     * answers "Invalid value: 'openai/gpt-audio'. Supported values are:
     * 'alloy', …" — a second 400 hiding behind the first.
     *
     * So: honour a voice the vendor actually knows, otherwise fall back to the
     * default rather than forwarding something certain to fail.
     */
    private fun resolvedVoice(requested: String?, modelId: String): String {
        val want = requested?.takeIf { it.isNotEmpty() } ?: return defaultVoiceOutputVoice()
        val lowered = want.lowercase(Locale.ROOT)
        if (KNOWN_VOICES.contains(lowered)) return lowered
        Log.i(
            "VoiceProvider",
            "OpenRouter chat-audio: ignoring non-voice '$want' for $modelId, using ${defaultVoiceOutputVoice()}",
        )
        return defaultVoiceOutputVoice()
    }

    /** `POST /v1/audio/speech` for a dedicated speech model. */
    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        val modelId = request.model ?: defaultVoiceOutputModel()
        val body = JSONObject().apply {
            put("model", modelId)
            put("input", request.input)
            speechVoice(request.voice, modelId)?.let { put("voice", it) }
            put("response_format", request.responseFormat.wireValue)
            request.speed?.let { put("speed", it.toDouble()) }
        }
        val builder = Request.Builder()
            .url(composedUrlString(voiceOutputEndpointPath()))
            .post(body.toString().toRequestBody("application/json".toMediaType()))
        applyVoiceAuth(builder)
        return builder.build()
    }

    /**
     * TTS dispatch by [ttsRoute]. The chat-audio route is
     * `POST /v1/chat/completions` in the audio-preview shape, with three hard
     * constraints (each verified against the live API):
     *   - `modalities: ["text","audio"]` + `audio: {voice, format}`;
     *   - `stream: true` is MANDATORY — otherwise "Audio output requires
     *     stream: true";
     *   - while streaming, `audio.format` accepts ONLY `pcm16` — `wav` returns
     *     "does not support 'wav' when stream=true".
     *
     * The SSE body is an ordinary chat-completions stream with two extra fields
     * per delta: `audio.data` (base64 PCM16 chunk) and `audio.transcript`. We
     * accumulate the PCM and wrap it in a WAV container, because the caller
     * feeds this to MediaPlayer/ExoPlayer and headerless PCM is not openable.
     */
    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val modelId = request.model ?: defaultVoiceOutputModel()
        when (ttsRoute(modelId, request.resolvedModel)) {
            TtsRoute.SPEECH_ENDPOINT -> return executeRequest(buildVoiceOutputRequest(request))
            TtsRoute.UNSUPPORTED -> {
                Log.w("VoiceProvider", "OpenRouter TTS: $modelId is not a speech model (voiceRole=${request.resolvedModel?.voiceRole})")
                throw VoiceProviderException.Unsupported(
                    "$modelId does not support speech synthesis on OpenRouter. Pick a text-to-speech model.",
                )
            }
            TtsRoute.CHAT_AUDIO -> Unit
        }

        val url = composedUrlString("/v1/chat/completions")
        val body = JSONObject().apply {
            put("model", modelId)
            put("modalities", JSONArray().put("text").put("audio"))
            put(
                "audio",
                JSONObject()
                    .put("voice", resolvedVoice(request.voice, modelId))
                    // pcm16 is the ONLY value accepted while streaming, and
                    // streaming is mandatory — so this is fixed, not a choice.
                    .put("format", "pcm16"),
            )
            put("stream", true)
            put(
                "messages",
                JSONArray().put(
                    JSONObject().put("role", "user").put("content", request.input),
                ),
            )
        }
        val builder = Request.Builder()
            .url(url)
            .post(body.toString().toRequestBody("application/json".toMediaType()))
        applyVoiceAuth(builder)

        val pcm = ByteArrayOutputStream()
        val transcript = StringBuilder()
        withContext(Dispatchers.IO) {
            httpClient.newCall(builder.build()).execute().use { response ->
                if (!response.isSuccessful) {
                    // Drain the body so the server's message survives into the
                    // error — an opaque "HTTP 400" is what made this bug hard
                    // to place in the first place.
                    val errBody = response.body?.bytes()
                    if (isAuthFailure(response.code, errBody)) {
                        Log.e("VoiceProvider", "OpenRouter voice auth failed: HTTP ${response.code}")
                        throw VoiceProviderException.Auth()
                    }
                    Log.e(
                        "VoiceProvider",
                        "OpenRouter chat-audio failed: HTTP ${response.code} " +
                            "body=${errBody?.toString(Charsets.UTF_8).orEmpty()}",
                    )
                    throw VoiceProviderException.Http(response.code, errBody)
                }
                val source = response.body?.source()
                    ?: throw VoiceProviderException.Parse("OpenRouter returned an empty body")
                while (true) {
                    val line = source.readUtf8Line() ?: break
                    if (!line.startsWith("data:")) continue
                    val payload = line.removePrefix("data:").trim()
                    if (payload == "[DONE]") break
                    val obj = runCatching { JSONObject(payload) }.getOrNull() ?: continue
                    val choices = obj.optJSONArray("choices") ?: continue
                    for (i in 0 until choices.length()) {
                        val audio = choices.optJSONObject(i)
                            ?.optJSONObject("delta")
                            ?.optJSONObject("audio")
                            ?: continue
                        audio.optString("data").takeIf { it.isNotEmpty() }?.let { b64 ->
                            runCatching { Base64.decode(b64, Base64.DEFAULT) }
                                .getOrNull()?.let { pcm.write(it) }
                        }
                        audio.optString("transcript").takeIf { it.isNotEmpty() }
                            ?.let { transcript.append(it) }
                    }
                }
            }
        }

        val pcmBytes = pcm.toByteArray()
        if (pcmBytes.isEmpty()) {
            throw VoiceProviderException.Parse(
                "OpenRouter returned no audio data for $modelId" +
                    if (transcript.isEmpty()) "" else " (transcript: ${transcript.take(80)})",
            )
        }
        Log.i(
            "VoiceProvider",
            "OpenRouter chat-audio ok model=$modelId pcmBytes=${pcmBytes.size} " +
                "transcriptChars=${transcript.length}",
        )
        return wrapPcm16InWav(pcmBytes, PCM_SAMPLE_RATE)
    }
}
