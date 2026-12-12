package com.openminis.app.provider

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.logging.AppLogger
import java.io.ByteArrayOutputStream

/**
 * Per-message inline-image byte budget — mirrors iOS AIChatViewModel.swift
 * kPerImageMaxBytes / kMessageImageMaxBytes (commit b830360).
 *
 * Anthropic returns HTTP 413 ("Downloaded image content cannot exceed 30MB")
 * when the request's total inline image payload exceeds the provider cap.
 * Pre-T-imgsize we only resized each attachment to a max-edge of 2000px at
 * JPEG q=85, which is *resolution* budgeting and does nothing for byte size
 * when the source is a 12MP HEIC. We now enforce a real byte cap at two
 * layers:
 *
 *   1. Composer (ChatViewModel.prepareUserAttachments) — runs the user's
 *      brand-new attachments through [compressUnderBudget] so every part is
 *      ≤ MAX_PER_IMAGE_BYTES, then tallies cumulative bytes and drops the
 *      tail with a Snackbar notice once MAX_TOTAL_BYTES is exceeded.
 *      Both caps are measured in base64 bytes — see [estimatedBase64Length].
 *   2. Provider boundary (AnthropicProvider / OpenAIProvider) — belt and
 *      braces for history image parts that bypass the composer (e.g. tool
 *      results screenshot bytes, restored sessions, retry-after-edit). Each
 *      oversize part is silently re-encoded in-place via [compressBytes].
 *
 * URL HEAD pre-check (spec §2.b) intentionally omitted — both Android
 * providers always base64-inline image bytes (no remote URL forwarding),
 * mirroring the iOS finding in commit b830360.
 */
object ImageBudget {
    /**
     * [T-image-budget-base64] Every cap below is a budget on the bytes that
     * actually leave the device, and images leave base64-inlined inside the
     * request JSON — never as raw bytes. Base64 costs 4 bytes per 3, so a
     * budget policed against raw sizes silently permits ~1.333x what it
     * claims: 25 MB of raw image is ~33.3 MB on the wire, past the 32 MB
     * gateway limit that reported "request too large" before the text
     * history and tool schemas are even counted.
     *
     * So the constants keep their values and their meaning — a ceiling on
     * transmitted bytes — and every comparison converts the raw size with
     * [estimatedBase64Length] first. Chosen over simply scaling the numbers
     * down by 1/1.333 because the expansion applies per image: clamping N
     * images each just under a scaled cap accumulates N rounding errors,
     * while converting at the comparison is exact and leaves one obvious
     * place to reason about.
     */
    fun estimatedBase64Length(rawBytes: Int): Long = estimatedBase64Length(rawBytes.toLong())

    /** Long overload — request-level tallies sum well past Int range. */
    fun estimatedBase64Length(rawBytes: Long): Long = ((rawBytes + 2) / 3) * 4

    /**
     * Single image ceiling, in transmitted (base64) bytes.
     *
     * NOTE the asymmetry with [compressUnderBudget]: the ladder there
     * measures the *raw* JPEG it produces, so callers pass it a raw-byte
     * target derived from this cap, not the cap itself.
     */
    const val MAX_PER_IMAGE_BYTES = 5L * 1024 * 1024

    /**
     * The raw-byte target that encodes to [MAX_PER_IMAGE_BYTES]. The
     * compressor works in raw bytes, so the base64 budget has to be
     * converted back before it can be used as a compression goal.
     */
    const val MAX_PER_IMAGE_RAW_BYTES = MAX_PER_IMAGE_BYTES / 4 * 3

    /** Cumulative inline-image bytes per user message, base64-measured. */
    const val MAX_TOTAL_BYTES = 25L * 1024 * 1024

    /**
     * Cumulative inline-image bytes across ALL messages in a single
     * request body. Mirrors the per-message cap but applies at the
     * request boundary so a long history accumulating images from
     * multiple turns (browser screenshots, attachments, read_image
     * results) cannot push the request past the cap that triggered
     * factory.pub / Anthropic gateways to silently return 200 +
     * empty SSE with `finish_reason=stop`. Eldest images are elided
     * to text placeholders first.
     *
     * Base64-measured, like the caps above.
     */
    const val MAX_REQUEST_BYTES = 25L * 1024 * 1024

    /**
     * [FIX-261029-04] Images one request carries at most, newest first - the
     * keep-20 iOS (`kImageContextKeepCount`) and Windows (`trim_history_images`)
     * already apply. Android applies it here, per request, so the stored
     * history keeps every image.
     */
    const val MAX_REQUEST_IMAGES = 20

    /**
     * [FIX-261029-04] What one request may carry in images. The default is
     * [MAX_REQUEST_BYTES] and [MAX_REQUEST_IMAGES]; a session whose provider
     * refused a request as too large steps down ([ImageBudgetLadder]).
     *
     * @property perImageBytes Base64 size above which an image is left out;
     *   null = no cap beyond [MAX_PER_IMAGE_BYTES].
     */
    data class RequestLimits(
        val totalBytes: Long = MAX_REQUEST_BYTES,
        val perImageBytes: Long? = null,
        val maxCount: Int = MAX_REQUEST_IMAGES,
    ) {
        val isDefault: Boolean get() = this == DEFAULT

        companion object {
            val DEFAULT = RequestLimits()
        }
    }

    /** Default re-encode target longest edge in pixels. */
    const val MAX_EDGE_PX = 2000

    /** Default re-encode JPEG quality (0-100). */
    const val JPEG_QUALITY = 80

    private const val TAG = "ImageBudget"

    /**
     * [T-image-real-tests] Every Android graphics call the image functions
     * make — here, in ReadImageTool and in [resizeJpegToMaxEdge] — goes
     * through this seam, so a JVM test can plug in a real decoder (the unit-test
     * android.jar decodes nothing). Production always uses [AndroidImageCodec],
     * which forwards each call to exactly the BitmapFactory / Bitmap call the
     * code made before the seam existed.
     */
    @Volatile
    internal var codec: ImageCodec = AndroidImageCodec

