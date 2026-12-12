package com.openminis.app.provider.voice

import android.content.Context
import androidx.annotation.StringRes
import com.openminis.app.R
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject
import java.net.URLEncoder
import java.text.SimpleDateFormat
import java.util.Base64
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * [FEAT-261104-05] Custom (vendor-cloned) voices: wire formats. Android port of
 * the iOS `CustomVoiceProtocols` block (761e26fde, FEAT-261104-04).
 *
 * A user pastes the id of a voice already cloned at the vendor as an Add Custom
 * Model entry with Audio Output; read-aloud then sends that entry id as both
 * `model` and `voice`. These helpers decide when an id is such a voice, ONLY by
 * the id shapes the vendor documents, and build that request. Anything they do
 * not recognise goes down the vendor's existing path unchanged.
 *
 * Sources: the vendor pages fetched 2026-11-04 (voice_pack/<vendor>/NN_*.txt,
 * cited per function). `[DOC-UNSPECIFIED]` marks a point the docs leave open;
 * the choice follows the official example or demo and is listed in the
 * FEAT-261104-04 (iOS) / FEAT-261104-05 (Android) reports for verification
 * against a live account.
 *
 * Messages are string resources when the app context is installed
 * ([install], from MinisApp), and the English source text otherwise (JVM unit
 * tests), so tests assert the English wording.
 */
object CustomVoiceProtocols {

    @Volatile private var appContext: Context? = null

    fun install(context: Context) {
        appContext = context.applicationContext
    }

    private fun text(@StringRes id: Int, english: String, vararg args: Any): String {
        val ctx = appContext
        if (ctx != null) {
            runCatching { return ctx.getString(id, *args) }
        }
        return if (args.isEmpty()) english else String.format(Locale.ROOT, english, *args)
    }

    /** "<Vendor> voice error <code>: <reason>" - what the read-aloud capsule and Quick Test show. */
    fun failure(vendor: String, code: String, reason: String): String =
        text(R.string.custom_voice_error, "%1\$s voice error %2\$s: %3\$s", vendor, code, reason)

    val reasonVoiceNotFound: String
        get() = text(R.string.custom_voice_reason_voice_not_found,
            "The voice ID does not exist in this account. Check the ID you entered.")
    val reasonVoiceDenied: String
        get() = text(R.string.custom_voice_reason_voice_denied, "This account is not allowed to use this voice.")
    val reasonConcurrency: String
        get() = text(R.string.custom_voice_reason_concurrency, "Too many requests at once for this plan. Try again shortly.")
    val reasonBalance: String
        get() = text(R.string.custom_voice_reason_balance, "Not enough balance or credits on the account.")
    val reasonBadKey: String
        get() = text(R.string.custom_voice_reason_bad_key, "The API key is invalid.")
    val reasonTimeout: String
        get() = text(R.string.custom_voice_reason_timeout, "The session timed out. Try again.")

    // -- ElevenLabs ------------------------------------------------------------

    /**
     * A friendly message for the error codes a pasted voice_id runs into, or
     * null for any other error (which keeps its existing handling). Errors are
     * `{"detail":{"type","code","message","request_id"}}`
     * (voice_pack/elevenlabs/08_errors.txt).
     */
    fun elevenLabsFailure(status: Int, body: ByteArray?): String? {
        val code = runCatching {
            JSONObject(String(body ?: return null, Charsets.UTF_8)).getJSONObject("detail").getString("code")
        }.getOrNull() ?: return null
        val reason = when (code) {
            "voice_not_found", "invalid_voice_id" -> text(R.string.custom_voice_reason_elevenlabs_voice_not_found,
                "The voice ID does not exist in this account. Copy the voice_id again from Voices on elevenlabs.io.")
            "subscription_required" -> text(R.string.custom_voice_reason_elevenlabs_paid,
                "This needs a paid ElevenLabs subscription.")
            "voice_access_denied" -> reasonVoiceDenied
            "model_access_denied" -> text(R.string.custom_voice_reason_model_denied,
                "This account is not allowed to use this model.")
            "insufficient_credits" -> reasonBalance
            "concurrent_limit_exceeded" -> reasonConcurrency
            else -> return null
        }
        return failure("ElevenLabs", "$status $code", reason)
    }

