package com.openminis.app.provider.voice

import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale

/**
 * [FEAT-261114-09] DeepSeek speech (opened 2026-11-13), which is not the
 * OpenAI audio API:
 *
 *  - TTS: `POST /v1/tools/tts` with `{text, voice_id, format, filter_markdown}`,
 *    the audio streamed back as the body.
 *  - ASR: `POST /v1/tools/asr`, multipart with a `file` part only, answered by
 *    `{request_id, text, duration_ms}`. No streaming, 120 s and 8 MiB a request.
 *
 * A DeepSeek instance used to fall to the generic [VoiceProvider], whose
 * `/v1/audio/...` paths DeepSeek does not serve (404).
 *
 * Both calls use the instance's own key. The wire rules are in
 * [DeepSeekVoiceProtocol], which is pure and shared with the tests.
 */
class DeepSeekVoiceProvider(providerId: String, baseURL: String, apiKey: String?) :
    VoiceProvider(providerId, baseURL, apiKey) {

    /**
     * The speech endpoints sit under the host's `/v1/tools/`, whatever path
     * the chat base carries (`/v1`, `/beta`, `/anthropic`): only the origin of
     * the configured base is kept.
     */
    override fun effectiveBaseURL(): String = DeepSeekVoiceProtocol.origin(super.effectiveBaseURL())

    override fun voiceInputEndpointPath(): String = "/v1/tools/asr"
    override fun voiceOutputEndpointPath(): String = "/v1/tools/tts"

    override fun defaultVoiceInputModel(): String = DeepSeekVoiceProtocol.ASR_ENTRY_ID
    override fun defaultVoiceOutputModel(): String = DeepSeekVoiceProtocol.DEFAULT_VOICE
    override fun defaultVoiceOutputVoice(): String = DeepSeekVoiceProtocol.DEFAULT_VOICE

    // -- TTS -------------------------------------------------------------------

    override fun buildVoiceOutputRequest(request: VoiceOutputRequest): Request {
        val body = DeepSeekVoiceProtocol.speechBody(request.input, request.voice ?: request.model)
        val builder = Request.Builder()
            .url(composedUrlString(voiceOutputEndpointPath()))
            .post(body.toString().toRequestBody("application/json".toMediaType()))
        applyVoiceAuth(builder)
        return builder.build()
    }

    /**
     * Asks for raw PCM and adds the WAV header here: the `wav` format's own
     * header carries a placeholder length (the body is streamed), which the
     * player and the duration probe cannot use.
     */
    override suspend fun synthesize(request: VoiceOutputRequest): ByteArray {
        val pcm = try {
            super.synthesize(request)
        } catch (e: VoiceProviderException.Http) {
            throw DeepSeekVoiceProtocol.failure(e.code, e.body) ?: e
        }
        val even = if (pcm.size % 2 == 0) pcm else pcm.copyOf(pcm.size - 1)
        if (even.isEmpty()) throw VoiceProviderException.NoAudioData()
        return wrapPcm16InWav(even, DeepSeekVoiceProtocol.TTS_SAMPLE_RATE)
    }

    // -- ASR -------------------------------------------------------------------

    /** One request for one WAV: the `file` part and nothing else. */
    override fun buildVoiceInputRequest(request: VoiceInputRequest): Request {
        val multipart = MultipartBody.Builder()
            .setType(MultipartBody.FORM)
            .addFormDataPart("file", "voice.wav", request.audioData.toRequestBody("audio/wav".toMediaType()))
            .build()
        val builder = Request.Builder().url(composedUrlString(voiceInputEndpointPath())).post(multipart)
        applyVoiceAuth(builder)
        return builder.build()
    }

    override fun parseVoiceInputResponse(data: ByteArray, request: VoiceInputRequest): VoiceInputResponse =
        DeepSeekVoiceProtocol.parseTranscript(data)

    /**
     * The take is sent as 16 kHz mono 16-bit WAV, in pieces of at most
     * [DeepSeekVoiceProtocol.MAX_SEGMENT_SECONDS] one after the other, and
     * their texts joined. A piece that fails fails the whole take: half a
     * transcript is never returned as if it were all of it.
     */
    override suspend fun transcribe(request: VoiceInputRequest): VoiceInputResponse {
        val pieces = DeepSeekVoiceProtocol.uploadPieces(request.audioData)
        val texts = ArrayList<String>(pieces.size)
        var seconds = 0.0
        var timed = false
        for (piece in pieces) {
            val answer = try {
                parseVoiceInputResponse(executeRequest(buildVoiceInputRequest(request.copy(audioData = piece))), request)
            } catch (e: VoiceProviderException.Http) {
                throw DeepSeekVoiceProtocol.failure(e.code, e.body) ?: e
            }
            texts.add(answer.text)
            answer.durationSeconds?.let { seconds += it; timed = true }
        }
        return VoiceInputResponse(
            text = DeepSeekVoiceProtocol.joinTranscripts(texts),
            durationSeconds = if (timed) seconds else null,
        )
    }

    companion object {
        /** Factory routing: DeepSeek's own host only, never a relay that has "deepseek" in its name. */
        fun matches(base: String?): Boolean = DeepSeekVoiceProtocol.isOfficialHost(base)
    }
}