    /**
     * Resize a JPEG so its longest edge is at most `maxEdge` px. Returns null
     * if already within bounds. Mirrors iOS AIChatViewModel.resizedImageData.
     *
     * [T-image-real-tests] Moved verbatim from ChatViewModel (browser_use
     * screenshots), graphics calls through [codec].
     */
    fun resizeJpegToMaxEdge(data: ByteArray, maxEdge: Int): ByteArray? {
        val codec = codec
        val bmp = codec.decode(data) ?: return null
        val longest = maxOf(codec.width(bmp), codec.height(bmp))
        if (longest <= maxEdge) { codec.recycle(bmp); return null }
        val scale = maxEdge.toFloat() / longest
        val w = (codec.width(bmp) * scale).toInt()
        val h = (codec.height(bmp) * scale).toInt()
        val resized = codec.scale(bmp, w, h)
        codec.recycle(bmp)
        val out = java.io.ByteArrayOutputStream()
        codec.compress(resized, png = false, quality = 85, out = out)
        codec.recycle(resized)
        return out.toByteArray()
    }

    /**
     * (maxEdge, quality) candidates the per-image compressor walks until the
     * output fits under [MAX_PER_IMAGE_RAW_BYTES]. Mirrors the iOS ladder from
     * AIChatViewModel.swift compressedImageDataUnderBudget(...).
     */
    private val LADDER: List<Pair<Int, Int>> = listOf(
        2000 to 80,
        1600 to 75,
        1280 to 70,
        1024 to 65,
        896 to 55,
        768 to 50,
        640 to 45,
    )

