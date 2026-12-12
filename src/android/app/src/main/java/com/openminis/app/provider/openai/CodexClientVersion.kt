package com.openminis.app.provider.openai

import android.content.Context
import android.content.SharedPreferences
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject
import java.util.concurrent.TimeUnit

/**
 * [PAR-261212-01] The Codex CLI version the ChatGPT sign-in presents: the
 * newer of [OpenAIProvider.CODEX_CLIENT_VERSION_FLOOR] and npm's latest
 * release of @openai/codex, which is what a user who installs or updates
 * Codex gets. Port of iOS CodexClientVersion (4499e19d1).
 *
 * The backend lists a model only to a client at least as new as the model
 * (`minimal_client_version`), and the version the official clients send
 * moves with every release: GPT-6.3 Astra was not listed to 0.177.0 (exactly
 * its declared floor) and is listed to 0.177.1 / 0.177.3. A fixed version
 * goes stale the day Codex ships, so npm is asked at most every 6 hours,
 * before a model refresh (bounded); the answer is kept, so a launch with no
 * network still presents the last one seen. Only a release version (n.n.n)
 * is taken, never an alpha. The request carries nothing of the user's: a GET
 * of a public package document.
 */
object CodexClientVersion {
    private const val TAG = "CodexVersion"
    private const val PREFS = "codex_client_version"
    internal const val KEY_LATEST = "npm_latest"
    internal const val KEY_CHECKED_AT = "npm_checked_at"
    internal const val CHECK_EVERY_MS = 6L * 3600 * 1000
    private const val REGISTRY_URL = "https://registry.npmjs.org/@openai/codex/latest"

    /** npm's latest release as last seen; null until one is known. */
    @Volatile private var latest: String? = null
    @Volatile private var loaded = false

    private val client by lazy {
        OkHttpClient.Builder()
            .callTimeout(5, TimeUnit.SECONDS)
            .build()
    }

    private fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** Reads the kept npm answer once per process. Cheap; safe from any thread. */
    fun load(context: Context) {
        if (loaded) return
        latest = prefs(context).getString(KEY_LATEST, null)
        loaded = true
    }

    /** The version every Codex request presents. */
    val current: String
        get() = newer(OpenAIProvider.CODEX_CLIENT_VERSION_FLOOR, latest)

    /** The newer of two versions; [b] counts only when it is a release. */
    fun newer(a: String, b: String?): String {
        if (b == null || !isRelease(b)) return a
        return if (compare(b, a) > 0) b else a
    }

    fun isRelease(v: String): Boolean {
        val parts = v.split(".")
        return parts.size == 3 && parts.all { p -> p.isNotEmpty() && p.length <= 6 && p.all { it in '0'..'9' } }
    }

    /** <0, 0, >0 as [a] is older, equal, newer than [b] (numeric, per part). */
    fun compare(a: String, b: String): Int {
        val x = a.split(".").map { it.toIntOrNull() ?: 0 }
        val y = b.split(".").map { it.toIntOrNull() ?: 0 }
        for (i in 0 until maxOf(x.size, y.size)) {
            val l = x.getOrElse(i) { 0 }
            val r = y.getOrElse(i) { 0 }
            if (l != r) return if (l < r) -1 else 1
        }
        return 0
    }

    /** The `version` of an npm package document, when it is a release. */
    internal fun parseNpmLatest(body: String): String? =
        runCatching { JSONObject(body).optString("version", "") }.getOrNull()?.takeIf { isRelease(it) }

    /**
     * Asks npm when the last answer is older than [CHECK_EVERY_MS]; returns
     * within the call timeout whatever happens. A failure keeps the kept value.
     */
    suspend fun refreshIfDue(context: Context) = withContext(Dispatchers.IO) {
        load(context)
        val p = prefs(context)
        val now = System.currentTimeMillis()
        val at = p.getLong(KEY_CHECKED_AT, 0L)
        if (at in 1..now && now - at < CHECK_EVERY_MS) return@withContext
        p.edit().putLong(KEY_CHECKED_AT, now).apply()
        val request = Request.Builder().url(REGISTRY_URL).header("Accept", "application/json").get().build()
        try {
            val v = client.newCall(request).execute().use { resp ->
                if (resp.code != 200) null else parseNpmLatest(resp.body?.string() ?: "")
            }
            if (v == null) {
                AppLogger.info(TAG, "npm answered nothing usable; keeping $current")
                return@withContext
            }
            val before = current
            latest = v
            p.edit().putString(KEY_LATEST, v).apply()
            val note = if (before == current) "" else " (was $before)"
            AppLogger.info(TAG, "npm latest @openai/codex=$v, floor=${OpenAIProvider.CODEX_CLIENT_VERSION_FLOOR} -> presenting $current$note")
        } catch (e: Exception) {
            AppLogger.info(TAG, "npm check failed (${e.javaClass.simpleName}); keeping $current")
        }
    }
}
