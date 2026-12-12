package com.openminis.app.data.model

sealed class LLMError(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidApiKey(val detail: String = "") : LLMError(if (detail.isBlank()) "Invalid API key" else "Invalid API key: $detail")
    class NetworkError(cause: Throwable) : LLMError("Network error: ${cause.message}", cause)
    /**
     * [T-fallback-5xx-status] [httpStatus] carries the real response code when
     * the error came from an HTTP response, null for errors that did not
     * (decoding, safety rejections, non-JSON image bodies). Structured on
     * purpose: the mappers format their messages three different ways
     * (`[503] …` for OpenAI JSON bodies, `HTTP 522: …` for non-JSON bodies,
     * `Gemini API error 500: …`, `[overloaded_error] …` for Anthropic), and
     * parsing the code back out of prose is exactly how a Cloudflare 522 with
     * an HTML body stopped triggering group fallback.
     */
    class ProviderError(val detail: String, val httpStatus: Int? = null) :
        LLMError("Provider error: $detail")
    class DecodingError(cause: Throwable) : LLMError("Decoding error: ${cause.message}", cause)
    /**
     * [FIX-261029-08] HTTP 429, with what the server said ([retryAfterSec] from
     * Retry-After, [detail] a redacted one-line summary of the body) and, when
     * it answered a re-send, what made the re-send necessary ([priorCause]) -
     * GH #503 ended on a bare "Rate limited" after a timeout was the real
     * problem. Same rules and wording as iOS / Windows `RateLimitInfo`.
     */
    class RateLimited(
        val retryAfterSec: Int? = null,
        val detail: String? = null,
        val priorCause: String? = null,
    ) : LLMError(RateLimitText.message(retryAfterSec, detail, priorCause)) {
        /**
         * Seconds to wait before the one retry on the same model, or null when
         * the server asked for longer than [RateLimitText.MAX_SAME_MODEL_WAIT_SEC]
         * (a retry before its own time would only be refused again).
         */
        val sameModelRetryDelaySec: Int?
            get() = when (val ra = retryAfterSec) {
                null -> RateLimitText.DEFAULT_SAME_MODEL_WAIT_SEC
                else -> if (ra <= RateLimitText.MAX_SAME_MODEL_WAIT_SEC) maxOf(1, ra) else null
            }

        /**
         * This 429 as the answer to a re-send that [prior] made necessary. A
         * 429 that already names a cause is unchanged; a bare prior 429 adds
         * nothing; a prior 429 with a cause hands it on.
         */
        fun withCause(prior: Throwable?): RateLimited {
            if (priorCause != null || prior == null) return this
            val text = when (prior) {
                is RateLimited -> prior.priorCause ?: return this
                is LLMError -> prior.causeText
                else -> prior.message ?: prior.javaClass.simpleName
            }
            return RateLimited(retryAfterSec, detail, text)
        }

        companion object {
            /** The 429 for a response with this Retry-After header and body. */
            fun fromResponse(retryAfter: String?, body: String, nowMs: Long = System.currentTimeMillis()): RateLimited =
                RateLimited(RateLimitText.parseRetryAfter(retryAfter, nowMs), RateLimitText.summarize(body))
        }
    }
    /**
     * [T-android-503-fallback] Retry-worthy failure. [httpStatus] carries the
     * response code ONLY when the failure was a real HTTP response from the
     * provider; it stays null for failures that never got one — a dropped
     * connection, a TTFB timeout, an empty stream. That distinction is what
     * lets group fallback treat a provider-side 5xx as "this model is down,
     * try the next one" without also treating the user's own dead network as
     * a reason to switch models (a switch that could not possibly help).
     */
    class TransientError(val detail: String, val httpStatus: Int? = null) :
        LLMError("Transient error: $detail")
    /**
     * [T-android-tls-trust-error] The server's certificate was rejected
     * (com.openminis.app.provider.TlsFailure). Not retryable - the same
     * handshake fails the same way every time - but fallback may help, since
     * another group member is usually another host. The message names the host
     * and what to check, and keeps the raw reason for support.
     */
    class CertificateError(
        val host: String,
        val kind: com.openminis.app.provider.TlsFailure.Kind,
        cause: Throwable,
    ) : LLMError(CertificateErrorText.describe(kind, host) + "\n(${cause.message})", cause)
    class Cancelled : LLMError("Request was cancelled")
    class Unknown(cause: Throwable?) : LLMError("Unknown error: ${cause?.message}", cause)

    /**
     * [FIX-261029-08] This error as the cause of a later one: a transient's
     * detail without the "Transient error:" prefix, a 429's own cause.
     */
    val causeText: String
        get() = when (this) {
            is TransientError -> detail
            is RateLimited -> priorCause ?: (message ?: "Rate limited")
            else -> message ?: javaClass.simpleName
        }

    /** Pure connectivity failure — the request didn't land at all. */
    val isNetworkError: Boolean get() = this is NetworkError

    /** Worth retrying on the same provider (bounded backoff). */
    val isRetryable: Boolean get() = this is NetworkError || this is TransientError

    /** Should immediately fall back to the next model in the group — same model won't help. */
    val isFallbackable: Boolean get() =
        this is RateLimited || this is InvalidApiKey || this is ProviderError || this is CertificateError

    /**
     * [T-android-503-fallback] A confirmed HTTP 5xx from the provider, as a
     * structured status rather than a substring of the message.
     *
     * Two shapes carry one. [ProviderError] is how a 5xx that is known to be
     * permanent for this model arrives (e.g. OpenAI's 503 +
     * `no_available_providers`), and its status is only recoverable from the
     * `[503] …` prefix its mapper writes. [TransientError] carries the code
     * directly in [TransientError.httpStatus].
     *
     * Anchored parsing matters here: the previous check scanned the whole
     * detail with `[5][0-9]{2}`, so a message mentioning "5000 tokens" read as
     * a server error. Only the leading `[<code>]` written by `mapHttpError` is
     * accepted.
     */
    val httpServerErrorStatus: Int?
        get() = when (this) {
            is TransientError -> httpStatus?.takeIf { it in 500..599 }
            // Structured code first; the `[<code>]` prefix is only a fallback
            // for a ProviderError built somewhere that did not thread the
            // status through. It never matches a bare number inside prose.
            is ProviderError -> httpStatus?.takeIf { it in 500..599 }
                ?: LEADING_STATUS.find(detail)
                    ?.groupValues?.get(1)?.toIntOrNull()?.takeIf { it in 500..599 }
            else -> null
        }

    /** True for a failure the provider answered with a 5xx status code. */
    val isHttpServerError: Boolean get() = httpServerErrorStatus != null

    private companion object {
        /**
         * Matches only a status code in the leading `[<code>]` position that
         * `mapHttpError` emits — never a number that merely appears somewhere
         * inside the provider's prose.
         */
        val LEADING_STATUS = Regex("""^\[(\d{3})\]""")
    }

    /** Short user-facing reason shown when a fallback engages. */
    val fallbackReason: String
        get() = when (this) {
            is RateLimited -> "Rate limited"
            is InvalidApiKey -> "Invalid API key"
            is ProviderError -> "Provider error"
            is TransientError -> "Transient error"
            is NetworkError -> "Network error"
            is CertificateError -> "Certificate not trusted ($host)"
            is DecodingError -> "Decoding error"
            is Cancelled -> "Cancelled"
            is Unknown -> "Unknown error"
        }
}