    /**
     * Re-encode [input] to a JPEG with max longest edge [maxEdge] at JPEG
     * quality [q]. Returns the original bytes on decode/encode failure
     * (caller's existing payload is always safer than dropping the image).
     */
    fun compressBytes(input: ByteArray, maxEdge: Int = MAX_EDGE_PX, q: Int = JPEG_QUALITY): ByteArray {
        if (input.isEmpty()) return input
        return try {
            // Two-pass decode mirroring PhotosOffloadHandler.copyResized — sampled
            // bounds first to keep the in-memory bitmap proportional to maxEdge,
            // then scaled to the exact target after decode.
            val codec = codec
            val (w0, h0) = codec.bounds(input)
            if (w0 <= 0 || h0 <= 0) return input
            var sample = 1
            while (w0 / sample > maxEdge * 2 || h0 / sample > maxEdge * 2) sample *= 2
            val decoded = codec.decode(input, sample)
                ?: return input
            val scale = minOf(
                maxEdge.toFloat() / codec.width(decoded),
                maxEdge.toFloat() / codec.height(decoded),
                1f,
            )
            val out = if (scale < 1f) {
                codec.scale(
                    decoded,
                    (codec.width(decoded) * scale).toInt().coerceAtLeast(1),
                    (codec.height(decoded) * scale).toInt().coerceAtLeast(1),
                )
            } else decoded
            val baos = ByteArrayOutputStream()
            codec.compress(out, png = false, quality = q.coerceIn(1, 100), out = baos)
            if (out !== decoded) codec.recycle(out)
            codec.recycle(decoded)
            baos.toByteArray()
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "compressBytes failed (${input.size}B → keeping original): ${t.message}")
            input
        }
    }

    // -- [T-android-image-downscale-parity] One ≤MAX_EDGE_PX copy for the model --

    /** An image fitted within [MAX_EDGE_PX] for the model, with both sizes for the note. */
    class Downscaled(
        val bytes: ByteArray,
        val mimeType: String,
        val originalWidth: Int,
        val originalHeight: Int,
        val width: Int,
        val height: Int,
    )

    /**
     * Target size when [w]×[h] must fit within [maxEdge] on its longest side,
     * or null when it already fits (or the size is unknown). Pure, so the
     * arithmetic is testable without a Bitmap.
     */
    internal fun fitWithin(w: Int, h: Int, maxEdge: Int): Pair<Int, Int>? {
        if (w <= 0 || h <= 0) return null
        val longest = maxOf(w, h)
        if (longest <= maxEdge) return null
        val scale = maxEdge.toDouble() / longest
        return Pair(
            maxOf(1, Math.round(w * scale).toInt()),
            maxOf(1, Math.round(h * scale).toInt()),
        )
    }

    /**
     * [T-android-image-downscale-parity] Fit an image within [maxEdge] for the
     * model. The ONE downscale used both when a message is first sent and when
     * its history is rebuilt from the saved original after a restart, so every
     * turn resends the same reduced image — what iOS does by persisting the
     * reduced copy it sent (AIChatViewModel+Persistence saveMedia).
     *
     * Field report: DeepSeek 400 "unsupported image" on every turn after a
     * restart for a 1264×23545 long screenshot. First send fitted it within
     * 2000 px and worked; the reload path replayed the full-size original (the
     * byte budget only shrinks images over 3.75 MB, this one was 1.6 MB) and
     * DeepSeek rejects an image that tall, reporting it as a format problem.
     *
     * Keeps PNG as PNG, everything else becomes JPEG q85 — the rule the old
     * composer resize used. Decodes with inSampleSize first so a long
     * screenshot is not materialised at full size (1264×23545 is ~119 MB as a
     * bitmap). Null when the image already fits or cannot be decoded.
     */
    fun downscaleForModel(input: ByteArray, maxEdge: Int = MAX_EDGE_PX): Downscaled? {
        if (input.isEmpty()) return null
        return try {
            val codec = codec
            val (w0, h0) = codec.bounds(input)
            val (tw, th) = fitWithin(w0, h0, maxEdge) ?: return null
            var sample = 1
            while (w0 / (sample * 2) >= tw && h0 / (sample * 2) >= th) sample *= 2
            val decoded = codec.decode(input, sample) ?: return null
            val scaled = codec.scale(decoded, tw, th)
            val png = sniffFormat(input) == ImageFormat.PNG
            val baos = ByteArrayOutputStream()
            codec.compress(scaled, png = png, quality = 85, out = baos)
            if (scaled !== decoded) codec.recycle(scaled)
            codec.recycle(decoded)
            Downscaled(
                baos.toByteArray(),
                if (png) ImageFormat.PNG.mimeType!! else ImageFormat.JPEG.mimeType!!,
                w0, h0, tw, th,
            )
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "downscaleForModel failed (${input.size}B): ${t.message}")
            null
        }
    }

    /**
     * Restored history images come from a file; key the cache by that file
     * (path + size + mtime) so rerun / retry / reload do not decode the same
     * long screenshot again. Only images that needed a downscale are cached.
     */
    private val restoredDownscaleCache = object : LinkedHashMap<String, Downscaled>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Downscaled>?) = size > 16
    }

    fun downscaleForModel(file: java.io.File, bytes: ByteArray): Downscaled? {
        val key = "${file.absolutePath}|${file.length()}|${file.lastModified()}"
        synchronized(restoredDownscaleCache) { restoredDownscaleCache[key] }?.let { return it }
        val out = downscaleForModel(bytes) ?: return null
        synchronized(restoredDownscaleCache) { restoredDownscaleCache[key] = out }
        return out
    }

    // -- [PERF-261121-08] The model's copy, made from the stored file ---------

    /**
     * An image no larger than [MAX_EDGE_PX] on its longest side is sent as its
     * own bytes. Read whole, that is safe up to this size: a still image of
     * that many pixels is at most MAX_EDGE_PX x MAX_EDGE_PX x 4 bytes even
     * uncompressed. A file with small dimensions that is larger than this is
     * an animation or carries bulk that is not picture (a multi-frame GIF,
     * embedded data); it is re-encoded from its first frame instead of read.
     */
    const val PASSTHROUGH_MAX_BYTES = MAX_EDGE_PX.toLong() * MAX_EDGE_PX * 4

    /**
     * A file the decoder cannot read is still sent as its own bytes when it
     * is small - the model may know a format this device does not (that is
     * what happened before, at any size). Over [MAX_PER_IMAGE_RAW_BYTES] it
     * could not be sent anyway: the byte budget cannot shrink what it cannot
     * decode, and the providers refuse a single image above that size. Such
     * a file is kept as a file and not sent as a picture.
     */
    const val UNDECODABLE_PASSTHROUGH_MAX_BYTES = MAX_PER_IMAGE_RAW_BYTES

    /** What the model gets for an image stored at a path. */
    sealed class ModelImage {
        /** [downscaled] is set when the bytes are a reduced copy (for the note). */
        class Ready(val bytes: ByteArray, val downscaled: Downscaled?) : ModelImage()

        /** Not sent as a picture: it cannot be decoded and is too large to pass on as it is. */
        object Unreadable : ModelImage()
    }

    /**
     * [PERF-261121-08] (OpenMinis/OpenMinis#593) The model's copy of the
     * image stored at [file], made WITHOUT reading the file whole.
     *
     * The send path and the history rebuild used to read the original into a
     * byte array (up to the 100 MB image limit) and decode from that, so the
     * heap held the file once and its bitmap on top. Here the size is read
     * from the file, the decoder reads the file itself at a sample rate that
     * lands just above the target, and only an image that is sent unchanged
     * is read - and that one is bounded ([PASSTHROUGH_MAX_BYTES]).
     *
     * The result is the same as [downscaleForModel] gave for the same bytes:
     * same target size, same sample rate, same PNG-stays-PNG / JPEG q85 rule.
     * Both callers use this one function, so every turn still resends the
     * image the first send used ([T-android-image-downscale-parity]).
     */
    fun modelImageFromFile(file: java.io.File, maxEdge: Int = MAX_EDGE_PX): ModelImage {
        val size = file.length()
        val codec = codec
        val (w0, h0) = try { codec.boundsOfFile(file.absolutePath) } catch (t: Throwable) { Pair(-1, -1) }
        if (w0 <= 0 || h0 <= 0) {
            // The decoder cannot read it.
            if (size > UNDECODABLE_PASSTHROUGH_MAX_BYTES) {
                AppLogger.warning(TAG, "modelImageFromFile: undecodable and ${size}B, not sent as a picture")
                return ModelImage.Unreadable
            }
            return ModelImage.Ready(file.readBytes(), null)
        }
        val head = readHead(file)
        val png = sniffFormat(head) == ImageFormat.PNG
        val target = fitWithin(w0, h0, maxEdge)
        if (target == null && size <= PASSTHROUGH_MAX_BYTES) return ModelImage.Ready(file.readBytes(), null)
        val (tw, th) = target ?: Pair(w0, h0)
        return try {
            var sample = 1
            while (w0 / (sample * 2) >= tw && h0 / (sample * 2) >= th) sample *= 2
            val decoded = codec.decodeFile(file.absolutePath, sample)
                ?: return unreadableOrSmall(file, size, "decode returned nothing")
            val scaled = if (target != null) codec.scale(decoded, tw, th) else decoded
            val baos = ByteArrayOutputStream()
            codec.compress(scaled, png = png, quality = 85, out = baos)
            if (scaled !== decoded) codec.recycle(scaled)
            codec.recycle(decoded)
            val mime = if (png) ImageFormat.PNG.mimeType!! else ImageFormat.JPEG.mimeType!!
            val bytes = baos.toByteArray()
            // Only a real reduction carries the "downscaled from" note.
            ModelImage.Ready(bytes, if (target != null) Downscaled(bytes, mime, w0, h0, tw, th) else null)
        } catch (t: Throwable) {
            // Includes OutOfMemoryError: the sampled bitmap is bounded, but a
            // device already short of memory can still refuse it.
            unreadableOrSmall(file, size, "${t.javaClass.simpleName}: ${t.message}")
        }
    }

    /** A decode that failed after its size was read: the bytes as they are when small, else not a picture. */
    private fun unreadableOrSmall(file: java.io.File, size: Long, why: String): ModelImage {
        AppLogger.warning(TAG, "modelImageFromFile failed (${size}B): $why")
        if (size > UNDECODABLE_PASSTHROUGH_MAX_BYTES) return ModelImage.Unreadable
        return try { ModelImage.Ready(file.readBytes(), null) } catch (t: Throwable) { ModelImage.Unreadable }
    }

    /** The first bytes of [file], enough for [sniffFormat]. */
    private fun readHead(file: java.io.File): ByteArray = try {
        file.inputStream().use { input ->
            val buf = ByteArray(32)
            var n = 0
            while (n < buf.size) {
                val r = input.read(buf, n, buf.size - n)
                if (r < 0) break
                n += r
            }
            buf.copyOf(n)
        }
    } catch (t: Throwable) { ByteArray(0) }

    /**
     * [modelImageFromFile] for a stored original that history rebuilds ask
     * for again and again: the reduced copy is kept by file identity (path +
     * size + mtime), as [downscaleForModel] (File, ByteArray) keeps it.
     */
    fun modelImageFromStoredFile(file: java.io.File): ModelImage {
        val key = "${file.absolutePath}|${file.length()}|${file.lastModified()}"
        synchronized(restoredDownscaleCache) { restoredDownscaleCache[key] }?.let { return ModelImage.Ready(it.bytes, it) }
        val out = modelImageFromFile(file)
        if (out is ModelImage.Ready && out.downscaled != null) {
            synchronized(restoredDownscaleCache) { restoredDownscaleCache[key] = out.downscaled }
        }
        return out
    }

    /**
     * [T-android-image-downscale-parity] Text placed right after a downscaled
     * image so the model knows it is looking at a reduced copy of something
     * much larger — otherwise a 107 px wide sliver of a long screenshot reads
     * as a tiny image rather than as an unreadable one. iOS has no such note
     * (it only states dimensions in the omitted-image placeholder,
     * imagePlaceholderText); the W×H spelling follows that placeholder.
     * English-only by design: model-facing text, not UI.
     */
    fun downscaleNote(d: Downscaled, linuxPath: String?): String = buildString {
        append("[Image downscaled before sending: the original is ")
        append(d.originalWidth).append('×').append(d.originalHeight)
        append(" px, shown here at ").append(d.width).append('×').append(d.height)
        append(" px, so fine detail and small text may be unreadable.")
        if (!linuxPath.isNullOrBlank()) append(" The full-size original is saved at ").append(linuxPath).append('.')
        append(']')
    }

    // -- [T-android-image-upload-format] Format + MIME at the provider boundary --

    /**
     * What an image's bytes actually are, read from its magic number. Only the
     * four formats with a [mimeType] can be sent: they are the set DeepSeek
     * names in its 400 ("webp, png, jpeg, and gif") and the set OpenAI and
     * Anthropic accept too.
     */
    enum class ImageFormat(val mimeType: String?) {
        JPEG("image/jpeg"),
        PNG("image/png"),
        GIF("image/gif"),
        WEBP("image/webp"),
        HEIF(null),
        AVIF(null),
        BMP(null),
        TIFF(null),
        UNKNOWN(null);

        val isUploadable: Boolean get() = mimeType != null
    }

    fun sniffFormat(b: ByteArray): ImageFormat {
        fun at(i: Int) = if (i < b.size) b[i].toInt() and 0xFF else -1
        fun ascii(from: Int, s: String) = s.indices.all { at(from + it) == s[it].code }
        return when {
            at(0) == 0xFF && at(1) == 0xD8 && at(2) == 0xFF -> ImageFormat.JPEG
            at(0) == 0x89 && ascii(1, "PNG") -> ImageFormat.PNG
            ascii(0, "GIF87a") || ascii(0, "GIF89a") -> ImageFormat.GIF
            ascii(0, "RIFF") && ascii(8, "WEBP") -> ImageFormat.WEBP
            ascii(4, "ftyp") && (ascii(8, "avif") || ascii(8, "avis")) -> ImageFormat.AVIF
            ascii(4, "ftyp") && listOf("heic", "heix", "hevc", "hevx", "heim", "heis", "mif1", "msf1")
                .any { ascii(8, it) } -> ImageFormat.HEIF
            ascii(0, "BM") -> ImageFormat.BMP
            ascii(0, "II*\u0000") || ascii(0, "MM\u0000*") -> ImageFormat.TIFF
            else -> ImageFormat.UNKNOWN
        }
    }

    /** An image ready to inline: [mimeType] always describes [bytes] as they are. */
    class UploadImage(val bytes: ByteArray, val mimeType: String) {
        fun base64(): String = java.util.Base64.getEncoder().encodeToString(bytes)
        fun dataUrl(): String = "data:$mimeType;base64,${base64()}"
    }

    /** Sent in place of an image that cannot be turned into an accepted format. */
    const val UNSENDABLE_IMAGE_PLACEHOLDER =
        "[Image omitted: its file format could not be converted to one this model accepts]"

    /**
     * [T-android-image-upload-format] The single gate every provider inlines an
     * image through: guarantee an accepted FORMAT, then the byte budget, and
     * label the result with the MIME of the bytes that actually go out.
     *
     * Field report: DeepSeek answered every turn of a conversation with 400
     * "You have uploaded an unsupported image". Reproduced on a Pixel 4a with a
     * HEIC photo, on both paths:
     *  - first send: the composer had re-encoded the 3000 px HEIC to JPEG but
     *    kept the attachment's `image/heic` label — DeepSeek validates the
     *    declared MIME, so valid JPEG bytes were rejected;
     *  - after a restart: history is rebuilt from the saved original, so the
     *    raw HEIC went out, and the old boundary only re-encoded images over
     *    the size budget.
     * Retry resent the identical body, so the conversation could not recover.
     *
     * Returns null only when an unaccepted format cannot be decoded here; the
     * caller then sends [UNSENDABLE_IMAGE_PLACEHOLDER] instead of the pixels.
     */
    fun prepareForUpload(input: ByteArray, declaredMime: String?): UploadImage? =
        prepareForUpload(input, declaredMime, ::transcodeCached, ::compressUnderBudget, ::fitCached)

    internal fun prepareForUpload(
        input: ByteArray,
        declaredMime: String?,
        transcode: (ByteArray) -> ByteArray?,
        budget: (ByteArray) -> ByteArray,
        // [T-android-image-downscale-parity] Fit within MAX_EDGE_PX; null = already fits.
        fit: (ByteArray) -> ByteArray? = { null },
    ): UploadImage? {
        if (input.isEmpty()) return null
        val sourceFormat = sniffFormat(input)
        val accepted = if (sourceFormat.isUploadable) input else {
            transcode(input) ?: run {
                if (sourceFormat == ImageFormat.UNKNOWN) {
                    // Not a format we can name, and it would not decode. Keep
                    // the pre-existing behaviour — send it as declared — rather
                    // than silently drop an image just because the sniffer does
                    // not know its header. Only a KNOWN-unaccepted format gets
                    // the placeholder: for those the 400 is certain.
                    AppLogger.warning(
                        TAG,
                        "[ImageFormat] unrecognized ${input.size}B (declared ${declaredMime ?: "none"}) " +
                            "did not decode — sending as declared",
                    )
                    val sized = budget(input)
                    val mime = sniffFormat(sized).mimeType ?: declaredMime ?: ImageFormat.JPEG.mimeType!!
                    return UploadImage(sized, mime)
                }
                AppLogger.warning(
                    TAG,
                    "[ImageFormat] $sourceFormat (declared ${declaredMime ?: "none"}, ${input.size}B) " +
                        "could not be decoded — sending a text placeholder instead",
                )
                return null
            }
        }
        // [T-android-image-downscale-parity] Backstop for any path that did not
        // already fit the image (tool results, images added outside the composer):
        // an accepted format can still be rejected for its size — DeepSeek 400s a
        // 1264×23545 JPEG as "unsupported image".
        val fitted = fit(accepted)?.also {
            AppLogger.info(TAG, "[ImageFormat] fitted within ${MAX_EDGE_PX}px: ${accepted.size}B → ${it.size}B")
        } ?: accepted
        val sized = budget(fitted)
        val finalFormat = sniffFormat(sized)
        // The budget ladder only ever emits JPEG or returns its input, so this
        // is always uploadable; guard anyway rather than send a wrong label.
        val mime = finalFormat.mimeType ?: return null
        if (sourceFormat != finalFormat || !sameMime(declaredMime, mime)) {
            AppLogger.info(
                TAG,
                "[ImageFormat] declared=${declaredMime ?: "none"} source=$sourceFormat " +
                    "${input.size}B → sending $mime ${sized.size}B",
            )
        }
        return UploadImage(sized, mime)
    }

    private fun sameMime(declared: String?, actual: String): Boolean {
        val d = declared?.trim()?.lowercase() ?: return false
        return d == actual || (actual == "image/jpeg" && d == "image/jpg")
    }

    /**
     * Decode an unaccepted format (HEIC/HEIF, AVIF, BMP, …) and re-encode it as
     * JPEG at the composer's resolution. Null when decoding fails —
     * [compressBytes] signals that by returning its input unchanged.
     */
    private fun transcodeToJpeg(input: ByteArray): ByteArray? {
        val out = compressBytes(input, MAX_EDGE_PX, JPEG_QUALITY)
        return out.takeIf { it !== input && sniffFormat(it) == ImageFormat.JPEG }
    }

    /**
     * History images are the same ByteArray instance on every turn, and each
     * turn rebuilds the whole request — without this a single HEIC in history
     * would be decoded again on every send. Arrays hash by identity, so a
     * WeakHashMap keyed by the source array drops entries with the history.
     */
    private val transcodeCache = java.util.WeakHashMap<ByteArray, ByteArray>()

    /** Identity-keyed like [transcodeCache]; NO_FIT marks "measured, already fits". */
    private val fitCache = java.util.WeakHashMap<ByteArray, Any>()
    private val NO_FIT = Any()

    private fun fitCached(input: ByteArray): ByteArray? {
        when (val hit = synchronized(fitCache) { fitCache[input] }) {
            NO_FIT -> return null
            is ByteArray -> return hit
        }
        val out = downscaleForModel(input)?.bytes
        synchronized(fitCache) { fitCache[input] = out ?: NO_FIT }
        return out
    }

    private fun transcodeCached(input: ByteArray): ByteArray? {
        synchronized(transcodeCache) { transcodeCache[input] }?.let { return it }
        val out = transcodeToJpeg(input) ?: return null
        synchronized(transcodeCache) { transcodeCache[input] = out }
        return out
    }

    /**
     * Try increasingly aggressive (maxEdge, quality) candidates until the
     * re-encoded JPEG fits under [targetMaxBytes]. Returns the smallest
     * encoding produced when no candidate fits — never returns null because
     * "send something" beats "fail the request".
     *
     * Re-encodes from the original bytes on each candidate so the JPEG never
     * compounds artifacts.
     *
     * [T-image-budget-base64] [targetMaxBytes] is RAW bytes — this ladder
     * measures the JPEG it just produced, which has not been base64'd yet.
     * The default is therefore [MAX_PER_IMAGE_RAW_BYTES], the raw size that
     * encodes to [MAX_PER_IMAGE_BYTES]. Passing the base64 cap here would
     * compress to 5 MB raw and put ~6.7 MB on the wire — the exact overshoot
     * this change exists to remove, and the shape the provider-boundary
     * callers (Anthropic / OpenAI / Gemini) rely on by taking the default.
     */
    fun compressUnderBudget(input: ByteArray, targetMaxBytes: Long = MAX_PER_IMAGE_RAW_BYTES): ByteArray {
        if (input.size <= targetMaxBytes) return input
        var best: ByteArray = input
        var bestSize = input.size
        for ((edge, q) in LADDER) {
            val candidate = compressBytes(input, edge, q)
            if (candidate.size < bestSize) {
                best = candidate
                bestSize = candidate.size
            }
            if (candidate.size.toLong() <= targetMaxBytes) {
                AppLogger.info(TAG, "compressUnderBudget hit: ${input.size}B → ${candidate.size}B (edge=$edge q=$q)")
                return candidate
            }
        }
        AppLogger.warning(TAG, "compressUnderBudget exhausted ladder: ${input.size}B → ${best.size}B (target=${targetMaxBytes}B)")
        return best
    }

    /** Result of [applyMessageBudget]. */
    data class BudgetResult(
        /** Image bytes ready to send, in original order, dropped tail removed. */
        val keptBytes: List<ByteArray>,
        /** Number of parts whose bytes were re-encoded by the ladder. */
        val compressedCount: Int,
        /** Number of tail parts dropped because the cumulative cap was hit. */
        val droppedCount: Int,
        /** Final total payload bytes after compression + drop. */
        val totalBytes: Long,
    ) {
        val mutated: Boolean get() = compressedCount > 0 || droppedCount > 0
    }

    /**
     * Walk [bytesIn] and produce a budgeted output:
     *  - Each oversize part is run through [compressUnderBudget] first.
     *  - Then cumulative bytes are summed; once the running total would
     *    exceed [MAX_TOTAL_BYTES] the remaining tail is dropped.
     */
    fun applyMessageBudget(bytesIn: List<ByteArray>): BudgetResult {
        if (bytesIn.isEmpty()) return BudgetResult(emptyList(), 0, 0, 0L)
        val kept = ArrayList<ByteArray>(bytesIn.size)
        var compressed = 0
        var dropped = 0
        var running = 0L
        for (part in bytesIn) {
            // [T-image-budget-base64] Compare what the wire will carry, not
            // what the decoder holds. `compressUnderBudget` is given the raw
            // equivalent of the cap because its ladder measures raw JPEG.
            val sized = if (estimatedBase64Length(part.size) > MAX_PER_IMAGE_BYTES) {
                val c = compressUnderBudget(part, MAX_PER_IMAGE_RAW_BYTES)
                if (c.size != part.size) compressed += 1
                c
            } else part
            val sizedOnWire = estimatedBase64Length(sized.size)
            if (running + sizedOnWire > MAX_TOTAL_BYTES) {
                dropped += 1
                continue
            }
            kept.add(sized)
            running += sizedOnWire
        }
        if (dropped > 0 || compressed > 0) {
            AppLogger.info(
                TAG,
                "applyMessageBudget: in=${bytesIn.size} kept=${kept.size} compressed=$compressed dropped=$dropped total=${running}B",
            )
        }
        return BudgetResult(kept, compressed, dropped, running)
    }

    // ─── Request-level budget ──────────────────────────────────────────────

    /**
     * Identifies a single image part inside an outgoing request payload.
     * Used by providers to look up whether a part has been marked for
     * elision by [planRequestBudget]. The identity hash of the ByteArray
     * is sufficient — same bytes only ever appear once per request, and
     * different bytes hash uniquely enough that the worst-case collision
     * is "we keep one extra image past the budget" (safe).
     */
    @JvmInline
    value class ImagePartId(val identityHash: Int) {
        companion object {
            fun of(data: ByteArray): ImagePartId = ImagePartId(System.identityHashCode(data))
        }
    }

    /**
     * Image part scoped for budget planning. Lets the planner stay generic
     * over `LLMMessage.ImagePart` (current-turn user attachments) and
     * `AgentContentPart.ImageData` / `AgentContentPart.ToolResult.imageData`
     * (history image bytes) without depending on either type directly.
     */
    data class BudgetImage(
        val data: ByteArray,
        val linuxPath: String?,
        val mimeType: String,
        /**
         * [T-request-budget-post-gate] Base64 size of what the provider will
         * actually send for this image (the [prepareForUpload] output; 0 when
         * it goes out as a text placeholder). Null = not measured: the planner
         * falls back to the raw size clamped to [MAX_PER_IMAGE_BYTES].
         */
        val wireBytes: Long? = null,
    )

    /**
     * Result of [planRequestBudget].
     */
    data class RequestBudgetPlan(
        /** Identity hashes of image bytes that providers must NOT inline. */
        val droppedIds: Set<ImagePartId>,
        /** Map from dropped identity → original linux path (null if none). */
        val droppedPaths: Map<ImagePartId, String?>,
        /** Total bytes kept after planning (sum of per-image cap-clamped). */
        val keptBytes: Long,
        /** Total bytes elided. */
        val elidedBytes: Long,
        /** Number of images elided. */
        val droppedCount: Int,
        /** Total images considered (kept + dropped). */
        val totalCount: Int,
        /**
         * [T-request-budget-post-gate] Positions in the planned list that must
         * not be inlined. Unlike [droppedIds] (array identity, which can
         * collide and treats one array listed twice as one image) this names
         * each occurrence exactly.
         */
        val droppedIndices: Set<Int> = emptySet(),
        /** [FIX-261029-04] The largest kept image, base64-measured. */
        val largestKeptBytes: Long = 0L,
        /** [FIX-261029-04] Kept images that go out as bytes (a 0-byte placeholder is not one). */
        val keptCount: Int = 0,
        /** [FIX-261029-04] Dropped only because [RequestLimits.maxCount] newer images were kept. */
        val droppedForCount: Set<Int> = emptySet(),
        /** [FIX-261029-04] The limits it planned against, for the placeholder wording. */
        val limits: RequestLimits = RequestLimits(totalBytes = MAX_REQUEST_BYTES, maxCount = Int.MAX_VALUE),
    ) {
        val mutated: Boolean get() = droppedCount > 0
    }

    /**
     * Walk all candidate images in reverse chronological order (latest
     * first) and decide which can fit under [maxBytes]. Anything beyond
     * the cap is recorded in [RequestBudgetPlan.droppedIds] so providers
     * emit a text placeholder instead of base64 bytes.
     *
     * @param images Ordered eldest → latest. The planner reverses
     *   internally so the latest user input + most recent tool results
     *   are protected from elision.
     */
    fun planRequestBudget(
        images: List<BudgetImage>,
        maxBytes: Long = MAX_REQUEST_BYTES,
        // [FIX-261029-04] An image above this is left out; null = no cap.
        perImageBytes: Long? = null,
        // [FIX-261029-04] At most this many images go out as bytes, newest first.
        maxCount: Int = Int.MAX_VALUE,
    ): RequestBudgetPlan {
        val limits = RequestLimits(maxBytes, perImageBytes, maxCount)
        if (images.isEmpty()) {
            return RequestBudgetPlan(emptySet(), emptyMap(), 0L, 0L, 0, 0, limits = limits)
        }
        val dropped = HashSet<ImagePartId>()
        val droppedPaths = HashMap<ImagePartId, String?>()
        val droppedIndices = HashSet<Int>()
        var kept = 0L
        var elided = 0L
        var keptCount = 0
        var largest = 0L
        val forCount = HashSet<Int>()
        // Walk latest → eldest so most-recent images win the budget.
        for (index in images.indices.reversed()) {
            val img = images[index]
            val id = ImagePartId.of(img.data)
            // Per-image cap-clamped size, measured as base64 because that is
            // what [maxBytes] budgets. [T-image-budget-base64] The clamp is
            // applied after the conversion so it lands on the same ceiling a
            // provider-boundary `compressUnderBudget` would have produced.
            // [T-request-budget-post-gate] A measured wire size wins: it is what
            // the request really carries.
            val effectiveSize = img.wireBytes ?: minOf(estimatedBase64Length(img.data.size), MAX_PER_IMAGE_BYTES)
            // A 0-byte image already goes out as a text placeholder: it costs
            // nothing and is not one of the [maxCount] images.
            if (effectiveSize == 0L) continue
            val fitsBytes = kept + effectiveSize <= maxBytes &&
                (perImageBytes == null || effectiveSize <= perImageBytes)
            if (fitsBytes && keptCount >= maxCount) forCount.add(index)
            if (fitsBytes && keptCount < maxCount) {
                kept += effectiveSize
                keptCount += 1
                largest = maxOf(largest, effectiveSize)
            } else {
                dropped.add(id)
                droppedPaths[id] = img.linuxPath
                droppedIndices.add(index)
                elided += effectiveSize
            }
        }
        if (dropped.isNotEmpty()) {
            AppLogger.info(
                TAG,
                "planRequestBudget: in=${images.size} kept=${images.size - dropped.size} dropped=${dropped.size} keptBytes=${kept}B elidedBytes=${elided}B cap=${maxBytes}B perImage=${perImageBytes ?: "-"} maxCount=$maxCount",
            )
        }
        return RequestBudgetPlan(
            droppedIds = dropped,
            droppedPaths = droppedPaths,
            keptBytes = kept,
            elidedBytes = elided,
            droppedCount = droppedIndices.size,
            totalCount = images.size,
            droppedIndices = droppedIndices,
            largestKeptBytes = largest,
            keptCount = keptCount,
            droppedForCount = forCount,
            limits = limits,
        )
    }

    /**
     * [T-image-real-tests] Result of [applyRequestBudget]: [plan] is null when nothing was elided.
     * [FIX-261029-04] [sent] describes what goes out either way (the ladder's input).
     */
    class RequestBudgetApplied(
        val messages: List<LLMMessage>,
        val plan: RequestBudgetPlan?,
        val sent: SentImages = SentImages.NONE,
    )

    /** [FIX-261029-04] The images a request carries as bytes after the budget. */
    data class SentImages(val count: Int, val bytes: Long, val largestBytes: Long) {
        companion object {
            val NONE = SentImages(0, 0L, 0L)
        }
    }

    /**
     * [T-image-real-tests] Request-level image budget over a whole outgoing
     * history: elide the eldest images past [MAX_REQUEST_BYTES] to text
     * placeholders, spilling path-less ones under [resolveAttachmentsRoot]
     * (called only when something is dropped). Moved verbatim from
     * ChatViewModel.applyRequestImageBudget, which keeps the event and the log.
     */
    fun applyRequestBudget(
        messages: List<LLMMessage>,
        // [FIX-261029-04] Before the root so callers keep a trailing lambda.
        limits: RequestLimits = RequestLimits.DEFAULT,
        resolveAttachmentsRoot: () -> java.io.File?,
    ): RequestBudgetApplied {
        // Collect every image in chronological order so the planner can
        // walk in reverse and protect the most recent images.
        data class ImageRef(val msgIdx: Int, val partIdx: Int, val image: ImageBudget.BudgetImage)
        // [T-request-budget-post-gate] Each image is measured by what the
        // provider will send: the same gate every serializer inlines through
        // (format → fit → per-image byte ladder; its decodes are cached per
        // array, so the serializer reuses them). Measuring the raw bytes
        // instead dropped images the gate shrinks: six ~3.6 MB BMPs counted
        // ~29 MB and lost one, for a request that left at ~236 KB.
        fun measured(data: ByteArray, mime: String, path: String?) = ImageBudget.BudgetImage(
            data, path, mime,
            wireBytes = prepareForUpload(data, mime)?.let { estimatedBase64Length(it.bytes.size) } ?: 0L,
        )
        val images = mutableListOf<ImageRef>()
        messages.forEachIndexed { mi, msg ->
            msg.contentParts.forEachIndexed { pi, part ->
                when (part) {
                    is AgentContentPart.ImageData -> {
                        images.add(
                            ImageRef(
                                mi, pi,
                                measured(part.data, part.mimeType, part.linuxPath),
                            )
                        )
                    }
                    is AgentContentPart.ToolResult -> {
                        val img = part.imageData
                        if (img != null) {
                            images.add(
                                ImageRef(
                                    mi, pi,
                                    measured(img, part.imageMimeType ?: "image/jpeg", part.imageLinuxPath),
                                )
                            )
                        }
                    }
                    else -> Unit
                }
            }
        }
        if (images.isEmpty()) return RequestBudgetApplied(messages, null)

        val plan = ImageBudget.planRequestBudget(
            images.map { it.image },
            maxBytes = limits.totalBytes,
            perImageBytes = limits.perImageBytes,
            maxCount = limits.maxCount,
        )
        val sent = SentImages(plan.keptCount, plan.keptBytes, plan.largestKeptBytes)
        if (!plan.mutated) return RequestBudgetApplied(messages, null, sent)

        // For dropped images without a linuxPath, lazily spill to disk so
        // the placeholder still gives the model an addressable reference.
        val attachmentsRoot = resolveAttachmentsRoot()
        // [T-request-budget-post-gate] Keyed by position (message index + part
        // index via the planned list), not by array identity.
        val resolvedPaths = HashMap<Int, String?>()
        for ((id, ref) in images.withIndex()) {
            if (id !in plan.droppedIndices) continue
            val existing = ref.image.linuxPath
            if (existing != null) {
                resolvedPaths[id] = existing
            } else if (attachmentsRoot != null) {
                resolvedPaths[id] = ImageBudget.ensureSpillover(
                    attachmentsRoot, ref.image.data, ref.image.mimeType,
                )
            } else {
                resolvedPaths[id] = null
            }
        }

        // Build a new message list with dropped image parts replaced by
        // text placeholders. Same-message multiple drops collapse cleanly
        // because we never touch parts whose ids weren't in droppedIds.
        val byMsg = images.withIndex().groupBy { it.value.msgIdx }
        val mutated = messages.toMutableList()
        for ((mi, refs) in byMsg) {
            val msg = mutated[mi]
            val newParts = msg.contentParts.toMutableList()
            for ((id, ref) in refs) {
                if (id !in plan.droppedIndices) continue
                val path = resolvedPaths[id]
                val text = if (id in plan.droppedForCount) {
                    ImageBudget.olderImagePlaceholder(path, limits.maxCount)
                } else {
                    ImageBudget.elidedImagePlaceholder(path, limits)
                }
                val placeholder = AgentContentPart.Text(text)
                val originalPart = newParts[ref.partIdx]
                newParts[ref.partIdx] = when (originalPart) {
                    is AgentContentPart.ImageData -> placeholder
                    is AgentContentPart.ToolResult -> originalPart.copy(
                        // Strip the bytes but keep the structural ToolResult
                        // role; append the elision marker into content so
                        // the model sees it next to the rest of the tool
                        // output. linux path remains in the part for any
                        // subsequent diagnostic round-trip.
                        imageData = null,
                        imageMimeType = null,
                        content = originalPart.content +
                            (if (originalPart.content.isEmpty()) "" else "\n") +
                            text,
                    )
                    else -> originalPart
                }
            }
            mutated[mi] = msg.copy(contentParts = newParts)
        }

        return RequestBudgetApplied(mutated, plan, sent)
    }

    /**
     * Build the text placeholder a provider emits in place of an elided
     * image. The model gets a clear, actionable hint: this image was
     * dropped to fit the budget, and (if known) the linux path where the
     * bytes are still readable via [read_image]. Without a path the model
     * just sees that an image was elided and can ask the user to re-attach.
     */
    fun elidedImagePlaceholder(linuxPath: String?, limits: RequestLimits = RequestLimits.DEFAULT): String {
        // [FIX-261029-04] The default wording is unchanged; a stepped-down
        // budget names its real size, so the model does not re-read an image
        // that will be left out again.
        val budget = if (limits.totalBytes == MAX_REQUEST_BYTES && limits.perImageBytes == null) {
            "25MB request budget"
        } else {
            "the ${budgetLabel(limits)} request budget, lowered after the provider refused a larger request"
        }
        return if (linuxPath != null) {
            "[image elided to fit $budget. Original at $linuxPath — re-fetch with `read_image $linuxPath` if you need to see it.]"
        } else {
            "[image elided to fit $budget. Original bytes no longer addressable; ask the user to re-attach if needed.]"
        }
    }

    /** [FIX-261029-04] An image left out because [keep] newer ones were sent. */
    fun olderImagePlaceholder(linuxPath: String?, keep: Int): String =
        if (linuxPath != null) {
            "[older image elided: only the newest $keep images are sent. Original at $linuxPath — re-fetch with `read_image $linuxPath` if you need to see it.]"
        } else {
            "[older image elided: only the newest $keep images are sent. Original bytes no longer addressable; ask the user to re-attach if needed.]"
        }

    /** "8MB", "2MB, 512KB per image", "0MB". */
    internal fun budgetLabel(limits: RequestLimits): String {
        fun size(b: Long) = if (b >= 1024 * 1024) "${b / (1024 * 1024)}MB" else if (b > 0) "${b / 1024}KB" else "0MB"
        val per = limits.perImageBytes?.let { ", ${size(it)} per image" }.orEmpty()
        return size(limits.totalBytes) + per
    }

    /**
     * Lazily persist [data] to a session-scoped spillover dir under
     * `attachments/spillover/<sha1>.<ext>` so an elided image without a
     * pre-existing linux path can still be referenced from the text
     * placeholder. The spillover dir is bind-mounted to
     * `/var/minis/attachments/spillover/` inside iSH (same mount as
     * `attachments/uploads/`). Returns the iSH-visible linux path on
     * success, or null if the write failed (in which case the placeholder
     * falls back to the no-path variant).
     *
     * Idempotent: if the same bytes already exist on disk under the
     * sha1 prefix, returns the existing path without re-writing.
     */
    fun ensureSpillover(
        sessionAttachmentsDir: java.io.File,
        data: ByteArray,
        mimeType: String,
    ): String? {
        if (data.isEmpty()) return null
        val ext = when (mimeType.lowercase()) {
            "image/jpeg", "image/jpg" -> "jpg"
            "image/png" -> "png"
            "image/gif" -> "gif"
            "image/webp" -> "webp"
            "image/heic", "image/heif" -> "heic"
            else -> "bin"
        }
        val sha = try {
            val md = java.security.MessageDigest.getInstance("SHA-1")
            md.update(data)
            md.digest().joinToString("") { "%02x".format(it) }
        } catch (_: Exception) {
            // SHA-1 is required by the platform; fallback is just an
            // identity hash — collisions are tolerable here.
            System.identityHashCode(data).toString(16)
        }
        val spilloverDir = java.io.File(sessionAttachmentsDir, "spillover")
        if (!spilloverDir.exists()) {
            try {
                spilloverDir.mkdirs()
            } catch (e: Exception) {
                AppLogger.warning(TAG, "ensureSpillover mkdirs failed: ${e.message}")
                return null
            }
        }
        val file = java.io.File(spilloverDir, "$sha.$ext")
        if (!file.exists()) {
            try {
                file.writeBytes(data)
            } catch (e: Exception) {
                AppLogger.warning(TAG, "ensureSpillover write failed: ${e.message}")
                return null
            }
        }
        // Mirrors uploads mount (see ChatViewModel.prepareUserAttachments).
        return "/var/minis/attachments/spillover/$sha.$ext"
    }
}

