package com.openminis.app.ui.chat

import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.FolderMemberTitle

/**
 * [T-autogroup-folder-titles] Recent chat titles after a group's line in the
 * group offer, so the model sees what a group holds instead of guessing from
 * its name (iOS FolderOfferFormat, 72350576a; Windows `folder_offer_format`).
 *
 * `"Work" — desc (e.g. "A", "B", "C")`, or `"Work" (e.g. …)` without a
 * description. Groups with no usable title keep their plain line, and when no
 * group has one the offer is byte-identical to the plain list.
 *
 * [FEAT-261104-02] Rules for the examples:
 *  - up to [TITLES_PER_FOLDER] per group and [MAX_FOLDERS] groups per offer;
 *  - newest first, but titles the user filed by hand come before the ones
 *    auto-grouping filed, so a wrong auto filing cannot become the evidence
 *    for the next one;
 *  - empty and default titles ("New Chat") are skipped;
 *  - all examples of one request share [AUTO_GROUP_EXAMPLE_CHAR_BUDGET]
 *    characters, handed out round-robin (every group's 1st title, then every
 *    group's 2nd, ...). The first title that does not fit ends the hand-out:
 *    nothing after it is sent and no title is cut in the middle. Group names
 *    are always sent; only the examples are budgeted.
 */
internal object FolderOfferFormat {
    const val TITLES_PER_FOLDER = 5

    /** At most this many groups are offered to the model in one request. */
    const val MAX_FOLDERS = 10

    /** Characters (code points) of example titles per request, all groups together. */
    const val AUTO_GROUP_EXAMPLE_CHAR_BUDGET = 1000

    /** Rows kept per group: more than shown, so duplicates and defaults can be skipped. */
    const val FETCH_PER_FOLDER = 16
    const val TITLE_LIMIT = 40

    /** The prompt sentence added when some group carries example titles (iOS, verbatim). */
    const val EXAMPLES_NOTE =
        "The quoted titles after \"e.g.\" are recent chats already in that group; " +
            "they only show the group's topic and are not titles for this conversation. "

    /**
     * Placeholder titles a chat carries before it has a real one. They say
     * nothing about a group, so they are never examples. Compared after
     * [clean], case-insensitively.
     */
    private val DEFAULT_TITLES = setOf(
        ChatViewModel.UNTITLED_SESSION_TITLE,
        "New Conversation", "Untitled",
        "新对话", "新對話", "新会话", "新會話", "新聊天", "未命名",
    ).map { it.lowercase() }.toSet()

    /**
     * A group's newest member activity (ms) and its titles in example order:
     * hand-filed ones newest first, then auto-filed ones newest first.
     */
    data class Recent(val activity: Long, val titles: List<String>)

    /**
     * One title as shown: one line, spaces collapsed, at most [TITLE_LIMIT]
     * code points (an ellipsis marks a cut). Double quotes become single as on
     * iOS; on top of that, as the group names already are
     * ([ChatViewModel.promptSafe]), nothing in a title may close the quoted
     * example or the bracketed group list: curly double quotes become single,
     * brackets become parentheses, `;` (the list separator) a comma, braces
     * and backslashes a space, and invisible format/bidi controls go.
     */
    fun clean(title: String): String {
        val flat = title
            .replace(Regex("[\"\\u201C\\u201D]"), "'")
            .replace('[', '(').replace(']', ')')
            .replace(';', ',')
            .replace(Regex("[{}\\\\]"), " ")
            .replace(Regex("\\p{Cf}"), "")
            .replace(Regex("[\\s\\u2028\\u2029\\u00A0]+"), " ")
            .trim()
        if (flat.codePointCount(0, flat.length) <= TITLE_LIMIT) return flat
        return flat.substring(0, flat.offsetByCodePoints(0, TITLE_LIMIT - 1)) + "…"
    }

    fun isDefaultTitle(cleaned: String): Boolean = cleaned.lowercase() in DEFAULT_TITLES

    /** Example-ordered titles → at most [TITLES_PER_FOLDER] distinct, non-empty, non-default ones. */
    fun sample(titles: List<String>): List<String> {
        val out = mutableListOf<String>()
        val seen = mutableSetOf<String>()
        for (t in titles) {
            val c = clean(t)
            if (c.isEmpty() || isDefaultTitle(c) || !seen.add(c)) continue
            out += c
            if (out.size == TITLES_PER_FOLDER) break
        }
        return out
    }

    private fun length(s: String) = s.codePointCount(0, s.length)

    /**
     * Hand out [budget] characters round-robin over [perGroup] (each list
     * already in example order): rank 1 of every group, then rank 2, and so
     * on. Stops for good at the first title that would overrun the budget, so
     * a later, shorter title never jumps the queue and no title is cut.
     */
    fun allocate(perGroup: List<List<String>>, budget: Int = AUTO_GROUP_EXAMPLE_CHAR_BUDGET): List<List<String>> {
        val out = perGroup.map { mutableListOf<String>() }
        var used = 0
        val ranks = perGroup.maxOfOrNull { it.size } ?: 0
        for (rank in 0 until ranks) {
            for ((g, titles) in perGroup.withIndex()) {
                val t = titles.getOrNull(rank) ?: continue
                val n = length(t)
                if (used + n > budget) return out
                used += n
                out[g] += t
            }
        }
        return out
    }

    /**
     * The offer's lines with titles added: [ids] in offer order, [lines] their
     * plain lines; [recent]: group id → activity and titles. Only the first
     * [MAX_FOLDERS] groups are offered. Returns the lines and how many got
     * titles.
     */
    fun lines(
        ids: List<String>,
        lines: List<String>,
        recent: Map<String, Recent>,
        budget: Int = AUTO_GROUP_EXAMPLE_CHAR_BUDGET,
    ): Pair<List<String>, Int> {
        val offered = ids.zip(lines).take(MAX_FOLDERS)
        val examples = allocate(offered.map { (id, _) -> recent[id]?.let { sample(it.titles) } ?: emptyList() }, budget)
        var withTitles = 0
        val out = offered.mapIndexed { i, (_, line) ->
            val e = examples[i]
            if (e.isEmpty()) return@mapIndexed line
            withTitles++
            line + " (e.g. " + e.joinToString(", ") { "\"$it\"" } + ")"
        }
        return out to withTitles
    }

    /**
     * Rows from [com.openminis.app.data.db.ChatDao.titledFolderMembers]
     * (ordered by group, newest first) → per group, hand-filed titles newest
     * first and then auto-filed ones, at most [perFolder] of each; activity =
     * the newest titled member.
     */
    fun group(rows: List<FolderMemberTitle>, perFolder: Int = FETCH_PER_FOLDER): Map<String, Recent> {
        class Acc(val activity: Long) {
            val manual = mutableListOf<String>()
            val auto = mutableListOf<String>()
        }
        val acc = linkedMapOf<String, Acc>()
        for (row in rows) {
            val a = acc.getOrPut(row.folderId) { Acc(row.updatedAt) }
            val bucket = if (row.folderSource == ChatSessionEntity.FOLDER_SOURCE_AUTO) a.auto else a.manual
            if (bucket.size < perFolder) bucket += row.title
        }
        return acc.mapValuesTo(linkedMapOf()) { (_, a) -> Recent(a.activity, a.manual + a.auto) }
    }
}