/** [FEAT-261114-09] The wire rules of DeepSeek speech. Pure: no Android, no network. */
object DeepSeekVoiceProtocol {

    const val MARKER = "api.deepseek.com"
    const val ORIGIN = "https://api.deepseek.com"

    /** The two voices of the API; `stella` is its default. Also the seed entry ids. */
    const val DEFAULT_VOICE = "stella"
    const val MALE_VOICE = "tide"

    /** The ASR seed entry. The API has no model field: this id is never sent. */
    const val ASR_ENTRY_ID = "deepseek-asr"

    /** `format: "pcm"` is 24 kHz 16-bit mono. */
    const val TTS_SAMPLE_RATE = 24_000

    const val ASR_SAMPLE_RATE = 16_000

    /** The API takes 120 s a request; pieces stay under it. */
    const val MAX_SEGMENT_SECONDS = 110

    /**
     * [FIX-261115-10] Whether [base] points at DeepSeek's own host. The host
     * is compared, not the text: a relay whose URL merely contains
     * "api.deepseek.com" (in its path, or as part of a longer host name) used
     * to match, and the relay's key was then sent to DeepSeek. A base written
     * without a scheme is read as https.
     */
    fun isOfficialHost(base: String?): Boolean {
        val trimmed = base?.trim()?.lowercase(Locale.ROOT).orEmpty()
        if (trimmed.isEmpty()) return false
        val withScheme = if ("://" in trimmed) trimmed else "https://$trimmed"
        return withScheme.toHttpUrlOrNull()?.host == MARKER
    }

    /**
     * `scheme://host[:port]` of a configured base. DeepSeek's host is always
     * reached over https on its default port; any other host (a test server)
     * keeps its own origin.
     */
    fun origin(base: String): String {
        val trimmed = base.trim()
        if (isOfficialHost(trimmed)) return ORIGIN
        val url = trimmed.toHttpUrlOrNull() ?: return ORIGIN
        val port = if (url.port != okhttp3.HttpUrl.defaultPort(url.scheme)) ":${url.port}" else ""
        return "${url.scheme}://${url.host}$port"
    }

    /**
     * The voice to send for a selected entry. Read-aloud sends the entry id as
     * the voice; an empty one, or the ASR entry picked by mistake, is the
     * default voice. Any other id is passed on, so a voice DeepSeek adds later
     * works as a custom model.
     */
    fun voiceId(entry: String?): String {
        val id = entry?.trim().orEmpty()
        return if (id.isEmpty() || id == ASR_ENTRY_ID) DEFAULT_VOICE else id
    }

