package com.openminis.app.stats

import java.io.ByteArrayOutputStream
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPOutputStream
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject

/**
 * [FEAT-261115-06] The statistics endpoints. Its own OkHttp client: no proxy
 * or interceptor of the chat stack, 5 s timeouts, and a User-Agent naming the
 * app (the edge refuses requests without one). Blocking; callers are on a
 * background thread.
 */
internal class StatsClient(
    private val base: String,
    appVer: String,
    private val http: OkHttpClient = defaultClient(),
) {
    /** [code] -1 is a network failure. [retryAfterSec] from the Retry-After header. */
    data class Response(val code: Int, val json: JSONObject?, val retryAfterSec: Long? = null) {
        val ok: Boolean get() = code in 200..299
        val error: String? get() = json?.optString("error")?.ifEmpty { null }
    }

    private val userAgent = "Minis/$appVer (${StatsProtocol.PLATFORM})"

    fun config(platform: String, ver: String): Response {
        val url = "$base/v1/config".toHttpUrl().newBuilder()
            .addQueryParameter("platform", platform).addQueryParameter("ver", ver).build()
        return call(Request.Builder().url(url).get())
    }

    fun register(body: JSONObject): Response =
        call(Request.Builder().url("$base/v1/register").post(body.toString().toRequestBody(JSON)))

    /** [body] is signed as is and sent gzip-compressed. */
    fun batch(token: String, body: ByteArray, headers: Map<String, String>): Response {
        val b = Request.Builder().url("$base/v1/batch")
            .header("Authorization", "Bearer $token")
            .header("Content-Encoding", "gzip")
            .post(gzip(body).toRequestBody(JSON))
        for ((k, v) in headers) b.header(k, v)
        return call(b)
    }

    fun deleteMe(token: String): Response =
        call(Request.Builder().url("$base/v1/me").header("Authorization", "Bearer $token").delete())

    private fun call(builder: Request.Builder): Response = try {
        http.newCall(builder.header("User-Agent", userAgent).build()).execute().use { r ->
            val text = r.body?.string().orEmpty()
            val json = if (text.isBlank()) null else runCatching { JSONObject(text) }.getOrNull()
            Response(r.code, json, r.header("Retry-After")?.trim()?.toLongOrNull())
        }
    } catch (_: Exception) {
        Response(-1, null)
    }

    companion object {
        private val JSON = "application/json".toMediaType()

        fun defaultClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(StatsProtocol.TIMEOUT_SEC, TimeUnit.SECONDS)
            .readTimeout(StatsProtocol.TIMEOUT_SEC, TimeUnit.SECONDS)
            .writeTimeout(StatsProtocol.TIMEOUT_SEC, TimeUnit.SECONDS)
            .callTimeout(StatsProtocol.TIMEOUT_SEC * 2, TimeUnit.SECONDS)
            .retryOnConnectionFailure(false)
            .build()

        fun gzip(data: ByteArray): ByteArray {
            val out = ByteArrayOutputStream()
            GZIPOutputStream(out).use { it.write(data) }
            return out.toByteArray()
        }
    }
}