    // -- MiniMax ---------------------------------------------------------------

    /**
     * Whether an entry id names a MiniMax speech MODEL. Every model the endpoint
     * takes is `speech-…` (2.8-hd/turbo, 2.6-hd/turbo, 02-hd/turbo, 01-hd/turbo;
     * voice_pack/minimax/01_t2a_http_en.txt). Any other entry id is the voice_id
     * itself: read-aloud sends it as the model too, which the endpoint would
     * reject as a model.
     */
    fun miniMaxIsModelId(id: String): Boolean = id.startsWith("speech-")

    /** The custom voice an entry id carries, or null for a model id / no id. */
    fun miniMaxCustomVoiceId(model: String?): String? {
        val id = model?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        return if (miniMaxIsModelId(id)) null else id
    }

    /**
     * Cloned voice_id rules (voice_pack/minimax/02_voice_clone_en.txt): 8-256
     * characters, first a letter, only letters, digits, `-` and `_`, not ending
     * in `-` or `_`. Only a hint when adding the entry - never a reason to
     * refuse it (voice-design ids are generated by the service).
     */
    fun miniMaxVoiceIdLooksValid(id: String): Boolean {
        if (id.length !in 8..256) return false
        val first = id.first()
        val last = id.last()
        if (!(first in 'a'..'z' || first in 'A'..'Z') || last == '-' || last == '_') return false
        return id.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' || it == '_' }
    }

    /** base_resp.status_code (voice_pack/minimax/05_errorcodes_en.txt). */
    fun miniMaxFailure(code: Int, message: String): String {
        val reason = when (code) {
            2054 -> reasonVoiceNotFound
            2042 -> text(R.string.custom_voice_reason_minimax_2042, "Only the account that created this voice can use it.")
            2043 -> text(R.string.custom_voice_reason_minimax_2043, "This model does not support this voice ID.")
            2038 -> text(R.string.custom_voice_reason_minimax_2038, "The account has not completed real-name verification.")
            1004, 2049 -> reasonBadKey
            1008, 2053 -> reasonBalance
            else -> message.ifEmpty { "unknown error" }
        }
        return failure("MiniMax", "$code", reason)
    }

    // -- Doubao / Volcano ------------------------------------------------------

    /**
     * A voice cloned with the voice-cloning API: "S_..." or the "icl_..." id the
     * query API returns (voice_pack/doubao/01_1329505.txt:1012).
     */
    fun doubaoIsClonedSpeaker(speaker: String): Boolean = speaker.startsWith("S_") || speaker.startsWith("icl_")

    /**
     * X-Api-Resource-Id for cloned voices, "豆包声音复刻大模型2.0"
     * (voice_pack/doubao/09_unidirectional-streaming-text-to-speech-http.txt).
     * The optional `req_params.model` (standard / expressive) is not sent: the
     * documented default applies.
     */
    const val DOUBAO_CLONE_RESOURCE_ID = "seed-icl-2.0"

    /**
     * A frame of the chunked response that reports a failure, as a message; null
     * for audio frames (code 0) and the closing frame (20000000). The service
     * reports these inside an HTTP 200 body, e.g. an unknown or foreign cloned
     * voice under any resource gives `55000000 "resource ID is mismatched with
     * speaker related resource"` (live probe 2026-11-04,
     * voice_pack/doubao/FINDINGS_live_tests.md §7). Codes:
     * voice_pack/doubao/05_http-chunked-sse-unidirectional-streaming-v3.txt.
     */
    fun doubaoFrameFailure(code: Int, message: String): String? {
        if (code == 0 || code == 20_000_000) return null
        val lower = message.lowercase(Locale.ROOT)
        val reason = when {
            "mismatched" in lower -> text(R.string.custom_voice_reason_doubao_mismatch,
                "The voice does not match its resource. A cloned voice (S_…) must have finished training and belong to this account.")
            "speaker permission denied" in lower -> reasonVoiceDenied
            "quota exceeded" in lower -> reasonConcurrency
            code == 40_402_003 -> text(R.string.custom_voice_reason_text_too_long, "The text is too long for one request.")
            else -> message.ifEmpty { "unknown error" }
        }
        return failure("Doubao", "$code", reason)
    }

