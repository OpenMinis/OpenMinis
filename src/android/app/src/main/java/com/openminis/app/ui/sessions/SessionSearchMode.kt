package com.openminis.app.ui.sessions

import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.repository.SessionSearch

/**
 * [PAR-261117-01] How the chat list is searched (iOS FEAT-261117-01,
 * ccbac08e6 / 74b98ca06). A long press on the search button offers both; a
 * tap opens the one used last.
 *
 *  - [FULL_TEXT]: every message of every chat, 300 ms after the last
 *    keystroke - the search as it has always been, and the default, so
 *    nothing changes for someone who never opens the menu.
 *  - [QUICK]: the keywords against what the list already holds of each chat,
 *    its title and its last message, in memory and on every keystroke.
 */
enum class SessionSearchMode(val key: String) {
    QUICK("quick"),
    FULL_TEXT("fullText");

    companion object {
        /** The preference key, the same name iOS uses in UserDefaults. */
        const val PREF_KEY = "sessionList.searchMode"

        /** The stored mode; anything unknown or missing is [FULL_TEXT]. */
        fun fromKey(key: String?): SessionSearchMode = entries.firstOrNull { it.key == key } ?: FULL_TEXT
    }
}

/** [PAR-261117-01] Quick Filter's rule. Pure. */
object SessionQuickFilter {
    data class Hit(val session: ChatSessionEntity, val snippet: String?)

    /**
     * The chats of [sessions] that match [query], in their order. Keywords
     * are split as the full-text search splits them (whitespace separates,
     * case is ignored) and any one is enough. A chat matches by its title or
     * its last message; when the last message matched, the line holding the
     * keyword is shown under the title, where the keyword is highlighted.
     */
    fun filter(sessions: List<ChatSessionEntity>, query: String): List<Hit> {
        val terms = SessionSearch.searchTerms(query)
        if (terms.isEmpty()) return emptyList()
        fun has(text: String?) = text != null && terms.any { text.contains(it, ignoreCase = true) }
        return sessions.mapNotNull { s ->
            // The line of the last message that holds the keyword, cut so the
            // keyword stays in the row's two lines - as the full-text search.
            val line = s.lastMessage?.let { last ->
                SessionSearch.firstHit(last, terms)?.let { SessionSearch.searchHitLine(last, it) }
            }
            if (line == null && !has(s.title)) null else Hit(s, line)
        }
    }

    /** How long the list waits after a keystroke: not at all for [SessionSearchMode.QUICK]. */
    fun debounceMs(mode: SessionSearchMode): Long = if (mode == SessionSearchMode.QUICK) 0L else 300L
}
