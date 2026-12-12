package com.openminis.app.data

/**
 * [FIX-261029-04] (OpenMinis#485) Recognises a provider refusing a request for
 * its BYTE size rather than its token count.
 *
 * A relay answered `[413] 请求体过大` to a long chat with screenshots. Nothing
 * classified it: [ContextOverflowGuard] wants length wording, so the turn fell
 * back to the next group member behind the same relay, got the same 413, and
 * Retry rebuilt the identical request - the session was wedged. The recovery
 * for a byte limit is to send fewer image bytes (see [ImageBudgetLadder]), not
 * to compact text or switch model.
 *
 * Three kinds, checked in this order so the existing token-overflow judgement
 * is never taken over:
 *  1. [ContextOverflowGuard.isContextOverflow] - the old "context too long";
 *     returned as null here, the caller handles it as before.
 *  2. [Kind.IMAGE] - one image is too big, or there are too many images.
 *  3. [Kind.PAYLOAD] - the whole request body is too big: any other 413, or
 *     body-size wording on another error status.
 *
 * Wording is matched only on error statuses that can carry it: auth, not
 * found, timeout and rate-limit statuses never do (OpenAI's 429 "Request too
 * large for gpt-4o ... tokens per min" is a quota, not a body size).
 * Keep the marker lists identical on iOS (ContextPolicy.swift) and Windows
 * (context_policy.rs).
 */
object RequestTooLargeGuard {

    enum class Kind { PAYLOAD, IMAGE }

    /** Statuses whose text is never about the request's size. */
    private val NEVER_SIZE_STATUSES = setOf(401, 403, 404, 408, 429)

    /** One image too big, or too many of them. Lower-case. */
    internal val IMAGE_MARKERS = listOf(
        "image too large",
        "image is too large",
        "image file is too large",
        "image exceeds", // Anthropic: "image exceeds 5 MB maximum: 6291456 bytes > 5242880 bytes"
        "image dimensions exceed", // Anthropic: "image dimensions exceed max allowed size: 8000 pixels"
        "too many images",
        "max bytes per data-uri", // DashScope: "Exceeded limit on max bytes per data-uri item"
        "图片过大",
        "图片太大",
        "图像过大",
        "图片大小超过",
        "图片尺寸超过",
        "图片数量超过",
        "图片数量过多",
    )

    /** "image size" alone is also a parameter name; it counts only next to a limit word. */
    private val IMAGE_SIZE_LIMIT = Regex("image (?:file )?size[^.\\n]{0,40}(?:exceed|too large|too big|limit|maximum)")

    /** The whole request body too big. Lower-case. */
    internal val PAYLOAD_MARKERS = listOf(
        "payload too large",
        "request entity too large",
        "content too large", // RFC 9110's name for 413
        "request too large",
        "request_too_large", // Anthropic's error type
        "body too large",
        "body is too large",
        "request payload size exceeds", // Gemini: "Request payload size exceeds the limit: 20971520 bytes."
        "maximum allowed number of bytes", // Anthropic: "Request exceeds the maximum allowed number of bytes."
        "请求体过大",
        "请求体太大",
        "请求过大",
        "请求体积过大",
        "请求内容过大",
        "请求数据过大",
        "请求体超过",
        "请求体大小超过",
        "请求大小超过",
    )

    /** "413" as a status quoted in the text (a relay wrapping its upstream's answer), not inside a number or a token count. */
    private val STATUS_413 = Regex("(?<![0-9.])413(?![0-9])(?!\\s*tokens?\\b)")

    /**
     * The kind of size refusal [detail] on [status] is, or null when it is
     * not one - including a context-length overflow, which stays with
     * [ContextOverflowGuard].
     */
    fun classify(status: Int?, detail: String?): Kind? {
        if (status != null && (status < 400 || status in NEVER_SIZE_STATUSES)) return null
        if (ContextOverflowGuard.isContextOverflow(status, detail)) return null
        val text = detail?.lowercase().orEmpty()
        if (IMAGE_MARKERS.any { text.contains(it) } || IMAGE_SIZE_LIMIT.containsMatchIn(text)) return Kind.IMAGE
        if (status == 413) return Kind.PAYLOAD
        if (PAYLOAD_MARKERS.any { text.contains(it) } || STATUS_413.containsMatchIn(text)) return Kind.PAYLOAD
        return null
    }
}
