package com.openminis.app.provider.openai

import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap

/**
 * [FIX-261118-02] Ultrafast refused by the server: send the request again as
 * Fast ("priority") instead of failing the turn.
 *
 * Only "ultrafast" is ever stepped down, only to "priority", and only on the
 * official OpenAI base or the Codex sign-in route - a relay's refusal is left
 * to surface as it always has. The refusal is remembered for the endpoint +
 * model for this app run, so later requests go out as "priority" directly.
 * Process memory only; nothing is stored or synced, and the user's chosen
 * tier is not changed.
 */
object ServiceTierFallback {
    const val ULTRAFAST = "ultrafast"
    const val PRIORITY = "priority"

    private val refused: MutableSet<String> = ConcurrentHashMap.newKeySet()

    fun key(basePath: String, modelId: String): String = basePath.trimEnd('/').lowercase() + "|" + modelId.lowercase()

    /** The route this fallback is allowed on. */
    fun routeAllowed(isCodexOAuth: Boolean, isAzure: Boolean, basePath: String): Boolean =
        isCodexOAuth || (!isAzure && basePath.lowercase().startsWith("https://api.openai.com"))

    /**
     * Does an HTTP [status] with error text [message] refuse the service tier?
     * 400 or 422 only, and the text has to point at the tier: the field name,
     * or the value "ultrafast". A size error or any other bad parameter does
     * not match.
     */
    fun isTierRejection(status: Int, message: String): Boolean {
        if (status != 400 && status != 422) return false
        val m = message.lowercase()
        val sizeMarkers = listOf("context_length", "context length", "too long", "too large", "maximum context", "token limit")
        if (sizeMarkers.any { m.contains(it) }) return false
        return m.contains("service_tier") || m.contains("service tier") || m.contains(ULTRAFAST)
    }

    /** Remembers that [key] refused Ultrafast. */
    fun record(key: String) {
        refused.add(key)
    }

    fun isRefused(key: String): Boolean = key in refused

    /**
     * Rewrites `service_tier: "ultrafast"` in [body] to "priority" when [key]
     * already refused it. True when the body was changed. Any other tier, or
     * no tier, is left exactly as it is.
     */
    fun applyTo(body: JSONObject, key: String): Boolean {
        if (key !in refused) return false
        if (body.optString("service_tier", "") != ULTRAFAST) return false
        body.put("service_tier", PRIORITY)
        return true
    }

    internal fun resetForTest() = refused.clear()
}