/**
 * [FIX-261029-08] Wording and parsing for [LLMError.RateLimited], the same as
 * iOS `RateLimitInfo` and Windows `minis_core::RateLimitInfo`.
 */
object RateLimitText {
    /** The longest Retry-After the same model is retried after. */
    const val MAX_SAME_MODEL_WAIT_SEC = 30
    /** The wait when the server sends no Retry-After. */
    const val DEFAULT_SAME_MODEL_WAIT_SEC = 5

    fun message(retryAfterSec: Int?, detail: String?, priorCause: String?): String {
        val status = buildString {
            append("HTTP 429")
            if (retryAfterSec != null) append(", retry after $retryAfterSec s")
            if (detail != null) append(": $detail")
        }
        // A cause that ends a sentence would read "answering.; the retry".
        return if (priorCause != null) "${priorCause.trimEnd { it == '.' || it == '。' || it.isWhitespace() }}; the retry was rate limited ($status)"
        else "Rate limited — please try again later ($status)"
    }

    /**
     * Retry-After as seconds from [nowMs]: "120", or an HTTP date ("Wed, 21 Oct
     * 2026 07:28:00 GMT"). null when absent or unreadable; a past date is 0.
     */
    fun parseRetryAfter(raw: String?, nowMs: Long): Int? {
        val v = raw?.trim().orEmpty()
        if (v.isEmpty()) return null
        v.toLongOrNull()?.let { return it.coerceIn(0, Int.MAX_VALUE.toLong()).toInt() }
        v.toDoubleOrNull()?.takeIf { it.isFinite() }?.let { return kotlin.math.ceil(it.coerceAtLeast(0.0)).toInt() }
        val at = runCatching {
            java.time.ZonedDateTime.parse(v, java.time.format.DateTimeFormatter.RFC_1123_DATE_TIME).toInstant().toEpochMilli()
        }.getOrNull() ?: return null
        return ((at - nowMs).coerceAtLeast(0) + 999).div(1000).toInt()
    }