    // -- Alibaba Bailian -------------------------------------------------------

    /**
     * Models a voice can be cloned for AND that the HTTP SpeechSynthesizer
     * serves: Qwen-Audio-TTS and CosyVoice (voice_pack/alibaba/01_声音复刻.txt,
     * 18_ / 19_ *-tts-http-api.txt). The Qwen-Audio *realtime* models are
     * WebSocket-only, so their voices are not offered here.
     */
    val ALIBABA_CLONE_TARGET_MODELS = listOf(
        "qwen-audio-3.1-tts-plus", "qwen-audio-3.1-tts-flash",
        "qwen-audio-3.0-tts-plus", "qwen-audio-3.0-tts-flash",
        "cosyvoice-v3.5-plus", "cosyvoice-v3.5-flash",
        "cosyvoice-v3-plus", "cosyvoice-v3-flash", "cosyvoice-v2",
    )

    /**
     * The target_model of a cloned voice id, or null when [voiceId] is not one.
     * Ids are `{target_model}-{prefix}-{unique}` with a prefix of at most 10
     * letters and digits (voice_pack/alibaba/02_voice-clone-design-http-api.txt),
     * e.g. "qwen-audio-3.0-tts-flash-myvoice-xxxxxx"; synthesis must use that
     * same model, or the call fails.
     */
    fun alibabaCloneTargetModel(voiceId: String): String? {
        for (model in ALIBABA_CLONE_TARGET_MODELS.sortedByDescending { it.length }) {
            if (!voiceId.startsWith("$model-")) continue
            val rest = voiceId.substring(model.length + 1)
            val dash = rest.indexOf('-')
            if (dash < 0) continue
            val prefix = rest.substring(0, dash)
            val unique = rest.substring(dash + 1)
            if (prefix.length !in 1..10 || unique.isEmpty()) continue
            if (!prefix.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' }) continue
            return model
        }
        return null
    }

    /**
     * POST {origin}/api/v1/services/audio/tts/SpeechSynthesizer
     * (voice_pack/alibaba/19_cosyvoice-tts-http-api.txt). The docs give the
     * workspace host `{WorkspaceId}.cn-beijing.maas.aliyuncs.com`.
     * [DOC-UNSPECIFIED] whether `dashscope.aliyuncs.com` (which the docs ask
     * users to migrate from) serves this path too: the configured host is kept.
     */
    fun alibabaSynthesizerURL(base: String): String? {
        val url = base.toHttpUrlOrNull() ?: return null
        val port = if (url.port == HttpUrl.defaultPort(url.scheme)) "" else ":${url.port}"
        return "${url.scheme}://${url.host}$port/api/v1/services/audio/tts/SpeechSynthesizer"
    }

    /** The documented example's body, without its optional sample_rate. */
    fun alibabaSynthesizerBody(model: String, voice: String, text: String, format: String): JSONObject =
        JSONObject()
            .put("model", model)
            .put("input", JSONObject().put("text", text).put("voice", voice).put("format", format))

    /** mp3 (default) | pcm | wav | opus. */
    fun alibabaFormat(requested: String): String = if (requested == "wav" || requested == "opus") requested else "mp3"

    /** `output.audio.url` of a non-streaming answer - valid for 24 hours, the audio itself is fetched from it. */
    fun alibabaAudioURL(data: ByteArray): String? = runCatching {
        JSONObject(String(data, Charsets.UTF_8)).getJSONObject("output").getJSONObject("audio").getString("url")
    }.getOrNull()?.takeIf { it.isNotEmpty() }

    /**
     * [DOC-UNSPECIFIED] The failure body is not on the fetched pages; the
     * DashScope `{"code","message"}` shape is read when present.
     */
    fun alibabaFailure(status: Int, body: ByteArray?): String? {
        val obj = runCatching { JSONObject(String(body ?: return null, Charsets.UTF_8)) }.getOrNull() ?: return null
        val code = (obj.opt("code") as? String)?.takeIf { it.isNotEmpty() } ?: return null
        val message = obj.optString("message", "")
        return failure("Alibaba Bailian", "$status $code", message.ifEmpty { code })
    }

    // -- Zhipu -----------------------------------------------------------------

    const val ZHIPU_MODEL = "glm-tts"
    const val ZHIPU_DEFAULT_VOICE = "tongtong"

    /**
     * `model` is always "glm-tts" (the only documented value,
     * voice_pack/zhipu/02_文本转语音API.txt). The voice field takes system and
     * cloned voices alike, and cloned ids have no documented shape (only the
     * example "voice_clone_20240315_143052_001"), so an entry id that is not the
     * model is sent as the voice verbatim.
     */
    fun zhipuModelAndVoice(model: String?, voice: String?): Pair<String, String> {
        val entry = model?.trim().orEmpty()
        if (entry.isEmpty() || entry.lowercase(Locale.ROOT).startsWith(ZHIPU_MODEL)) {
            val v = voice?.trim().orEmpty()
            return ZHIPU_MODEL to (if (v.isEmpty() || v == entry) ZHIPU_DEFAULT_VOICE else v)
        }
        return ZHIPU_MODEL to entry
    }

    /** `{"error":{"code","message"}}`, e.g. 1214 "音色id不存在" (voice_pack/zhipu/01_GLM-TTS指南.txt). */
    fun zhipuFailure(body: ByteArray?): String? {
        val error = runCatching {
            JSONObject(String(body ?: return null, Charsets.UTF_8)).getJSONObject("error")
        }.getOrNull() ?: return null
        val code = when (val c = error.opt("code")) {
            is String -> c
            is Number -> c.toLong().toString()
            else -> ""
        }
        if (code.isEmpty()) return null
        val message = error.optString("message", "")
        return failure("Zhipu", code, if (code == "1214") reasonVoiceNotFound else message.ifEmpty { code })
    }

    // -- iFlytek voice cloning -------------------------------------------------

    /** "x5_clone" = standard edition, "x6_clone" = multi-style edition (voice_pack/xunfei/01_reproduction_standard.txt:55-58). */
    val XUNFEI_CLONE_VOICES = listOf("x5_clone", "x6_clone")

    data class XunfeiClone(val vcn: String, val resId: String)

    /**
     * A cloning entry: "x5_clone:<res_id>" / "x6_clone:<res_id>". res_id has no
     * documented shape, so the edition prefix is how the user marks one; ids
     * without it stay on /v2/tts.
     */
    fun xunfeiClone(entryId: String?): XunfeiClone? {
        entryId ?: return null
        for (vcn in XUNFEI_CLONE_VOICES) {
            if (!entryId.startsWith("$vcn:")) continue
            val resId = entryId.substring(vcn.length + 1).trim()
            if (resId.isEmpty() || resId.length > 1024) return null
            return XunfeiClone(vcn, resId)
        }
        return null
    }

    const val XUNFEI_CLONE_HOST = "cn-huabei-1.xf-yun.com"
    const val XUNFEI_CLONE_PATH = "/v1/private/voice_clone"

    /** RFC1123 in GMT, as the demo's `format_date_time`. */
    fun xunfeiDate(date: Date): String =
        SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss 'GMT'", Locale.US)
            .apply { timeZone = TimeZone.getTimeZone("GMT") }
            .format(date)

    /** voice_pack/xunfei/05_general_url_authentication.txt, 1.2.2. */
    fun xunfeiSignatureOrigin(host: String, date: String, path: String): String =
        "host: $host\ndate: $date\nGET $path HTTP/1.1"

    fun xunfeiSignature(origin: String, apiSecret: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(apiSecret.toByteArray(Charsets.UTF_8), "HmacSHA256"))
        return Base64.getEncoder().encodeToString(mac.doFinal(origin.toByteArray(Charsets.UTF_8)))
    }

