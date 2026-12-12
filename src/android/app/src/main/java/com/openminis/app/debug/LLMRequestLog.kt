package com.openminis.app.debug

import com.openminis.app.BuildConfig
import org.json.JSONArray
import org.json.JSONObject

/**
 * Ring buffer that captures recent LLM API requests and responses for debugging.
 * Accessible via debug.llmRequests JSON-RPC method.
 */
object LLMRequestLog {

    private const val MAX_ENTRIES = 20

    /**
     * [PAR-261101-10] Bodies are kept whole and memory is bounded across the
     * ring. A per-body cap cut off the end of every long agent request, which
     * is where `tools` and the newest turns sit, so what the model received
     * could not be checked. T302 still applies: a real agent body can run 30+
     * MB and 20 of them took a HONOR PTP-AN00 out of heap, so the oldest
     * entries go once the ring holds more than this many chars (about 64 MB
     * of heap at two bytes a char). The newest entry is always kept.
     */
    private const val MAX_RING_BODY_CHARS = 32 * 1024 * 1024

    /**
     * Bodies above this are served as a string. Parsing one into a JSONObject
     * only to serialize it again costs several times its size in the heap,
     * which is what the ring bound exists to avoid.
     */
    private const val MAX_PARSED_BODY_CHARS = 1024 * 1024

    data class Entry(
        val provider: String,
        val timestamp: Long = System.currentTimeMillis(),
        val requestURL: String,
        val requestMethod: String = "POST",
        val requestHeaders: Map<String, String>,
        val requestBody: String,      // JSON string, whole; add() bounds the ring
        val durationMs: Long = 0,
        val responseStatusCode: Int = 0,
        val responseBody: String = "", // first 2000 chars
        val usage: JSONObject? = null,
    )

    private val entries = mutableListOf<Entry>()

    @Synchronized
    fun add(entry: Entry) {
        // T302: belt-and-suspenders. Release builds short-circuit the whole
        // log because the only consumer is the debug.llmRequests JSON-RPC
        // surface, which release users never reach — keeping a 20-deep ring
        // buffer of multi-MB request bodies hot for nobody is exactly the
        // OOM the HONOR PTP-AN00 user hit. Debug builds still record, bounded
        // across the ring by MAX_RING_BODY_CHARS.
        if (!BuildConfig.DEV_TOOLS) return
        // [T-android-llmlog-redact] Never retain credentials: the ring is
        // served by debug.llmRequests, which a LAN client reaches with only
        // the debug-server token, and callers hand over the raw request
        // header map (Authorization: Bearer <key>, x-api-key). Redact here,
        // once, so every current and future caller is covered.
        val redacted = entry.copy(
            requestHeaders = redactHeaders(entry.requestHeaders),
            requestURL = redactUrl(entry.requestURL),
        )
        entries.add(redacted)
        val drop = oldestToDrop(entries.map { it.requestBody.length })
        repeat(drop) { entries.removeAt(0) }
    }

    /**
     * How many of the oldest entries to drop from a ring whose bodies have
     * these lengths, oldest first. The newest entry always stays.
     */
    internal fun oldestToDrop(
        lengths: List<Int>,
        maxEntries: Int = MAX_ENTRIES,
        maxChars: Long = MAX_RING_BODY_CHARS.toLong(),
    ): Int {
        var drop = (lengths.size - maxEntries).coerceAtLeast(0)
        var chars = lengths.drop(drop).sumOf { it.toLong() }
        while (chars > maxChars && drop < lengths.size - 1) {
            chars -= lengths[drop]
            drop++
        }
        return drop
    }

    /** Header names whose value is a credential (compared case-insensitively). */
    private val SECRET_HEADERS = setOf(
        "authorization", "proxy-authorization", "x-api-key", "api-key",
        "x-goog-api-key", "cookie", "set-cookie",
    )

    /** Query parameters that carry an API key (e.g. Gemini's `?key=`). */
    private val SECRET_QUERY_PARAMS = setOf("key", "api_key", "apikey", "access_token", "token")

    /**
     * Credential headers become `***`; an `Authorization` value keeps its
     * scheme (`Bearer ***`, `Basic ***`) like iOS, so the shape of the request
     * stays visible. Every other header, including `x-opencode-session`, is
     * kept as is.
     */
    fun redactHeaders(headers: Map<String, String>): Map<String, String> =
        headers.mapValues { (name, value) ->
            val lower = name.lowercase()
            val trimmed = value.trim()
            when {
                lower !in SECRET_HEADERS -> value
                (lower == "authorization" || lower == "proxy-authorization") && ' ' in trimmed ->
                    "${trimmed.substringBefore(' ')} ***"
                else -> "***"
            }
        }

    /** Replaces the value of key-carrying query parameters with `***`. */
    fun redactUrl(url: String): String {
        val q = url.indexOf('?')
        if (q < 0) return url
        val fragmentAt = url.indexOf('#', q).let { if (it < 0) url.length else it }
        val query = url.substring(q + 1, fragmentAt).split('&').joinToString("&") { pair ->
            val name = pair.substringBefore('=')
            if ('=' in pair && name.lowercase() in SECRET_QUERY_PARAMS) "$name=***" else pair
        }
        return url.substring(0, q + 1) + query + url.substring(fragmentAt)
    }

    @Synchronized
    fun getAll(): List<Entry> = entries.toList()

    @Synchronized
    fun getLast(n: Int): List<Entry> = entries.takeLast(n)

    @Synchronized
    fun clear() {
        entries.clear()
    }

    /** {timestamp, length, requestBody} of the newest request, untruncated; null when none. */
    @Synchronized
    fun lastFullJSON(): JSONObject? {
        val entry = entries.lastOrNull() ?: return null
        return JSONObject().apply {
            put("timestamp", entry.timestamp)
            put("length", entry.requestBody.length)
            put("requestBody", entry.requestBody)
        }
    }

    internal fun bodyForJSON(body: String): Any {
        if (body.length > MAX_PARSED_BODY_CHARS) return body
        return try { JSONObject(body) } catch (_: Exception) { body }
    }

    fun toJSON(last: Int? = null): JSONObject {
        val list = if (last != null) getLast(last) else getAll()
        val array = JSONArray()
        for (entry in list) {
            array.put(JSONObject().apply {
                put("provider", entry.provider)
                put("timestamp", entry.timestamp)
                put("requestURL", entry.requestURL)
                put("requestMethod", entry.requestMethod)
                put("requestHeaders", JSONObject(entry.requestHeaders))
                put("requestBody", bodyForJSON(entry.requestBody))
                put("durationMs", entry.durationMs)
                put("responseStatusCode", entry.responseStatusCode)
                if (entry.responseBody.isNotEmpty()) {
                    put("responseBody", entry.responseBody)
                }
                if (entry.usage != null) {
                    put("usage", entry.usage)
                }
            })
        }
        return JSONObject().apply {
            put("count", list.size)
            put("requests", array)
        }
    }
}
