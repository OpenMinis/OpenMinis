package com.openminis.app.provider.openai

import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap

/**
 * [FIX-261119-30] Where the fixed system prompt goes in a Responses request
 * for GPT-6.2 and newer.
 *
 * It used to go in the top-level `instructions` field for every model. From
 * GPT-6.2 that field is no longer part of the cached prefix: on a Pixel 6
 * with a Codex sign-in, five plain turns on gpt-6.2-sol read 5,888 cached
 * tokens of about 18,200 every turn (the tools alone) - the 41,792 characters
 * of system prompt were billed in full each time and the hit rate stayed near
 * 32 % however long the chat grew.
 *
 * For these models the prompt is sent as the first `input` item instead, a
 * `developer` message, and `instructions` stays in the body as an empty
 * string (the Codex backend wants the field to exist). The text itself is
 * not touched: it is the same bytes every turn, so the prefix - tools, then
 * this message, then the conversation - is stable.
 *
 * Which models: there is nothing in a model catalogue that declares this, so
 * the rule reads the version in the id - gpt-6.2 and above, any variant, dot
 * or dash spelling, with or without a vendor prefix. gpt-6.1, gpt-6, gpt-5.x
 * and everything else keep `instructions` exactly as before.
 *
 * If an endpoint refuses the shape (a 400 / 422 that points at the developer
 * role, the instructions field or the first input item), that is remembered
 * for the endpoint + model for this app run and the request is sent again the
 * old way. Process memory only.
 *
 * Pure, so every rule here is a JVM unit test.
 */
internal object DeveloperInstructions {

    const val ROLE = "developer"

    private val VERSION = Regex("""(?:^|[/:._-])gpt-(\d{1,2})(?:[.-](\d{1,2})(?![\d]))?""")

    /** gpt-6.2 and newer, by the version in [modelId]. */
    fun appliesTo(modelId: String): Boolean {
        val m = VERSION.find(modelId.lowercase()) ?: return false
        val major = m.groupValues[1].toIntOrNull() ?: return false
        val minor = m.groupValues[2].toIntOrNull() ?: 0
        return major > 6 || (major == 6 && minor >= 2)
    }

    /**
     * Moves a non-empty `instructions` of [body] to the front of `input` as a
     * developer message and leaves `instructions` as "". True when the body
     * was changed. A body without instructions, or whose first item already
     * is that developer message, is left alone.
     */
    fun moveToInput(body: JSONObject): Boolean {
        val text = body.optString("instructions", "")
        if (text.isEmpty()) return false
        val input = body.optJSONArray("input") ?: JSONArray()
        if (!isSameDeveloperMessage(input.optJSONObject(0), text)) {
            val moved = JSONArray().put(message(text))
            for (i in 0 until input.length()) moved.put(input.get(i))
            body.put("input", moved)
        }
        body.put("instructions", "")
        return true
    }

    fun message(text: String): JSONObject = JSONObject()
        .put("type", "message")
        .put("role", ROLE)
        .put("content", JSONArray().put(JSONObject().put("type", "input_text").put("text", text)))

    private fun isSameDeveloperMessage(item: JSONObject?, text: String): Boolean {
        if (item == null || item.optString("role") != ROLE) return false
        val content = item.optJSONArray("content") ?: return false
        return content.length() == 1 && content.optJSONObject(0)?.optString("text") == text
    }

    /**
     * Does an HTTP [status] with error text [message] refuse the developer
     * message? 400 or 422 only, and the text has to point at it: the role,
     * the instructions field, or the first input item. A size error, a tool
     * error or any other bad parameter does not match - sending those again
     * the old way would only turn one clear error into two.
     */
    fun isRejection(status: Int, message: String): Boolean {
        if (status != 400 && status != 422) return false
        val m = message.lowercase()
        val unrelated = listOf(
            "context_length", "context length", "too long", "too large", "maximum context", "token limit",
            "service_tier", "reasoning", "tool",
        )
        if (unrelated.any { m.contains(it) }) return false
        return m.contains(ROLE) || m.contains("instructions") || m.contains("input[0]") ||
            m.contains("input.0") || (m.contains("role") && m.contains("invalid"))
    }

    /** What a refusal taught, per endpoint and model, for the life of the process. */
    object Memory {
        private val refused: MutableSet<String> = ConcurrentHashMap.newKeySet()

        fun key(basePath: String, modelId: String): String = basePath.trimEnd('/').lowercase() + "|" + modelId.lowercase()

        fun record(key: String) {
            refused.add(key)
        }

        fun isRefused(key: String): Boolean = key in refused

        internal fun resetForTest() = refused.clear()
    }
}

/**
 * [FIX-261119-30] The endpoint refused the developer message; the caller
 * re-sends once with the prompt back in `instructions`. Thrown before
 * anything was emitted.
 */
internal class DeveloperInstructionsRejectedRetry(val original: com.openminis.app.data.model.LLMError) :
    Exception(original.message, original)