    fun xunfeiAuthorization(apiKey: String, signature: String): String {
        val origin = "api_key=\"$apiKey\", algorithm=\"hmac-sha256\", headers=\"host date request-line\", signature=\"$signature\""
        return Base64.getEncoder().encodeToString(origin.toByteArray(Charsets.UTF_8))
    }

    /**
     * wss://cn-huabei-1.xf-yun.com/v1/private/voice_clone?authorization=..&date=..&host=..
     * with every value form-encoded, as the docs' `urlencode` example
     * (`date=Fri%2C+05+May+2023+10%3A43%3A39+GMT`).
     */
    fun xunfeiCloneURL(apiKey: String, apiSecret: String, date: Date): String {
        val dateStr = xunfeiDate(date)
        val signature = xunfeiSignature(xunfeiSignatureOrigin(XUNFEI_CLONE_HOST, dateStr, XUNFEI_CLONE_PATH), apiSecret)
        return xunfeiSignedURL(XUNFEI_CLONE_HOST, XUNFEI_CLONE_PATH, xunfeiAuthorization(apiKey, signature), dateStr)
    }

    fun xunfeiSignedURL(host: String, path: String, authorization: String, date: String): String {
        fun enc(s: String) = URLEncoder.encode(s, "UTF-8")
        return "wss://$host$path?authorization=${enc(authorization)}&date=${enc(date)}&host=${enc(host)}"
    }