    /** Markdown is cleaned on the device (VoiceTextSanitizer), so the server filter is off. */
    fun speechBody(text: String, entry: String?): JSONObject = JSONObject()
        .put("text", text)
        .put("voice_id", voiceId(entry))
        .put("format", "pcm")
        .put("filter_markdown", false)

    fun parseTranscript(data: ByteArray): VoiceInputResponse {
        val obj = runCatching { JSONObject(String(data, Charsets.UTF_8)) }.getOrNull()
        if (obj == null || !obj.has("text") || obj.isNull("text")) {
            throw VoiceProviderException.Parse("Unexpected DeepSeek ASR response")
        }
        val ms = if (obj.has("duration_ms")) obj.optDouble("duration_ms") else Double.NaN
        return VoiceInputResponse(
            text = obj.getString("text"),
            durationSeconds = if (ms.isNaN()) null else ms / 1000.0,
        )
    }

    /**
     * Texts of consecutive pieces as one transcript. A space goes between two
     * pieces where a word of a spaced script begins after another such word
     * or after Latin punctuation ("Done." + "Next"); Chinese, Japanese and
     * Thai text and their punctuation join directly.
     */
    fun joinTranscripts(texts: List<String>): String {
        val out = StringBuilder()
        for (raw in texts) {
            val t = raw.trim()
            if (t.isEmpty()) continue
            if (out.isNotEmpty() && isSpacedWordChar(t.first()) &&
                (isSpacedWordChar(out.last()) || out.last() in ".,!?;:")
            ) {
                out.append(' ')
            }
            out.append(t)
        }
        return out.toString()
    }

    private fun isSpacedWordChar(c: Char): Boolean {
        if (!c.isLetterOrDigit()) return false
        val block = Character.UnicodeScript.of(c.code)
        return block != Character.UnicodeScript.HAN && block != Character.UnicodeScript.HIRAGANA &&
            block != Character.UnicodeScript.KATAKANA && block != Character.UnicodeScript.THAI
    }

    // -- Errors ----------------------------------------------------------------

    /** The body says the text or audio failed content review. */
    fun isContentRisk(body: ByteArray?): Boolean {
        val text = body?.let { runCatching { String(it, Charsets.UTF_8) }.getOrNull() } ?: return false
        return text.contains("Content Exists Risk", ignoreCase = true)
    }

    /**
     * The exception for a status the user can act on, or null to keep the
     * existing handling: 401 / 403 are "check the API key" before this is
     * reached, and 503 / 504 stay plain HTTP errors, which are retried.
     */
    fun failure(status: Int, body: ByteArray?): VoiceProviderException? {
        val reason = when (status) {
            400 -> {
                if (isContentRisk(body)) {
                    return VoiceProviderException.ContentRejected(
                        CustomVoiceProtocols.failure("DeepSeek", "400", CustomVoiceProtocols.reasonDeepSeekRejected),
                    )
                }
                VoiceProviderException.serverMessage(body) ?: return null
            }
            408, 413 -> CustomVoiceProtocols.reasonDeepSeekTooLong
            429 -> CustomVoiceProtocols.reasonDeepSeekBusy
            else -> return null
        }
        return VoiceProviderException.Service(CustomVoiceProtocols.failure("DeepSeek", "$status", reason))
    }

    // -- Audio for upload --------------------------------------------------------

    /** 16-bit PCM samples of one channel layout, as read from a WAV file. */
    class Pcm(val sampleRate: Int, val channels: Int, val data: ByteArray)

