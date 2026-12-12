package com.openminis.app.agent

import com.openminis.app.logging.AppLogger
import org.json.JSONArray
import org.json.JSONObject

/**
 * [FIX-261105-01] Some GLM-family serving stacks leave the model's native
 * tool template inside an argument string -
 * `{"action": "execute_js<arg_key>script</arg_key><arg_value>..."}` - instead
 * of splitting it into fields, so the call fails validation with an error that
 * reads as if the model forgot the field.
 *
 * Owner decision (option C): change ONLY the error message. When a call has
 * already failed argument validation and what the model sent contains the
 * markup, one sentence telling it to resend the fields is appended to the
 * existing error. Arguments are never rewritten, stripped or split, and a call
 * that passes validation runs exactly as sent even when a string holds literal
 * `<arg_key>`. Same rule and text as iOS `ToolArgMarkupHint` and Windows
 * `preflight::append_arg_markup_hint`.
 */
object ToolArgMarkupHint {
    const val TEXT = "The arguments contain raw <arg_key>/<arg_value> markup; resend each one as its own JSON field."

    /**
     * The shapes of an argument-validation error on Android: preflight
     * refusals, a tool's own missing / invalid parameter errors, and
     * executeTool's unknown-tool answer ("Unknown tool: x"; iOS and Windows
     * say "Unknown tool 'x'").
     */
    private val ARGUMENT_ERROR_MARKERS = listOf(
        "Tool call rejected before execution",
        "Missing required",
        "Invalid browser_use input",
        "Unknown tool: ",
        " requires '",
    )

    fun isArgumentError(text: String): Boolean = ARGUMENT_ERROR_MARKERS.any { text.contains(it) }

    fun containsMarkup(s: String): Boolean = s.contains("<arg_key>") || s.contains("<arg_value>")

    /** Keys and string values, at any depth. */
    fun containsMarkup(value: Any?): Boolean = when (value) {
        is String -> containsMarkup(value)
        is JSONObject -> value.keys().asSequence().any { containsMarkup(it) || containsMarkup(value.opt(it)) }
        is JSONArray -> (0 until value.length()).any { containsMarkup(value.opt(it)) }
        else -> false
    }

    /**
     * [error] with [TEXT] appended when it is an argument-validation error and
     * the call's name, arguments (as the model sent them) or raw argument
     * stream carry the markup; otherwise [error] unchanged.
     */
    fun appending(error: String, name: String, args: JSONObject?, raw: String?): String {
        if (!isArgumentError(error) || error.contains(TEXT)) return error
        val found = containsMarkup(name) || containsMarkup(args) || (raw != null && containsMarkup(raw))
        if (!found) return error
        AppLogger.warning("ToolPreflight", "arg markup in failed call tool=$name: hint appended")
        return if (error.isEmpty()) TEXT else "$error $TEXT"
    }
}
