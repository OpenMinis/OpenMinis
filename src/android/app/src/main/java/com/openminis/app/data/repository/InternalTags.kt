package com.openminis.app.data.repository

import com.openminis.app.util.ReusedRegex

/**
 * [T-preview-scheduled-tag-leak] The app-authored envelopes that can sit in a
 * message's text, and how a one-line preview (session list, restore rebuild)
 * gets rid of them. Pure, so every variant is unit-tested.
 *
 * - `<system-reminder>…</system-reminder>`: runtime nudges in user-role rows.
 * - `<user-attached-files>…</user-attached-files>`: the attached-file listing
 *   appended to a user turn for the model.
 * - `[attached image: …]` / `[image omitted to save context …]`: attachment
 *   captions written for the model.
 * - `<scheduled_task …>…</scheduled_task>`: a scheduled fire
 *   (ScheduledTaskMarker), previewed as one readable line instead.
 * - `<agent_callback …>`: handled by AgentCallback.parse / its preview line.
 *
 * The strippers ignore case and tolerate a tag that was never closed (a row
 * cut short, a hand-typed fragment): an unclosed opener drops everything
 * after it, never leaving the raw tag on screen. A stray closing tag is
 * dropped too.
 */
internal object InternalTags {

    // [PERF-261107-01] ReusedRegex (one Matcher per thread) behind a literal
    // pre-check: a preview runs these on a whole reply, and on Android every
    // new Matcher holds a native copy of its input until a GC (GH #426 / #518 /
    // #453). Each pre-check is a necessary condition for its pattern - the
    // literal the pattern starts with, matched with ignoreCase at least as
    // loosely - so a reply without the envelope never builds a Matcher, and
    // one with it gets exactly the regex's result.
    private val SYSTEM_REMINDER = ReusedRegex(
        """<system-reminder\b[^>]*>.*?(?:</system-reminder\s*>|\z)""",
        setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
    )
    private val ATTACHED_FILES = ReusedRegex(
        """<user-attached-files\b[^>]*>.*?(?:</user-attached-files\s*>|\z)""",
        setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
    )
    private val STRAY_CLOSERS = ReusedRegex(
        """</(?:system-reminder|user-attached-files|scheduled_task)\s*>""",
        setOf(RegexOption.IGNORE_CASE),
    )
    private val ATTACHED_CAPTION = ReusedRegex("""\[attached [A-Za-z]+:[^\]]*]""")
    private val IMAGE_OMITTED = ReusedRegex("""\[image omitted to save context[^\]]*]""")
    private val SCHEDULED_OPENER = ReusedRegex("""^\s*<scheduled_task\b""", setOf(RegexOption.IGNORE_CASE))

    private fun mayHoldReminder(s: String) = s.contains("<system-reminder", ignoreCase = true)

    fun stripSystemReminders(raw: String): String =
        (if (mayHoldReminder(raw)) SYSTEM_REMINDER.replaceAll(raw, "") else raw).trim()

    /** Every envelope a preview must not show, plus the attachment captions. */
    fun stripForPreview(raw: String): String {
        var s = raw
        if (mayHoldReminder(s)) s = SYSTEM_REMINDER.replaceAll(s, "")
        if (s.contains("<user-attached-files", ignoreCase = true)) s = ATTACHED_FILES.replaceAll(s, "")
        if (s.contains("</system-reminder", ignoreCase = true) ||
            s.contains("</user-attached-files", ignoreCase = true) ||
            s.contains("</scheduled_task", ignoreCase = true)
        ) s = STRAY_CLOSERS.replaceAll(s, "")
        if (s.contains("[attached ")) s = ATTACHED_CAPTION.replaceAll(s, "")
        if (s.contains("[image omitted to save context")) s = IMAGE_OMITTED.replaceAll(s, "")
        return s.trim()
    }

    /** True when [s] could start with `<scheduled_task` after whitespace; cheap, no Matcher. */
    private fun mayOpenScheduled(s: String): Boolean {
        val k = s.indexOfFirst { !it.isWhitespace() }
        return k >= 0 && s.regionMatches(k, "<scheduled_task", 0, "<scheduled_task".length, ignoreCase = true)
    }

    /**
     * The preview line of a scheduled fire's row, or null when [text] is not
     * one. iOS previews a fire (an agent callback of kind "scheduled") as
     * "Scheduled task · <title> · <status>"; Android's envelope carries no
     * status, so it is "<noun> · <label>", the prompt standing in for a blank
     * label. An envelope too damaged to parse still reads as the noun alone,
     * never as the raw tag.
     */
    fun scheduledPreviewLine(text: String, noun: String, clean: (String) -> String): String? {
        val bare = stripSystemReminders(text)
        if (!mayOpenScheduled(bare) || !SCHEDULED_OPENER.containsMatchIn(bare)) return null
        val marker = com.openminis.app.scheduled.ScheduledTaskMarker.parse(bare)
            ?: return noun
        val name = marker.label.trim().ifEmpty { clean(marker.prompt) }.trim()
        return if (name.isEmpty()) noun else "$noun · $name"
    }
}
