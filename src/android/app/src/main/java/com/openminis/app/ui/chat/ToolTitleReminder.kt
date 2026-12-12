package com.openminis.app.ui.chat

import org.json.JSONObject

/**
 * [T-tool-title-reminder] Gentle one-time nudge for a missing `tool_title`.
 * Mirrors iOS `ToolTitleReminder` (AIChatViewModel+ConcurrentTools.swift),
 * with the identical text and marker, so a session synced between platforms is
 * recognised as already reminded on either side.
 *
 * Some models skip `tool_title` even though the schema marks it required. The
 * tool still runs, but its card can only show the raw command. A short, soft
 * `<system-reminder>` is appended to the model-facing result of a titled tool
 * that came back without a title — on the 1st, 11th, 21st… such call. Counting
 * and throttling live in [com.openminis.app.agent.ToolLoopDetector.recordToolTitle]
 * (the loop detector's lock, warning buckets and reset lifecycle); this object
 * only holds the text and the display-side helpers. The UI never shows it: the
 * live card is filled from the tool's own output, and the reload path strips it
 * with [stripForDisplay].
 */
object ToolTitleReminder {
    /** Unique tag, so detection/stripping never touch any other reminder. */
    const val MARKER = "[minis:tool-title-reminder]"

    const val TEXT = "<system-reminder>$MARKER This is a soft reminder. " +
        "This tool call has no `tool_title`; please include a short one next time.</system-reminder>"

    /**
     * [FIX-261031-16] For a call that put its title under `title`. Same marker,
     * so [stripForDisplay] removes it too. Mirrors iOS `wrongKeyText`.
     */
    const val WRONG_KEY_TEXT = "<system-reminder>$MARKER This tool call put its title in `title`, " +
        "but the parameter is named `tool_title`. Please use `tool_title` next time.</system-reminder>"

    /** True when the call has no usable title: absent, not a string, or blank. */
    fun isMissingTitle(args: JSONObject): Boolean = nonBlank(args, "tool_title") == null

    /**
     * [FIX-261031-16] The title to show for a call: `tool_title`, else `title`.
     * DeepSeek models write it under `title` on about half their calls (10-31
     * tester data) and keep doing so once it is in the history; the card then
     * fell back to the tool name although the model had written a title.
     */
    fun titleOf(args: JSONObject): String? = nonBlank(args, "tool_title") ?: nonBlank(args, "title")

    /** [titleOf] for stored / raw arguments; null when they do not parse. */
    fun titleOf(argsJson: String): String? =
        runCatching { JSONObject(argsJson) }.getOrNull()?.let { titleOf(it) }

    /** The call has no `tool_title` but carries one under `title`. */
    fun usesWrongKey(args: JSONObject): Boolean = isMissingTitle(args) && nonBlank(args, "title") != null

    private fun nonBlank(args: JSONObject, key: String): String? =
        (args.opt(key) as? String)?.takeIf { it.isNotBlank() }

    /** Only tools whose schema asks for a title; MCP tools etc. are never "missing" one. */
    fun declaresTitle(parameterNames: Collection<String>): Boolean = "tool_title" in parameterNames

    /** Append the note after the real output. */
    fun appending(content: String, note: String = TEXT): String =
        if (content.isEmpty()) note else content + "\n\n" + note

    private val displayRe = Regex("""\n*<system-reminder>\[minis:tool-title-reminder\][\s\S]*?</system-reminder>""")

    /** The tool output as the user should see it: only this note removed. */
    fun stripForDisplay(text: String): String =
        if (!text.contains(MARKER)) text else displayRe.replace(text, "")
}