    /**
     * The one frame the demo sends (demo_standard_python/.../tts.py; the
     * multi-style demo differs only in vcn). mp3 ("lame").
     * [DOC-UNSPECIFIED] sample_rate: the docs list only 24000, the demo sends
     * 16000 - the demo's value is used.
     * [DOC-UNSPECIFIED] LanguageID / languageID: required in the parameter
     * table, absent from both the docs' example and the demo; documented default
     * 0 = Chinese. Not sent, so voices trained in Chinese are assumed.
     */
    fun xunfeiCloneFrame(appId: String, resId: String, vcn: String, text: String): JSONObject =
        JSONObject()
            .put("header", JSONObject().put("app_id", appId).put("res_id", resId).put("status", 2))
            .put(
                "parameter",
                JSONObject().put(
                    "tts",
                    JSONObject()
                        .put("vcn", vcn)
                        .put("volume", 50).put("rhy", 0).put("pybuffer", 1).put("speed", 50).put("pitch", 50)
                        .put("bgs", 0).put("reg", 0).put("rdn", 0)
                        .put(
                            "audio",
                            JSONObject().put("encoding", "lame").put("sample_rate", 16000).put("channels", 1)
                                .put("bit_depth", 16).put("frame_size", 0),
                        )
                        .put("pybuf", JSONObject().put("encoding", "utf8").put("compress", "raw").put("format", "plain")),
                ),
            )
            .put(
                "payload",
                JSONObject().put(
                    "text",
                    JSONObject().put("encoding", "utf8").put("compress", "raw").put("format", "plain")
                        .put("status", 2).put("seq", 0)
                        .put("text", Base64.getEncoder().encodeToString(text.toByteArray(Charsets.UTF_8))),
                ),
            )

    sealed class XunfeiCloneAnswer {
        class Audio(val bytes: ByteArray, val last: Boolean) : XunfeiCloneAnswer()
        data class Failure(val message: String) : XunfeiCloneAnswer()
        object Other : XunfeiCloneAnswer()
    }

    /**
     * One answer frame: `header.code` 0 = fine, audio base64 at
     * `payload.audio.audio`, the last frame has `payload.audio.status` 2 (the
     * demo) or `header.status` 2.
     */
    fun xunfeiCloneAccept(text: String): XunfeiCloneAnswer {
        val obj = runCatching { JSONObject(text) }.getOrNull() ?: return XunfeiCloneAnswer.Other
        val header = obj.optJSONObject("header") ?: return XunfeiCloneAnswer.Other
        val code = header.optInt("code", 0)
        if (code != 0) {
            val message = header.optString("message", "").ifEmpty { obj.optString("message", "") }
            return XunfeiCloneAnswer.Failure(xunfeiFailure(code, message))
        }
        val audio = obj.optJSONObject("payload")?.optJSONObject("audio")
        val last = audio?.optInt("status", -1) == 2 || header.optInt("status", -1) == 2
        val bytes = audio?.optString("audio", "")?.takeIf { it.isNotEmpty() }
            ?.let { runCatching { Base64.getMimeDecoder().decode(it) }.getOrNull() }
            ?: ByteArray(0)
        if (bytes.isEmpty() && !last) return XunfeiCloneAnswer.Other
        return XunfeiCloneAnswer.Audio(bytes, last)
    }

