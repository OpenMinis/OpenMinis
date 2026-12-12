package com.openminis.app.provider.thinking

import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap

/**
 * [FIX-261112-01] Effort tiers an endpoint has refused for one model, and the
 * step down that keeps the request working.
 *
 * Reported (Telegram, 2026-11-11): Kimi K3.1 reached through a relay (CPA's
 * workbuddy plugin) under an id the app does not recognise. Nothing told the
 * app which tiers the model takes, so the picker offered the generic ladder,
 * and picking xhigh failed every turn: Kimi has no xhigh. A custom thinking
 * rule cannot help, because it only changes the wire shape, not the value.
 *
 * No id rule can catch every relay spelling, so the answer comes from the
 * endpoint itself: when a request is refused with a 4xx naming the effort it
 * carried, that tier is remembered for this endpoint + model and the request
 * is sent again one tier lower (xhigh -> high, max -> xhigh -> high). Later
 * requests to the same model step down before they go out, so the user pays
 * for the refusal once per app run, not once per turn.
 *
 * Process memory only: a restart (or a relay that starts accepting the tier)
 * starts clean, and nothing about it is synced or backed up.
 */
object EffortRejectionMemory {
    /** Tiers in ascending order. "none" is never stepped to: that would turn thinking off. */
    private val LADDER = listOf("minimal", "low", "medium", "high", "xhigh", "max")

    /** At most this many re-sends for one request. */
    const val MAX_RETRIES = 2

    private val rejected = ConcurrentHashMap<String, MutableSet<String>>()

    fun key(basePath: String, modelId: String): String = basePath.trimEnd('/').lowercase() + "|" + modelId.lowercase()

    fun rejectedFor(key: String): Set<String> = rejected[key]?.toSet().orEmpty()

    /** The effort [body] carries: Chat `reasoning_effort` or Responses `reasoning.effort`. */
    fun effortOf(body: JSONObject): String? {
        body.optString("reasoning_effort", "").takeIf { it.isNotEmpty() }?.let { return it }
        return body.optJSONObject("reasoning")?.optString("effort", "")?.takeIf { it.isNotEmpty() }
    }

    /** The highest tier below [effort] not in [refused]; null when there is none. */
    fun stepDown(effort: String, refused: Set<String>): String? {
        val at = LADDER.indexOf(effort)
        if (at <= 0) return null
        return LADDER.subList(0, at).lastOrNull { it !in refused }
    }

    /**
     * Rewrites the effort in [body] when this model already refused it.
     * Returns the (sent, replaced-by) pair, or null when nothing changed.
     */
    fun applyTo(body: JSONObject, key: String): Pair<String, String>? {
        val refused = rejected[key] ?: return null
        val effort = effortOf(body) ?: return null
        if (effort !in refused) return null
        val lower = stepDown(effort, refused) ?: return null
        if (body.has("reasoning_effort")) body.put("reasoning_effort", lower)
        body.optJSONObject("reasoning")?.takeIf { it.has("effort") }?.put("effort", lower)
        return effort to lower
    }

    /**
     * Does an HTTP [status] with error text [message] refuse the effort value
     * [sent]? Needs a 4xx other than auth / rate limit, a mention of the
     * effort field, and either the value itself or a refusal phrase, so a
     * context-length 400 or an unrelated bad parameter never matches.
     */
    fun isEffortRejection(status: Int, message: String, sent: String): Boolean {
        if (status !in 400..499 || status == 401 || status == 403 || status == 429) return false
        val m = message.lowercase()
        val sizeMarkers = listOf("context_length", "context length", "too long", "too large", "maximum context", "token limit")
        if (sizeMarkers.any { m.contains(it) }) return false
        val namesField = m.contains("effort") || m.contains("reasoning") || m.contains("thinking")
        if (!namesField) return false
        val namesValue = Regex("(^|[^a-z])" + Regex.escape(sent.lowercase()) + "([^a-z]|$)").containsMatchIn(m)
        val refusal = listOf("not supported", "unsupported", "invalid", "not allowed", "must be one of", "not a valid", "unknown variant", "should be")
            .any { m.contains(it) }
        return namesValue || refusal
    }

    /**
     * Records that [key] refused [sent]. True when a lower tier is left to try,
     * i.e. a re-send can succeed.
     */
    fun record(key: String, sent: String): Boolean {
        val set = rejected.getOrPut(key) { ConcurrentHashMap.newKeySet() }
        set.add(sent)
        return stepDown(sent, set) != null
    }

    internal fun resetForTest() = rejected.clear()
}
