package com.openminis.app.provider.voice

import okhttp3.Request
import okhttp3.mockwebserver.RecordedRequest
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject

/**
 * [FEAT-261104-05] A request as one comparable text: method, URL, the headers
 * that are not random per call, and the JSON body with keys sorted.
 */
internal object VoiceSnapshots {
    private val RANDOM_HEADERS = setOf("x-api-request-id", "user-agent", "host", "content-length",
        "connection-upgrade", "accept-encoding")

    fun of(req: Request): String {
        val buf = Buffer()
        req.body?.writeTo(buf)
        val headers = req.headers.names().filter { it.lowercase() !in RANDOM_HEADERS }.sorted()
            .joinToString(";") { "$it=${req.header(it)}" }
        return "${req.method} ${req.url}\n$headers\n${canonical(buf.readUtf8())}"
    }

    fun of(rec: RecordedRequest): String {
        val headers = rec.headers.names().filter { it.lowercase() !in RANDOM_HEADERS }.sorted()
            .joinToString(";") { "$it=${rec.getHeader(it)}" }
        return "${rec.method} ${rec.path}\n$headers\n${canonical(rec.body.readUtf8())}"
    }

    fun canonical(text: String): String =
        runCatching { canon(JSONObject(text)) }.getOrElse { text }

    private fun canon(v: Any?): String = when (v) {
        is JSONObject -> v.keys().asSequence().toList().sorted()
            .joinToString(",", "{", "}") { "\"$it\":${canon(v.get(it))}" }
        is JSONArray -> (0 until v.length()).joinToString(",", "[", "]") { canon(v.get(it)) }
        is String -> JSONObject.quote(v)
        else -> v.toString()
    }
}