    /**
     * The PCM of a canonical 16-bit PCM WAV, or null for anything else
     * (another codec or sample size, no `data` chunk): that audio is sent as
     * it is and the server decides.
     */
    fun readWav(wav: ByteArray): Pcm? {
        if (wav.size < 12) return null
        if (String(wav, 0, 4, Charsets.US_ASCII) != "RIFF" || String(wav, 8, 4, Charsets.US_ASCII) != "WAVE") return null
        val buf = ByteBuffer.wrap(wav).order(ByteOrder.LITTLE_ENDIAN)
        var pos = 12
        var rate = 0
        var channels = 0
        var ok = false
        while (pos + 8 <= wav.size) {
            val id = String(wav, pos, 4, Charsets.US_ASCII)
            val declared = buf.getInt(pos + 4).toLong() and 0xFFFFFFFFL
            val start = pos + 8
            if (id == "fmt " && start + 16 <= wav.size) {
                val format = buf.getShort(start).toInt() and 0xFFFF
                channels = buf.getShort(start + 2).toInt() and 0xFFFF
                rate = buf.getInt(start + 4)
                val bits = buf.getShort(start + 14).toInt() and 0xFFFF
                // 0xFFFE is WAVE_FORMAT_EXTENSIBLE, used for plain PCM too.
                ok = (format == 1 || format == 0xFFFE) && bits == 16 && channels in 1..8 && rate > 0
            } else if (id == "data") {
                if (!ok) return null
                // A streamed file's length is a placeholder: take what is there.
                val available = wav.size - start
                var size = if (declared > available) available else declared.toInt()
                size -= size % (2 * channels)
                return Pcm(rate, channels, wav.copyOfRange(start, start + size))
            }
            val next = start.toLong() + declared + (declared and 1L)
            if (next > wav.size || next <= pos) break
            pos = next.toInt()
        }
        return null
    }

    /** [pcm] as 16 kHz mono: channels averaged, then resampled linearly. */
    fun toMono16k(pcm: Pcm): ByteArray {
        val frames = pcm.data.size / (2 * pcm.channels)
        val src = ByteBuffer.wrap(pcm.data).order(ByteOrder.LITTLE_ENDIAN)
        val mono = ShortArray(frames)
        for (i in 0 until frames) {
            var sum = 0
            for (c in 0 until pcm.channels) sum += src.getShort((i * pcm.channels + c) * 2)
            mono[i] = (sum / pcm.channels).toShort()
        }
        val out: ShortArray = if (pcm.sampleRate == ASR_SAMPLE_RATE || frames == 0) {
            mono
        } else {
            val n = (frames.toLong() * ASR_SAMPLE_RATE / pcm.sampleRate).toInt()
            val step = pcm.sampleRate.toDouble() / ASR_SAMPLE_RATE
            ShortArray(n) { i ->
                val at = i * step
                val a = at.toInt().coerceAtMost(frames - 1)
                val b = (a + 1).coerceAtMost(frames - 1)
                val f = at - a
                (mono[a] * (1 - f) + mono[b] * f).toInt().toShort()
            }
        }
        val bytes = ByteBuffer.allocate(out.size * 2).order(ByteOrder.LITTLE_ENDIAN)
        out.forEach { bytes.putShort(it) }
        return bytes.array()
    }

    /** 16 kHz mono PCM cut into pieces of at most [maxSeconds], none empty. */
    fun splitPcm(pcm: ByteArray, maxSeconds: Int = MAX_SEGMENT_SECONDS): List<ByteArray> {
        val max = ASR_SAMPLE_RATE * 2 * maxSeconds
        if (pcm.size <= max) return listOf(pcm)
        val pieces = ArrayList<ByteArray>()
        var from = 0
        while (from < pcm.size) {
            val to = minOf(from + max, pcm.size)
            pieces.add(pcm.copyOfRange(from, to))
            from = to
        }
        return pieces
    }

    /**
     * The files to upload for one take, in order: 16 kHz mono 16-bit WAV, each
     * within the length limit. Audio that is not 16-bit PCM WAV is one file,
     * unchanged.
     */
    fun uploadPieces(audio: ByteArray, maxSeconds: Int = MAX_SEGMENT_SECONDS): List<ByteArray> {
        val pcm = readWav(audio) ?: return listOf(audio)
        return splitPcm(toMono16k(pcm), maxSeconds).map { VoiceProvider.wrapPcm16InWav(it, ASR_SAMPLE_RATE) }
    }
}