/**
 * [T-image-real-tests] The graphics operations behind [ImageBudget.codec].
 * Bitmaps are opaque handles (`Any`) so a JVM implementation needs no
 * android.graphics types.
 */
internal interface ImageCodec {
    /** Bounds-only decode: (outWidth, outHeight) as BitmapFactory reports them. */
    fun bounds(input: ByteArray): Pair<Int, Int>

    /** Full decode at [inSampleSize]; null when it cannot be decoded. */
    fun decode(input: ByteArray, inSampleSize: Int): Any?

    /** Full decode with default options; null when it cannot be decoded. */
    fun decode(input: ByteArray): Any?

    /** Full decode of a file with default options; null when it cannot be decoded. */
    fun decodeFile(path: String): Any?

    /** [FIX-261121-02] Bounds-only decode of a file: (outWidth, outHeight), nothing allocated. */
    fun boundsOfFile(path: String): Pair<Int, Int>

    /** [FIX-261121-02] Decode of a file at [inSampleSize]; null when it cannot be decoded. */
    fun decodeFile(path: String, inSampleSize: Int): Any?

    fun width(bitmap: Any): Int

    fun height(bitmap: Any): Int

    /** Filtered scale to exactly [width]×[height]; may return [bitmap] itself. */
    fun scale(bitmap: Any, width: Int, height: Int): Any

