package com.openminis.app.widget

import android.content.Context
import com.openminis.app.agent.userask.UserAskCenter
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.db.ChatDao
import com.openminis.app.data.db.WidgetSessionRow
import com.openminis.app.service.SessionActivityTracker
import com.openminis.app.service.SessionBadgeStore
import com.openminis.app.service.SessionUnreadStore

/**
 * [FEAT-WIDGET-V2-ANDROID] What a "Chats" widget lists and how each row is
 * marked: the content type and scope chosen in its configuration, and the
 * per-chat states the app already tracks.
 */
object WidgetChatsData {

    /** The content types of the shared spec, section 8. Keys are stored in prefs. */
    enum class Content(val key: String) {
        RECENT("recent"), UNFINISHED("unfinished"), PINNED("pinned");

        companion object {
            fun fromKey(key: String?): Content = entries.firstOrNull { it.key == key } ?: RECENT
        }
    }

    /**
     * Why a chat is unfinished. The names are the shared spec's `reason`
     * values. Android has no Recap, so it knows only these two (both "hard"
     * signals); `error` and `scheduled_failed` are not detected here.
     */
    enum class Reason(val wire: String) {
        /** A question card is waiting for the user's answer. */
        PENDING_ASK("pending_ask"),

        /** The reply was cut off when the app went to the background. */
        INTERRUPTED("interrupted"),
    }

    /** The app's live per-chat states, as sets of session ids. */
    data class Signals(
        /** Chats with a question card waiting (UserAskCenter). */
        val awaiting: Set<String> = emptySet(),
        /** Chats carrying the "paused" badge (SessionBadgeStore). */
        val interrupted: Set<String> = emptySet(),
        /**
         * Chats working right now (SessionActivityTracker). In memory only:
         * empty after the process restarts, until a chat runs again.
         */
        val running: Set<String> = emptySet(),
        /** Chats with the unread dot (SessionUnreadStore). */
        val unread: Set<String> = emptySet(),
    ) {
        companion object {
            /** Read the stores as they are now. Each is a StateFlow value: no I/O. */
            fun current(): Signals = Signals(
                awaiting = UserAskCenter.awaitingSessionIds.value,
                interrupted = SessionBadgeStore.byId.value
                    .filterValues { SessionBadgeStore.SessionBadgeState.PAUSED in it }.keys,
                // [FIX-261124-06] Working chats only (not waiting for a schedule).
                running = SessionActivityTracker.spinningSessions.value,
                unread = SessionUnreadStore.ids.value,
            )
        }
    }

    /** One row of the widget. */
    data class Row(
        val session: WidgetSessionRow,
        /** Set only in the "Unfinished" content. */
        val reason: Reason? = null,
        val running: Boolean = false,
        val unread: Boolean = false,
    ) {
        val pinned: Boolean get() = session.pinnedAt != null
    }

    /** The one leading mark a row may carry: at most one, so a row stays quiet. */
    enum class Dot { NONE, RUNNING, UNREAD }

    /** Running wins over unread: a chat at work is the more current fact. */
    fun dot(row: Row): Dot = when {
        row.running -> Dot.RUNNING
        row.unread -> Dot.UNREAD
        else -> Dot.NONE
    }

    /** The reason of [sessionId], the stronger one first, or null. */
    fun reason(sessionId: String, signals: Signals): Reason? = when (sessionId) {
        in signals.awaiting -> Reason.PENDING_ASK
        in signals.interrupted -> Reason.INTERRUPTED
        else -> null
    }

    /**
     * The "Unfinished" list from the sessions the signals name: chats waiting
     * for an answer first, then interrupted ones, each newest first.
     */
    fun unfinished(sessions: List<WidgetSessionRow>, signals: Signals, limit: Int): List<Row> =
        sessions.mapNotNull { s -> reason(s.id, signals)?.let { mark(s, signals, it) } }
            .sortedWith(
                compareBy<Row> { it.reason!!.ordinal }
                    .thenByDescending { it.session.updatedAt }
                    .thenBy { it.session.id },
            )
            .take(limit)

    fun mark(session: WidgetSessionRow, signals: Signals, reason: Reason? = null): Row = Row(
        session = session,
        reason = reason,
        running = session.id in signals.running,
        unread = session.id in signals.unread,
    )

    /**
     * The rows for one widget.
     *
     * @param folderId "Recent" only: limit to this group. A group that no
     *   longer exists is the same as no group - the widget falls back to all
     *   chats rather than going empty for good.
     */
    fun load(
        dao: ChatDao,
        content: Content,
        folderId: String?,
        signals: Signals,
        limit: Int = WidgetRecentStore.LIMIT,
    ): List<Row> = when (content) {
        Content.RECENT -> {
            val scoped = folderId?.takeIf { id -> dao.foldersForWidget().any { it.id == id } }
            val sessions = if (scoped != null) dao.recentSessionsForWidgetInFolder(scoped, limit)
            else dao.recentSessionsForWidget(limit)
            sessions.map { mark(it, signals) }
        }
        Content.PINNED -> dao.pinnedSessionsForWidget(limit).map { mark(it, signals) }
        Content.UNFINISHED -> {
            val ids = (signals.awaiting + signals.interrupted).toList()
            // SQLite caps bound variables; the signal sets are small, but a
            // stale badge store must not be able to break the query.
            val sessions = ids.chunked(500).flatMap { dao.widgetSessionsByIds(it) }
            unfinished(sessions, signals, limit)
        }
    }

    fun load(context: Context, config: WidgetPrefs.ChatsConfig): List<Row> = load(
        AppDatabase.getInstance(context.applicationContext).chatDao(),
        config.content, config.folderId, Signals.current(),
    )
}