    /**
     * A one-line summary of a 429 body: the JSON `error.message` (or `error` /
     * `message` string) when there is one, else the text; credential-looking
     * runs redacted, whitespace collapsed, at most 200 characters plus an
     * ellipsis. null for an empty body.
     */
    fun summarize(body: String): String? {
        val fromJson = runCatching {
            val j = org.json.JSONObject(body)
            val err = j.opt("error")
            when {
                err is org.json.JSONObject && err.optString("message").isNotEmpty() -> err.optString("message")
                err is String && err.isNotEmpty() -> err
                j.optString("message").isNotEmpty() -> j.optString("message")
                else -> null
            }
        }.getOrNull()
        val text = redact(fromJson ?: body).split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
        if (text.isEmpty()) return null
        return if (text.length > 200) text.take(200) + "…" else text
    }

    private val SECRET_PATTERNS = listOf(
        Regex("(?i)bearer\\s+[A-Za-z0-9._~+/=-]+") to "[redacted]",
        Regex("\\b(sk|pk|rk|key|sess)-[A-Za-z0-9_-]{8,}") to "[redacted]",
        Regex("\\bAIza[0-9A-Za-z_-]{20,}") to "[redacted]",
        Regex("(?i)(api[_-]?key|access[_-]?token|secret|password)([\"']?\\s*[:=]\\s*[\"']?)[^\\s\"',&}]+") to "$1$2[redacted]",
    )

    fun redact(text: String): String =
        SECRET_PATTERNS.fold(text) { acc, (re, repl) -> re.replace(acc, repl) }
}

/**
 * [T-android-tls-trust-error] User-facing text for [LLMError.CertificateError].
 *
 * LLMError lives below any Context, so the localized strings are resolved
 * through a hook MinisApp installs at startup; without it (unit tests, a
 * process that never ran onCreate) the English text below is used.
 */
object CertificateErrorText {
    @Volatile var resolver: ((com.openminis.app.provider.TlsFailure.Kind, String) -> String)? = null

    fun describe(kind: com.openminis.app.provider.TlsFailure.Kind, host: String): String =
        runCatching { resolver?.invoke(kind, host) }.getOrNull() ?: english(kind, host)

    fun english(kind: com.openminis.app.provider.TlsFailure.Kind, host: String): String = when (kind) {
        com.openminis.app.provider.TlsFailure.Kind.UNTRUSTED ->
            "Couldn't verify the security certificate of $host (no trusted root). Common causes: a proxy, VPN " +
                "or packet-capture app re-signing HTTPS (official model services only trust system certificates), " +
                "a self-hosted or relay endpoint with a self-signed certificate or a missing intermediate " +
                "certificate, or a network that intercepts HTTPS. Turn off the capture tool or proxy and retry, " +
                "or check that endpoint's certificate setup."
        com.openminis.app.provider.TlsFailure.Kind.EXPIRED_OR_CLOCK ->
            "The certificate of $host is expired or not yet valid. Check that this phone's date and time are " +
                "correct (turn on automatic time); if they are, the service's certificate has expired."
        com.openminis.app.provider.TlsFailure.Kind.HOSTNAME_MISMATCH ->
            "$host answered with a certificate for a different name, so the connection is probably being " +
                "intercepted (a public Wi-Fi sign-in page, the carrier, or a proxy). Switch networks or turn off " +
                "the proxy and retry."
    }
}
