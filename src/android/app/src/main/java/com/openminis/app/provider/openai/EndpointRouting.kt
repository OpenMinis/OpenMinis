package com.openminis.app.provider.openai

import com.openminis.app.data.model.LLMModel
import java.util.concurrent.ConcurrentHashMap

/**
 * [FIX-261114-46] Which OpenAI wire API a model is reached through, for a
 * provider whose models do not all share one (GitHub Copilot, OpenMinis#574).
 *
 * Copilot serves Chat Completions and the Responses API from the same base
 * URL, and each model accepts only some of them: its `GET /models` answer
 * lists them per model as `supported_endpoints`. The OpenAI and xAI models
 * list `/responses` alone, so a request sent to `/chat/completions` - what
 * this app did for every Copilot model - is refused with HTTP 400
 * `unsupported_api_for_model`.
 *
 * The choice, in order:
 *  1. what the endpoint itself said for this model earlier in this process
 *     ([Memory], filled from a refusal - see [refusedApi]);
 *  2. the model's `supported_endpoints`: `/responses` when it is listed;
 *  3. Chat Completions - what was sent before, for a model saved before the
 *     list was read or for a `/models` answer without the field.
 *
 * Pure, so the whole decision is tested on the JVM.
 */
internal object EndpointRouting {

    const val RESPONSES = "/responses"
    const val CHAT_COMPLETIONS = "/chat/completions"

    /** `supported_endpoints` entries compare by their last path segments, any case. */
    private fun lists(endpoints: List<String>?, path: String): Boolean =
        endpoints.orEmpty().any { it.trim().trimEnd('/').lowercase().endsWith(path) }

    /** True when the request for [model] goes to the Responses API. */
    fun usesResponses(model: LLMModel, learned: Boolean?): Boolean {
        if (learned != null) return learned
        return lists(model.supportedEndpoints, RESPONSES)
    }

    /**
     * The endpoint refused the model for the API the request used: true when
     * the other API should be tried. Only an HTTP 400 that names the API
     * mismatch counts - any other 400 (a bad parameter, a context overflow)
     * would be refused by the other API too, and re-sending it there would
     * turn one clear error into two.
     *
     * Copilot's body: `{"error":{"message":"model \"gpt-5.5\" is not
     * accessible via the /chat/completions endpoint","code":
     * "unsupported_api_for_model"}}`.
     */
    fun refusedApi(status: Int, body: String, sentToResponses: Boolean): Boolean {
        if (status != 400) return false
        val text = body.lowercase()
        if (text.contains("unsupported_api_for_model")) return true
        val used = if (sentToResponses) RESPONSES else CHAT_COMPLETIONS
        if (text.contains("not accessible via the $used endpoint")) return true
        if (text.contains("not supported via the $used endpoint")) return true
        if (!sentToResponses) {
            return text.contains("only supported in the responses api") ||
                text.contains("only supported via the responses api") ||
                text.contains("only accessible via the /responses endpoint")
        }
        return text.contains("only supported in the chat completions api") ||
            text.contains("only accessible via the /chat/completions endpoint")
    }

    /**
     * What a refusal taught, per endpoint and model, for the life of the
     * process. Not persisted: the next model-list refresh carries the real
     * `supported_endpoints`, and a stale lesson must not outlive it for long.
     */
    object Memory {
        private val learned = ConcurrentHashMap<String, Boolean>()

        fun key(basePath: String, modelId: String): String = "${basePath.trimEnd('/')}|$modelId"

        fun get(key: String): Boolean? = learned[key]

        fun record(key: String, usesResponses: Boolean) {
            learned[key] = usesResponses
        }

        /** Both APIs refused the model: neither lesson is worth keeping. */
        fun forget(key: String) {
            learned.remove(key)
        }

        internal fun resetForTest() = learned.clear()
    }
}

/**
 * [FIX-261114-46] The request was refused because the model is not served
 * through the API it was sent to; the caller re-sends it once through the
 * other one. Thrown before anything was emitted.
 */
internal class EndpointMismatchRetry(val original: com.openminis.app.data.model.LLMError) :
    Exception(original.message, original)