    /** Encode as PNG when [png], else JPEG at [quality], into [out]. */
    fun compress(bitmap: Any, png: Boolean, quality: Int, out: java.io.OutputStream)

    fun recycle(bitmap: Any)
}

/** [T-image-real-tests] Production [ImageCodec]: the BitmapFactory / Bitmap calls, unchanged. */
internal object AndroidImageCodec : ImageCodec {
    override fun bounds(input: ByteArray): Pair<Int, Int> {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(input, 0, input.size, opts)
        return Pair(opts.outWidth, opts.outHeight)
    }

    override fun decode(input: ByteArray, inSampleSize: Int): Any? =
        BitmapFactory.decodeByteArray(input, 0, input.size, BitmapFactory.Options().apply { this.inSampleSize = inSampleSize })

    override fun decode(input: ByteArray): Any? = BitmapFactory.decodeByteArray(input, 0, input.size)

    override fun decodeFile(path: String): Any? = BitmapFactory.decodeFile(path)

    override fun boundsOfFile(path: String): Pair<Int, Int> {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, opts)
        return Pair(opts.outWidth, opts.outHeight)
    }

    override fun decodeFile(path: String, inSampleSize: Int): Any? =
        BitmapFactory.decodeFile(path, BitmapFactory.Options().apply { this.inSampleSize = inSampleSize })

    override fun width(bitmap: Any): Int = (bitmap as Bitmap).width

    override fun height(bitmap: Any): Int = (bitmap as Bitmap).height

    override fun scale(bitmap: Any, width: Int, height: Int): Any =
        Bitmap.createScaledBitmap(bitmap as Bitmap, width, height, true)

    override fun compress(bitmap: Any, png: Boolean, quality: Int, out: java.io.OutputStream) {
        (bitmap as Bitmap).compress(if (png) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG, quality, out)
    }

    override fun recycle(bitmap: Any) {
        (bitmap as Bitmap).recycle()
    }
}