    /** Synthesis error codes (voice_pack/xunfei/01_reproduction_standard.txt). */
    fun xunfeiFailure(code: Int, message: String): String {
        val reason = when (code) {
            26004 -> text(R.string.custom_voice_reason_xunfei_26004,
                "The res_id is invalid. It only works with the App ID it was trained under.")
            10010 -> text(R.string.custom_voice_reason_xunfei_10010, "No licence for this service, or the licence is used up.")
            11200 -> text(R.string.custom_voice_reason_xunfei_11200, "This feature is not enabled for the App ID.")
            11201 -> text(R.string.custom_voice_reason_xunfei_11201, "The App ID has reached its daily limit.")
            10313 -> text(R.string.custom_voice_reason_xunfei_10313, "The App ID and API key do not match.")
            10114, 26005, 26006 -> reasonTimeout
            else -> message.ifEmpty { "unknown error" }
        }
        return failure("iFlytek", "$code", reason)
    }

    /**
     * Handshake rejections (voice_pack/xunfei/04_online_tts_v2.txt, the shared
     * gateway): 401 = signature, 403 = clock skew or IP whitelist.
     * [DOC-UNSPECIFIED] the cloning page itself lists no handshake codes.
     */
    fun xunfeiHandshakeFailure(status: Int): String? = when (status) {
        401 -> failure("iFlytek", "HTTP 401", text(R.string.custom_voice_reason_xunfei_401,
            "The signature was rejected. Check the API Key and API Secret."))
        403 -> failure("iFlytek", "HTTP 403", text(R.string.custom_voice_reason_xunfei_403,
            "Rejected. Check the device clock and the IP whitelist."))
        else -> null
    }

    // -- Fish Audio (OpenAI-compatible layer) ------------------------------------

    /** Base-URL marker that routes an instance to [FishAudioVoiceProvider]. */
    const val FISH_MARKER = "fish.audio"
    /** Free model: works on an account with no API credit (25_compat_openai.txt). */
    const val FISH_DEFAULT_TTS_MODEL = "fish-audio/s2.1-pro-free"
    /** Compat-layer ASR; never transcribe-1-pro, whose text carries speaker/emotion tags. */
    const val FISH_DEFAULT_ASR_MODEL = "fish-audio/transcribe-1"

    /**
     * OpenAI model names the compat layer accepts as aliases of
     * `fish-audio/s2.1-pro` and, for ASR, `fish-audio/transcribe-1`
     * (25_compat_openai.txt). An entry named one of these is a model, not a
     * voice id. Same set as iOS (FEAT-261105-02).
     */
    private val fishModelAliases = setOf(
        "tts-1", "tts-1-hd", "gpt-4o-mini-tts",
        "whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe",
    )

    /** Whether an entry id names a Fish speech MODEL rather than a voice id. */
    fun fishIsModelId(id: String): Boolean {
        val lower = id.trim().lowercase(Locale.ROOT)
        return lower.startsWith("fish-audio/") || lower in fishModelAliases
    }

    /**
     * `model` and `voice` for a Fish speech request. Minis sends the entry id
     * as both. A model entry keeps its model and sends `voice: ""` (the model's
     * default voice; a model name in `voice` is a 400). Any other entry id is a
     * Fish voice id (library, cloned or designed - all one id space,
     * voices_migration.txt) and is spoken by the free default model.
     */
    fun fishSpeechModelAndVoice(model: String?, voice: String?): Pair<String, String> {
        val entry = model?.trim()?.takeIf { it.isNotEmpty() }
        if (entry != null && !fishIsModelId(entry)) return FISH_DEFAULT_TTS_MODEL to entry
        val m = entry ?: FISH_DEFAULT_TTS_MODEL
        // A separately chosen voice id survives; the model id echoed as the voice does not.
        val v = voice?.trim()?.takeIf { it.isNotEmpty() && it != entry && !fishIsModelId(it) } ?: ""
        return m to v
    }

