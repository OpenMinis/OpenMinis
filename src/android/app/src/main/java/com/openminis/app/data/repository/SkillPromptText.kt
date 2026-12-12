package com.openminis.app.data.repository

/**
 * [PAR-261111-04] How a skill's description and trigger words reach the model
 * in the `<available_skills>` list. Port of iOS `SkillPromptText`
 * (90f821d13, FEAT-261107-01, OpenMinis/OpenMinis#531); Windows 320f8e43a
 * has the same description rule.
 *
 * The description used to be cut at 200 characters with a hard prefix, and
 * authors often put the trigger words in its second half, so the skill never
 * fired. Now: 300 characters for the description, plus an optional
 * `triggers:` frontmatter field (at most 50 characters) shown next to it. Both
 * are cut at a separator (、，,；;。！？: newline, or ". ") where one is close
 * enough to the limit, else hard; a cut text ends in "…".
 *
 * Lengths count Unicode code points, so a CJK character or an emoji counts
 * as one, like iOS's Characters (a combined emoji sequence may count as more).
 */
object SkillPromptText {
    const val DESCRIPTION_LIMIT = 300
    const val TRIGGERS_LIMIT = 50

    private val SEPARATORS = setOf(
        '、'.code, '，'.code, ','.code, '；'.code, ';'.code, '。'.code, '！'.code, '!'.code,
        '？'.code, '?'.code, '：'.code, ':'.code, '\n'.code,
    )
    private const val ITEM_SEPARATORS = ",，、;；\n"
    private const val QUOTES = "\"'“”‘’"

    /** Number of characters as the limits count them. */
    fun length(text: String): Int = text.codePointCount(0, text.length)

    /** Length of the triggers as the model would see them uncut: items joined with ", ". */
    fun triggersLength(items: List<String>): Int = length(items.joinToString(", "))

    /** What Settings > Skills says about a skill over a limit. */
    data class LengthNote(
        val descriptionLength: Int,
        val triggersLength: Int,
        val descriptionOver: Boolean,
        val triggersOver: Boolean,
    )

    /** Null when both the description and the triggers fit their limits. */
    fun lengthNote(description: String, triggers: List<String>): LengthNote? {
        val d = length(description)
        val t = triggersLength(triggers)
        if (d <= DESCRIPTION_LIMIT && t <= TRIGGERS_LIMIT) return null
        return LengthNote(d, t, d > DESCRIPTION_LIMIT, t > TRIGGERS_LIMIT)
    }

    /**
     * [text] within [limit] characters, cut at the last separator in the
     * second half of the allowed length when there is one.
     */
    fun truncate(text: String, limit: Int): String {
        val cps = text.codePoints().toArray()
        if (cps.size <= limit || limit <= 0) return text
        var cut = limit
        var i = limit - 1
        while (i >= limit / 2) {
            val c = cps[i]
            // ". " ends an English sentence; a bare "." may be a version or a decimal.
            val sentenceDot = c == '.'.code && i + 1 < cps.size && Character.isWhitespace(cps[i + 1])
            if (c in SEPARATORS || sentenceDot) {
                cut = i
                break
            }
            i--
        }
        val kept = String(cps, 0, cut).trim { it == ' ' || it == '\t' }
        return "$kept…"
    }

    /**
     * The trigger words of a `triggers:` value: a string separated by
     * , ， 、 ; ； or newlines, or a flow list `[a, b]`. Quotes are stripped;
     * empty and repeated items dropped.
     */
    fun parseTriggers(raw: String): List<String> {
        var text = raw.trim()
        if (text.startsWith("[") && text.endsWith("]")) text = text.substring(1, text.length - 1)
        return clean(text.split(*ITEM_SEPARATORS.toCharArray()))
    }

    /** Items of a YAML block list (the text after each "- "). */
    fun parseTriggerItems(items: List<String>): List<String> = clean(items.flatMap { parseTriggers(it) })

    private fun clean(items: List<String>): List<String> {
        val seen = HashSet<String>()
        val out = ArrayList<String>()
        for (item in items) {
            val t = item.trim { it.isWhitespace() || it in QUOTES }
            if (t.isEmpty() || !seen.add(t)) continue
            out.add(t)
        }
        return out
    }

    /**
     * The triggers as the model sees them: whole items joined with ", " while
     * they fit in [limit]; a dropped tail ends in "…". A first item longer
     * than the limit is cut like a description. "" when there are none.
     */
    fun triggersText(items: List<String>, limit: Int = TRIGGERS_LIMIT): String {
        if (items.isEmpty()) return ""
        val full = items.joinToString(", ")
        if (length(full) <= limit) return full
        val kept = ArrayList<String>()
        for (item in items) {
            if (length((kept + item).joinToString(", ")) > limit) break
            kept.add(item)
        }
        if (kept.isEmpty()) return truncate(items[0], limit)
        return kept.joinToString(", ") + "…"
    }
}
