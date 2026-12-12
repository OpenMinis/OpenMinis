package com.openminis.app.provider

/**
 * [FIX-261129-02] OpenMinis#630. What the agent loop tells the model when a
 * tool call's arguments were cut by the output-token limit.
 *
 * When `finish_reason = "length"` (or `max_tokens`) lands while a tool call's
 * JSON arguments are still streaming, the providers fail to parse the partial
 * JSON and hand the call over with empty arguments `{}`. [ToolJsonRepair] can
 * close some of those tails (a cut string value), and a closed write is then
 * refused as truncated. But a tail it cannot close - cut right after a
 * backslash, in the middle of a key, right after a colon - leaves `{}`, and the
 * call reached the generic preflight error ("empty or missing required
 * fields - re-issue the call with all required parameters filled in"). That
 * names the wrong cause and invites the model to send the same oversized call
 * again, which is cut at the same place.
 *
 * Rule: when the turn ended on max_tokens and a call fails preflight while its
 * own argument stream is not one whole JSON value, the call
 * is refused (never executed) with a result that says the arguments were
 * truncated by the output limit and how to split the work. Any other stop
 * reason keeps the generic preflight error. No auto-continuation: the model
 * recovers on its next turn from this result.
 *
 * Pure (no Android types) so it is unit-tested directly.
 */
object ToolArgTruncation {

    /** Shown on the tool block when a call is refused for this reason. */
    const val UI_MESSAGE = "Blocked: arguments were cut off by the output token limit"

    fun isWriteTool(name: String): Boolean = name == "file_write" || name == "file_edit"

    /**
     * The model-facing error for a call that failed preflight, when the
     * failure is explained by the turn hitting max_tokens; null when the stop
     * reason is anything else or preflight passed (the caller then keeps its
     * normal path).
     *
     * [rawTail] is the last streamed argument snapshot, if any; it only adds
     * the received length to the message.
     */
    fun maxTokensRefusal(
        toolName: String,
        stopReason: String?,
        preflightError: String?,
        rawTail: String?,
    ): String? {
        if (preflightError == null) return null
        if (!StopReasons.isMaxTokens(stopReason)) return null
        // [FIX-261130-04] Only the call whose own stream was cut. A turn that
        // ends on max_tokens cuts at most its last call; an earlier call in
        // the same batch arrived whole, and its missing field is the model's
        // own mistake - it keeps the plain preflight error (and the
        // FIX-261105-01 markup hint) instead of "split your arguments".
        // Same rule as Windows preflight.rs cut_by_max_tokens.
        if (isWholeJson(rawTail)) return null
        return buildString {
            append("Error: This call was NOT executed. Your response hit the model's max_tokens ")
            append("output limit (finish_reason=").append(stopReason).append(") while the ")
            append("arguments of this '").append(toolName).append("' call were still being ")
            append("generated, so the JSON arguments were truncated")
            val received = rawTail?.length ?: 0
            if (received > 0) append(" after ").append(received).append(" characters")
            append(" and could not be used (").append(preflightError.trimEnd('.')).append("). ")
            if (isWriteTool(toolName)) {
                append("Nothing was written to disk - the target file is unchanged.")
            } else {
                append("Nothing was run.")
            }
            append("\n\n")
            append(chunkingAdvice(toolName))
        }
    }

    /**
     * [FIX-261130-04] True when [rawTail] is one complete JSON value. No
     * stream at all (null) is not whole: the call's arguments never arrived.
     */
    internal fun isWholeJson(rawTail: String?): Boolean {
        val t = rawTail?.trim() ?: return false
        if (t.isEmpty()) return false
        return try {
            val tok = org.json.JSONTokener(t)
            val v = tok.nextValue()
            (v is org.json.JSONObject || v is org.json.JSONArray) && !tok.more()
        } catch (_: Exception) {
            false
        }
    }

    /**
     * How to fit the work under the output limit. Shared with the refusal of
     * a write whose truncated arguments [ToolJsonRepair] managed to close.
     */
    fun chunkingAdvice(toolName: String): String = when (toolName) {
        "file_write" ->
            "Do NOT retry the same oversized single call - it will be cut off at the same place. " +
                "Split the content into smaller chunks: write the first part with file_write, then " +
                "add each following part with file_write and append=true, keeping every call well " +
                "below the output limit. A short script run with shell_execute that generates the " +
                "file also works."
        "file_edit" ->
            "Do NOT retry the same oversized single call - it will be cut off at the same place. " +
                "Make smaller edits: replace one short old_string / new_string region per call, or " +
                "write large new sections with file_write and append=true, or apply the change with " +
                "a short script run with shell_execute."
        else ->
            "Do NOT retry the same oversized call - it will be cut off at the same place. Shorten " +
                "or split the arguments so each call fits within the output token limit (for long " +
                "scripts or text, write them to a file first in several file_write calls with " +
                "append=true, then pass the file path)."
    }
}