    /** The compat layer refuses `aac` and `flac` (compat_capabilities.txt); mp3 is what plays. */
    fun fishOutputFormat(format: VoiceOutputFormat): VoiceOutputFormat =
        if (format == VoiceOutputFormat.AAC) VoiceOutputFormat.MP3 else format

    /** The ASR model to send: the request's, else the compat-layer default. */
    fun fishAsrModel(model: String?): String = model?.trim()?.takeIf { it.isNotEmpty() } ?: FISH_DEFAULT_ASR_MODEL

    /**
     * The compatibility base as configured (`…/compat/v1`, `…/compat/api/v1`,
     * `…/compat/openai/v1`). A base without `/compat` - e.g. the native API
     * host `https://api.fish.audio`, which has no /audio/speech - is pointed at
     * `/compat/v1` on the same host; a bare `/compat` gets its `/v1`. Same rule
     * as iOS `fishCompatBase` (FEAT-261105-02).
     */
    fun fishCompatBase(base: String): String {
        val trimmed = base.trim().trimEnd('/')
        val lower = trimmed.lowercase(Locale.ROOT)
        if (lower.contains("/compat")) return if (lower.endsWith("/compat")) "$trimmed/v1" else trimmed
        val url = trimmed.toHttpUrlOrNull() ?: return "https://api.fish.audio/compat/v1"
        val port = if (url.port != HttpUrl.defaultPort(url.scheme)) ":${url.port}" else ""
        return "${url.scheme}://${url.host}$port/compat/v1"
    }

    /**
     * A message for the statuses a user can act on (29_errors.txt), or null to
     * keep the existing handling (403 stays "check the API key", 404, 5xx).
     * The status alone decides: the compat layer's body is the OpenAI envelope
     * `{"error":{"code","message","type"}}` (25_compat_openai.txt) and the
     * native API's `{"message","status"}`, and neither is needed for the
     * wording. [speech] = a synthesis call, whose 400 is almost always the
     * voice id. Wording matches iOS (FEAT-261105-02).
     */
    @Suppress("UNUSED_PARAMETER")
    fun fishFailure(status: Int, body: ByteArray?, speech: Boolean): String? {
        val reason = when (status) {
            400 -> if (speech) {
                text(R.string.custom_voice_reason_fish_400,
                    "The voice ID is invalid. Check the ID you entered; preset names such as nova cannot be used.")
            } else {
                return null
            }
            401 -> reasonBadKey
            402 -> text(R.string.custom_voice_reason_fish_402,
                "This model has no credit on the account. Use fish-audio/s2.1-pro-free, or add API credit on fish.audio.")
            429 -> text(R.string.custom_voice_reason_fish_429,
                "Too many requests at once (the Starter tier allows 5). Try again shortly.")
            else -> return null
        }
        return failure("Fish Audio", "$status", reason)
    }

    // -- DeepSeek ([FEAT-261114-09], see DeepSeekVoiceProtocol.failure) -----------

    val reasonDeepSeekRejected: String
        get() = text(R.string.custom_voice_reason_deepseek_rejected,
            "DeepSeek refused this content (content review).")
    val reasonDeepSeekTooLong: String
        get() = text(R.string.custom_voice_reason_deepseek_too_long,
            "The audio is too long or too large for DeepSeek.")
    val reasonDeepSeekBusy: String
        get() = text(R.string.custom_voice_reason_deepseek_429,
            "Too many requests at once or too often. Try again shortly.")

    // -- Add Custom Model hint -------------------------------------------------

    /** The speech vendors with a custom-voice branch. */
    enum class Vendor { ELEVENLABS, MINIMAX, DOUBAO, ALIBABA, ZHIPU, XUNFEI, FISHAUDIO }
}
