package com.openminis.app.ui.navigation

/**
 * [FIX-261127-03] Where the two-pane detail column goes when the chat it shows
 * is deleted. Follows the Launch Session setting (Settings > Appearance,
 * `launch_session`): 0 Auto, 1 Last Session, 2 New Chat, 3 Home - the same
 * rule Windows, macOS and iOS now apply (INV-261127-02, plan C).
 *
 * Before this nothing watched deletions, so the pane kept the deleted chat's
 * id and showed an empty chat page for a session that no longer exists.
 */
object DeleteLanding {
    /** Auto resumes a chat updated within this window, as at cold start. */
    const val AUTO_FRESH_MS = 15L * 60 * 1000

    const val MODE_AUTO = 0
    const val MODE_LAST_SESSION = 1
    const val MODE_NEW_CHAT = 2
    const val MODE_HOME = 3

    /** A session row the list draws, in sidebar order. */
    data class Row(val id: String, val updatedAt: Long)

    sealed interface Landing {
        /** Not the shown chat, or not two panes: nothing moves. */
        data object Stay : Landing
        /** The empty "no conversation selected" placeholder. */
        data object Home : Landing
        data object NewChat : Landing
        data class Open(val sessionId: String) : Landing
    }

    /**
     * The rows the sidebar shows, in its order: Pinned (as drawn - nothing
     * while that section is folded), then each folder's shown rows (a collapsed
     * folder contributes none), then the date groups. A chat inside a collapsed
     * folder is never a candidate, so landing never needs a folder opened.
     */
    fun visibleOrder(
        pinned: List<Row>,
        folders: List<Pair<Boolean, List<Row>>>,
        dated: List<Row>,
    ): List<Row> = buildList {
        addAll(pinned)
        for ((collapsed, rows) in folders) if (!collapsed) addAll(rows)
        addAll(dated)
    }

    /**
     * @param shownId the persisted id of the chat the detail column shows, or
     *   null (placeholder). A draft never matches a deleted id.
     * @param visible [visibleOrder] as last drawn; may still hold the deleted
     *   rows, which are skipped here.
     */
    fun decide(
        twoPane: Boolean,
        shownId: String?,
        deletedIds: Set<String>,
        launchMode: Int,
        visible: List<Row>,
        nowMs: Long,
    ): Landing {
        if (!twoPane || shownId == null || shownId !in deletedIds) return Landing.Stay
        val first = visible.firstOrNull { it.id !in deletedIds && !isDraftSessionId(it.id) }
        return when (launchMode) {
            MODE_HOME -> Landing.Home
            MODE_NEW_CHAT -> Landing.NewChat
            MODE_LAST_SESSION -> first?.let { Landing.Open(it.id) } ?: Landing.Home
            // Auto, and any value this build does not know (Auto is the default).
            else -> when {
                first == null -> Landing.Home
                nowMs - first.updatedAt < AUTO_FRESH_MS -> Landing.Open(first.id)
                else -> Landing.NewChat
            }
        }
    }
}
