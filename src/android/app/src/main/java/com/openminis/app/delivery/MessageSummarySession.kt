package com.openminis.app.delivery

import com.openminis.app.data.db.ChatDao
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.repository.ChatRepository
import java.io.File

/**
 * The one built-in, permanently pinned read-only inbox session.
 *
 * It is a normal row in `sessions` with a reserved id rather than a new
 * session kind: no schema migration, and every existing query keeps working.
 * The id is stable across installs/backups and contains no `/`, so it is safe
 * in navigation routes and deep links.
 *
 * The inbox has no model and never streams. Messages are inserted directly by
 * [SessionSummaryInbox]; the dedicated summary screen reads them without a
 * ChatViewModel.
 */
object MessageSummarySession {
    const val ID = "message-summary-0000-0000-0000-000000000001"

    /** `source` column value; also lets backup/debug tell it apart from user chats. */
    const val SOURCE = "message_summary"

    /** `category` column value — drives the session-row icon. */
    const val CATEGORY = "message_summary"

    /**
     * Stored title. The UI renders a localized string instead; this value is
     * what non-UI readers (debug RPC, session CLI, backup) see.
     */
    const val TITLE_ZH = "消息汇总"

    /**
     * Higher than any user pin so any code that still sorts by `pinned_at`
     * (older lists, debug tools) keeps it first. The home list renders it
     * outside the normal grouping entirely.
     */
    const val PINNED_AT = Long.MAX_VALUE

    fun isSummary(id: String?): Boolean = id == ID

    /**
     * The inbox has no workspace: it only receives messages. Messages live in
     * the database and long reports in the global `shared/summaries` directory,
     * so remove any per-session directory left by older builds or a restore.
     * Safe when the directory is absent; returns the bytes freed.
     */
    fun removeWorkspace(filesDir: File): Long =
        com.openminis.app.data.session.SessionStorage(filesDir).deleteFiles(ID)

    /**
     * Idempotently create the inbox row.
     *
     * An existing row is returned untouched: its `updated_at`, `last_message`
     * and pin belong to the inbox, and re-writing them on every app start
     * would make the row look freshly active.
     */
    suspend fun ensure(repo: ChatRepository): ChatSessionEntity = ensure(repo.dao)

    /** Restore-side entry point: it only has a DAO, not the repository. */
    suspend fun ensure(dao: ChatDao): ChatSessionEntity {
        dao.getSession(ID)?.let { return it }
        val now = System.currentTimeMillis()
        val row = ChatSessionEntity(
            id = ID,
            title = TITLE_ZH,
            modelId = "",
            createdAt = now,
            updatedAt = now,
            category = CATEGORY,
            source = SOURCE,
            memoryEnabled = 0,
            pinnedAt = PINNED_AT,
        )
        // IGNORE, not REPLACE: two callers (home list, tool, restore) can race
        // and a REPLACE would clobber an inbox that already has messages.
        dao.insertSessionIgnore(row)
        return dao.getSession(ID) ?: row
    }
}
