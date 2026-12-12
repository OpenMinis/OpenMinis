package com.openminis.app.data.db

import androidx.room.ColumnInfo
import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.RawQuery
import androidx.room.Update
import androidx.sqlite.db.SupportSQLiteQuery
import kotlinx.coroutines.flow.Flow

/**
 * Row projection for `ChatRepository.querySessionsMeta` (T188 — backing
 * the `minis-sessions-cli list` offload command). The SELECT shape is
 * dynamic (built from optional keyword/date/IN-list conditions), so we
 * use [RawQuery] + this POJO instead of a static `@Query`. Column names
 * here must exactly match the aliases the dynamic SQL emits — Room
 * binds by column name, not by ordinal.
 */
data class SessionMetaRow(
    val id: String,
    val title: String?,
    @ColumnInfo(name = "first_user_msg") val firstUserMsg: String?,
    val source: String?,
    @ColumnInfo(name = "created_at") val createdAt: Long,
    @ColumnInfo(name = "updated_at") val updatedAt: Long,
    @ColumnInfo(name = "msg_count") val msgCount: Int,
    /** [T-sessions-cli-update] Group membership and icon (category) for `list`. */
    @ColumnInfo(name = "folder_id") val folderId: String? = null,
    val category: String? = null,
)

/**
 * Row projection for `ChatRepository.searchMessages` (T188 — backing
 * the `minis-sessions-cli search` offload command). Same RawQuery
 * pattern as [SessionMetaRow] — keyword count varies per call, so the
 * WHERE clause is built dynamically and bound with positional args.
 */
data class MessageSearchRow(
    @ColumnInfo(name = "session_id") val sessionId: String,
    val id: String,
    val role: String,
    @ColumnInfo(name = "created_at") val createdAt: Long,
    @ColumnInfo(name = "parts_json") val partsJson: String,
)

/**
 * Row projection for [ChatDao.lastMessageTailPerSession] (T-android-session-
 * paused-badge-hardkill). One row = the last message of a session (by
 * sort_order), carrying just the fields needed to decide whether the agent loop
 * was left interrupted, without loading the full history.
 */
data class SessionTailRow(
    @ColumnInfo(name = "session_id") val sessionId: String,
    val role: String,
    @ColumnInfo(name = "parts_json") val partsJson: String,
    @ColumnInfo(name = "created_at") val createdAt: Long,
)

/**
 * [T-android-error-persist-current-turn] One row of a session read newest-first
 * while looking for the current turn's assistant row (see
 * [ChatDao.messageHeadNewestFirst]).
 */
data class MessageHeadRow(
    val id: String,
    val role: String,
    @ColumnInfo(name = "parts_json") val partsJson: String,
)

/** [T-android-chat-title-follows-store] What a chat's top bar shows of its session row. */
data class SessionTitleRow(val title: String?, val category: String?)

/**
 * [FEAT-WIDGET-V1-ANDROID] One row of the home-screen "Chats" widget: only the
 * columns it draws, so the widget never loads whole session rows.
 */
data class WidgetSessionRow(
    val id: String,
    val title: String?,
    @ColumnInfo(name = "last_message") val lastMessage: String?,
    @ColumnInfo(name = "updated_at") val updatedAt: Long,
    @ColumnInfo(name = "pinned_at") val pinnedAt: Long?,
    @ColumnInfo(name = "folder_id") val folderId: String?,
    val category: String?,
)

@Dao
interface ChatDao {
    // Sessions
    /**
     * [FEAT-WIDGET-V1-ANDROID] The newest sessions for the home-screen widget.
     *
     * Plain `updated_at` order, newest first. Pinned chats do NOT lead, unlike
     * the home list's "Pinned" section (owner decision, 2026-11-14): with a
     * few pinned chats on top, the chat that just got a message sat below the
     * visible rows of a 4x2 widget. `pinned_at` is still returned, for a later
     * "pinned" content type.
     *
     * Sub agent sessions are left out in SQL, before the LIMIT, for the reason
     * given on [listRecentTopLevelSessions]. Not suspend: it is called from
     * the RemoteViewsFactory's binder thread.
     */
    @Query(
        "SELECT id, title, last_message, updated_at, pinned_at, folder_id, category FROM sessions " +
            "WHERE parent_session_id IS NULL " +
            "ORDER BY updated_at DESC, id ASC LIMIT :limit"
    )
    fun recentSessionsForWidget(limit: Int): List<WidgetSessionRow>

    /** [FEAT-WIDGET-V2-ANDROID] "Recent" limited to one group, same order and exclusion. */
    @Query(
        "SELECT id, title, last_message, updated_at, pinned_at, folder_id, category FROM sessions " +
            "WHERE parent_session_id IS NULL AND folder_id = :folderId " +
            "ORDER BY updated_at DESC, id ASC LIMIT :limit"
    )
    fun recentSessionsForWidgetInFolder(folderId: String, limit: Int): List<WidgetSessionRow>

    /**
     * [FEAT-WIDGET-V2-ANDROID] The widget's "Pinned" content: every pinned
     * chat, in a group or not, newest pin first. Wider than the home list's
     * "Pinned" section, which leaves grouped chats to their group card - a
     * flat widget list has no group cards to find them in.
     */
    @Query(
        "SELECT id, title, last_message, updated_at, pinned_at, folder_id, category FROM sessions " +
            "WHERE parent_session_id IS NULL AND pinned_at IS NOT NULL " +
            "ORDER BY pinned_at DESC, id ASC LIMIT :limit"
    )
    fun pinnedSessionsForWidget(limit: Int): List<WidgetSessionRow>

    /** [FEAT-WIDGET-V2-ANDROID] The named sessions (the "Unfinished" content), sub agent sessions left out. */
    @Query(
        "SELECT id, title, last_message, updated_at, pinned_at, folder_id, category FROM sessions " +
            "WHERE parent_session_id IS NULL AND id IN (:ids)"
    )
    fun widgetSessionsByIds(ids: List<String>): List<WidgetSessionRow>

    /** [FEAT-WIDGET-V2-ANDROID] Groups for the widget's scope choice; not suspend, as the queries above. */
    @Query("SELECT * FROM folders WHERE id != '' ORDER BY updated_at DESC")
    fun foldersForWidget(): List<FolderEntity>

    @Query("SELECT * FROM sessions ORDER BY updated_at DESC")
    fun observeSessions(): Flow<List<ChatSessionEntity>>

    @Query("SELECT * FROM sessions ORDER BY updated_at DESC")
    suspend fun listSessions(): List<ChatSessionEntity>

    /**
     * [T-android-moveto-perf] Bounded, pre-filtered session list for pickers
     * that only ever show recent sessions (the "Move to" sheet).
     *
     * Deliberately a NEW method rather than a LIMIT on [listSessions]: that one
     * has callers which genuinely need every row — backup export, storage
     * accounting, the parent-id map, first-launch routing — and silently
     * truncating it would corrupt their results rather than merely slow them.
     *
     * The child-session exclusion is done in SQL, not by the caller, because
     * `isChild` is a computed Kotlin property over `parent_session_id` rather
     * than a column. Filtering after a LIMIT would apply the cap to rows that
     * are then thrown away, so a user whose most recent sessions happen to be
     * agent children would get a near-empty picker. Filtering first means the
     * limit counts only rows that can actually be shown.
     */
    @Query(
        "SELECT * FROM sessions WHERE parent_session_id IS NULL AND id != :excludeId " +
            "ORDER BY updated_at DESC LIMIT :limit",
    )
    suspend fun listRecentMovableSessions(
        excludeId: String,
        limit: Int = 50,
    ): List<ChatSessionEntity>

    @Query("SELECT * FROM sessions WHERE id = :id")
    suspend fun getSession(id: String): ChatSessionEntity?

    /** [FEAT-261124-05] Every session id, for `minis-sessions-cli files` to suggest ids from a prefix. */
    @Query("SELECT id FROM sessions")
    suspend fun allSessionIds(): List<String>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insertSession(session: ChatSessionEntity)

    /**
     * [FIX-261105-12] Rewrite an existing session row in place. Unlike
     * [insertSession] (REPLACE = DELETE + INSERT), an UPDATE does not fire the
     * ON DELETE CASCADE on messages and compact_markers, so the session's
     * children survive. Every column of the entity is written, so a column
     * added later is never left out. Returns the rows changed (0 = no row).
     */
    @Update
    suspend fun updateSessionRow(session: ChatSessionEntity): Int

    /**
     * [T-android-chat-title-follows-store] The stored title and category of
     * one session, re-emitted when the sessions table changes; null while the
     * row does not exist. No schema change - a projection of existing columns.
     */
    @Query("SELECT title, category FROM sessions WHERE id = :id")
    fun observeSessionTitle(id: String): Flow<SessionTitleRow?>

    @Query("UPDATE sessions SET title = :title, updated_at = :updatedAt WHERE id = :id")
    suspend fun updateSessionTitle(id: String, title: String, updatedAt: Long)

    /**
     * The AUTOMATIC title writer (title generation, Regenerate Title). A null
     * category keeps the icon. [FEAT-261113-06] It never replaces an icon the
     * user picked or a rule set, and marks the one it writes as 'auto'.
     */
    @Query(com.openminis.app.data.CategorySource.AUTO_TITLE_SQL)
    suspend fun updateSessionTitleAndCategory(id: String, title: String, category: String?, updatedAt: Long)

    /**
     * [FEAT-261113-06] The USER's save of title and icon (the edit sheet,
     * `--title` / `--icon`). The icon is written as given, null included -
     * the way back to the default icon. Changing the icon records it as the
     * user's choice; saving the same icon leaves the source alone.
     */
    @Query(com.openminis.app.data.CategorySource.USER_SAVE_TITLE_AND_ICON_SQL)
    suspend fun saveSessionTitleAndIcon(id: String, title: String, category: String?, updatedAt: Long)

    /** [FEAT-261113-06] As [saveSessionTitleAndIcon], the icon alone. */
    @Query(com.openminis.app.data.CategorySource.USER_SAVE_ICON_SQL)
    suspend fun saveSessionIcon(id: String, category: String?, updatedAt: Long)

    /**
     * [FEAT-261113-06] Icon-only re-classification. Returns the number of
     * rows changed: 0 when the icon is the user's or a rule's, or already
     * this one.
     */
    @Query(com.openminis.app.data.CategorySource.AUTO_ICON_SQL)
    suspend fun updateSessionCategoryAuto(id: String, category: String): Int

    /**
     * [FEAT-261113-06] The icons of the latest home-list sessions, newest
     * first, for the edit sheet's "Recent" tier.
     */
    @Query(
        "SELECT category FROM sessions WHERE parent_session_id IS NULL OR parent_session_id = '' " +
            "ORDER BY updated_at DESC LIMIT :limit",
    )
    suspend fun recentSessionCategories(limit: Int): List<String?>

    @Query("UPDATE sessions SET updated_at = :updatedAt WHERE id = :id")
    suspend fun touchSession(id: String, updatedAt: Long)

    @Query("UPDATE sessions SET last_message = :preview, updated_at = :updatedAt WHERE id = :id")
    suspend fun updateLastMessage(id: String, preview: String?, updatedAt: Long)

    @Query("UPDATE sessions SET model_id = :modelId, updated_at = :updatedAt WHERE id = :id")
    suspend fun updateSessionModel(id: String, modelId: String, updatedAt: Long = System.currentTimeMillis())

    @Query("UPDATE sessions SET model_binding = :binding, model_id = :modelId, updated_at = :updatedAt WHERE id = :id")
    suspend fun updateSessionBinding(id: String, binding: String, modelId: String, updatedAt: Long = System.currentTimeMillis())

    /**
     * [T-backup-restore-semantics / B01] Sessions whose binding mentions
     * [needle] (a group id), for rewriting a group a restore merged away.
     */
    @Query("SELECT * FROM sessions WHERE model_binding LIKE '%' || :needle || '%'")
    suspend fun sessionsWithBindingLike(needle: String): List<ChatSessionEntity>

    /** Rewrite a binding WITHOUT touching updated_at, so the list order stays. */
    @Query("UPDATE sessions SET model_binding = :binding WHERE id = :id")
    suspend fun updateSessionBindingOnly(id: String, binding: String)

    @Query("DELETE FROM sessions WHERE id = :id")
    suspend fun deleteSession(id: String)

    /** [T-p1-delegate-task] Children of a parent, for cascade delete. */
    @Query("SELECT id FROM sessions WHERE parent_session_id = :parentId")
    suspend fun childSessionIds(parentId: String): List<String>

    /** [PAR-261118-01] Every chat on this device; 0 is what the first New Chat's tip waits for. */
    @Query("SELECT COUNT(*) FROM sessions")
    suspend fun sessionCount(): Int

    /** Number of sub-agent child sessions; OrphanChildSweeper logs it. */
    @Query("SELECT COUNT(*) FROM sessions WHERE parent_session_id IS NOT NULL")
    suspend fun childSessionCount(): Int

    /**
     * [T-android-zombie-child-sweep] Child sessions whose parent row is gone.
     *
     * A sub agent runs in a hidden child session. If the process is killed
     * mid-run, or a parent is removed by a path that did not cascade, the child
     * stays in the table forever: it is filtered out of every picker, so the
     * user cannot see it, let alone delete it.
     *
     * The NOT EXISTS is the whole judgement — a child with a live parent is
     * never a candidate, including one whose sub agent is running right now.
     * [olderThanMs] additionally spares anything recently touched, so a row
     * being written this instant is out of scope no matter what else is true.
     */
    @Query(
        """
        SELECT id FROM sessions c
        WHERE c.parent_session_id IS NOT NULL
          AND c.parent_session_id != ''
          AND c.updated_at < :olderThanMs
          AND NOT EXISTS (SELECT 1 FROM sessions p WHERE p.id = c.parent_session_id)
        """
    )
    suspend fun orphanChildSessionIds(olderThanMs: Long): List<String>

    /**
     * [T-android-search-visible-only] Session-list search. Raw because the SQL
     * (SessionSearch.VISIBLE_SEARCH_SQL) uses SQLite's JSON functions, which an
     * older device's SQLite may lack — the caller catches that and re-runs
     * SessionSearch.LEGACY_SEARCH_SQL.
     */
    @RawQuery
    suspend fun runSessionSearchQuery(query: SupportSQLiteQuery): List<SessionSearchRow>

    /** [T-android-search-visible-only] A session's older matching messages. */
    @RawQuery
    suspend fun runPartsJsonQuery(query: SupportSQLiteQuery): List<PartsJsonRow>

    // ─── Folders (session groups) ──────────────────────────────────────────
    // [T-android-session-grouping] "Folder" in code, "Group" in the UI.

    /**
     * Ordered `updated_at DESC` to match iOS `listFolders()`. Rows with a blank
     * id are skipped — such a row could not be opened, filed into, or synced,
     * so surfacing it would only produce a dead card.
     */
    @Query("SELECT * FROM folders WHERE id != '' ORDER BY updated_at DESC")
    fun observeFolders(): Flow<List<FolderEntity>>

    @Query("SELECT * FROM folders WHERE id != '' ORDER BY updated_at DESC")
    suspend fun listFolders(): List<FolderEntity>

    @Query("SELECT * FROM folders WHERE id = :id")
    suspend fun getFolder(id: String): FolderEntity?

    /** [FEAT-261104-02] Auto-assign is a record edit: it bumps `updated_at`. */
    @Query("UPDATE folders SET auto_assign = :autoAssign, updated_at = :updatedAt WHERE id = :id")
    suspend fun setFolderAutoAssign(id: String, autoAssign: Boolean, updatedAt: Long)

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insertFolder(folder: FolderEntity)

    /**
     * `description = COALESCE(:description, description)` so passing null LEAVES
     * the stored description alone while an empty string clears it — the
     * caller's two intents stay distinguishable, matching iOS renameFolder.
     */
    @Query(
        """
        UPDATE folders
        SET name = :name,
            description = COALESCE(:description, description),
            updated_at = :updatedAt
        WHERE id = :id
        """,
    )
    suspend fun renameFolder(id: String, name: String, description: String?, updatedAt: Long)

    /** Pin toggles bump `updated_at` too, so the change carries a fresh LWW stamp. */
    @Query("UPDATE folders SET pinned_at = :pinnedAt, updated_at = :updatedAt WHERE id = :id")
    suspend fun setFolderPinned(id: String, pinnedAt: Long?, updatedAt: Long)

    @Query("DELETE FROM folders WHERE id = :id")
    suspend fun deleteFolder(id: String)

    @Query("SELECT id FROM sessions WHERE folder_id = :folderId ORDER BY updated_at DESC")
    suspend fun sessionIdsInFolder(folderId: String): List<String>

    /**
     * [T-autogroup-folder-titles] Titled, non-child member sessions of every
     * group, by group and newest first; FolderOfferFormat.group keeps the
     * newest few per group. iOS uses ROW_NUMBER() OVER (PARTITION BY ...),
     * but window functions need SQLite 3.25 (Android 11+), so the per-group
     * cut happens in Kotlin. Only these four columns are read.
     */
    @Query(
        "SELECT folder_id AS folderId, title, updated_at AS updatedAt, folder_source AS folderSource FROM sessions " +
            "WHERE folder_id IS NOT NULL AND folder_id != '' " +
            "AND title IS NOT NULL AND TRIM(title) != '' " +
            "AND (parent_session_id IS NULL OR parent_session_id = '') " +
            "ORDER BY folder_id, updated_at DESC",
    )
    suspend fun titledFolderMembers(): List<FolderMemberTitle>

    @Query("SELECT COUNT(*) FROM sessions WHERE folder_id = :folderId")
    suspend fun sessionCountInFolder(folderId: String): Int

    /**
     * Move a session in (non-null) or out (null) of a group.
     *
     * Writes ONLY `folder_id` — `updated_at` is deliberately untouched, because
     * an organizational move must not re-sort the session list (which orders by
     * `updated_at DESC`). Filing a months-old chat should not shove it to the
     * top of Today.
     */
    @Query(
        "UPDATE sessions SET folder_id = :folderId, " +
            "folder_source = CASE WHEN :folderId IS NULL THEN NULL ELSE :source END WHERE id = :sessionId",
    )
    suspend fun setSessionFolder(sessionId: String, folderId: String?, source: String?)

    /**
     * Conditional variant for any future automatic-grouping path: the
     * `AND folder_id IS NULL` lives in the STATEMENT rather than a caller-side
     * read-then-write, so a group the user chose by hand can never be
     * overwritten by a machine guess racing it.
     */
    @Query(
        "UPDATE sessions SET folder_id = :folderId, folder_source = :source " +
            "WHERE id = :sessionId AND folder_id IS NULL",
    )
    suspend fun setSessionFolderIfUnfiled(sessionId: String, folderId: String, source: String): Int

    /**
     * [FEAT-261104-02] Take a session out of its group only while it is still
     * the auto-filed member of [folderId], so a "Remove" tapped on a stale row
     * cannot undo a move the user made in the meantime.
     */
    @Query(
        "UPDATE sessions SET folder_id = NULL, folder_source = NULL " +
            "WHERE id = :sessionId AND folder_id = :folderId AND folder_source = 'auto'",
    )
    suspend fun clearAutoFiledFolder(sessionId: String, folderId: String): Int

    /** Clear membership for every session of a group — the dissolve half. */
    @Query("UPDATE sessions SET folder_id = NULL, folder_source = NULL WHERE folder_id = :folderId")
    suspend fun clearFolderForSessions(folderId: String)

    // Messages
    @Query("SELECT * FROM messages WHERE session_id = :sessionId ORDER BY sort_order ASC")
    suspend fun loadMessages(sessionId: String): List<MessageEntity>

    @Query("SELECT * FROM messages WHERE session_id = :sessionId ORDER BY sort_order ASC")
    fun observeMessages(sessionId: String): Flow<List<MessageEntity>>

    /** [T-multi-select-share] When the earliest of these rows was written (the share export header's date). */
    @Query("SELECT MIN(created_at) FROM messages WHERE id IN (:ids)")
    suspend fun earliestCreatedAt(ids: List<String>): Long?

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insertMessage(message: MessageEntity)

    /**
     * [FIX-261105-08] Each message of [sessionId] with the time it last
     * changed (`updated_at`, or `created_at` for rows written before that
     * column existed). Backup restore compares against it so an older package
     * never replaces a newer local row. One query per session, not per message.
     */
    @Query("SELECT id, COALESCE(updated_at, created_at) AS stamp FROM messages WHERE session_id = :sessionId")
    suspend fun messageStamps(sessionId: String): List<MessageStamp>

    /**
     * [T-android-voice-correction] User messages newer than [since] (epoch ms),
     * across every session, for typed-vocabulary mining.
     *
     * Filtering in SQL rather than loading all sessions and discarding in
     * Kotlin (which is what iOS does) keeps an incremental build proportional
     * to what is actually new. [limit] bounds a first run over a long history.
     */
    @Query(
        "SELECT * FROM messages WHERE role = 'user' AND created_at > :since " +
            "ORDER BY created_at ASC LIMIT :limit",
    )
    suspend fun loadUserMessagesSince(since: Long, limit: Int): List<MessageEntity>

    @Query("SELECT COALESCE(MAX(sort_order), -1) + 1 FROM messages WHERE session_id = :sessionId")
    suspend fun nextSortOrder(sessionId: String): Int

    // [FIX-261029-22] The session's last [Current time] stamp: the newest user
    // row that HAS one (a sub agent's report never does).
    @Query(
        "SELECT sent_time FROM messages WHERE session_id = :sessionId AND role = 'user' " +
            "AND sent_time IS NOT NULL ORDER BY sort_order DESC LIMIT 1",
    )
    suspend fun lastSentTime(sessionId: String): String?

    @Query("DELETE FROM messages WHERE session_id = :sessionId")
    suspend fun deleteMessages(sessionId: String)

    @Query("DELETE FROM messages WHERE session_id = :sessionId AND sort_order >= :keepCount")
    suspend fun deleteMessagesAfter(sessionId: String, keepCount: Int)

    @Query("SELECT COUNT(*) FROM messages")
    suspend fun totalMessageCount(): Int

    // [T-ctx-measure-outbound] Conversation order, explicitly. Callers take the
    // LAST row that has something (the calibration seed, the stats sheet's
    // latest context size), and without ORDER BY SQLite returns storage order —
    // which a backup restore or an iCloud-synced row inserted late does not
    // keep in step with the conversation.
    @Query("SELECT token_usage FROM messages WHERE session_id = :sessionId AND token_usage IS NOT NULL ORDER BY sort_order ASC")
    suspend fun tokenUsages(sessionId: String): List<String>

    /**
     * Fetch all token usage records joined with session model_id for aggregation.
     *
     * [T-android-usage-orphan-rows] GH#168 (iOS a192fad0f): LEFT JOIN, not
     * INNER JOIN. The Usage page is built entirely from this query, so any row
     * it drops is silently missing from the user's totals. With an INNER JOIN,
     * a message whose `sessions` row is gone — orphaned by a failed sync or
     * migration, or a partially-deleted session — vanished from the totals even
     * though its `token_usage` is still sitting in the table. Those tokens were
     * really billed, so the page under-reported with nothing to indicate it.
     *
     * LEFT JOIN keeps those rows, which is why [UsageRecord.modelId] is
     * nullable: it comes back NULL for an orphan, and the caller groups those
     * under "Unknown" rather than discarding them.
     *
     * This does NOT recover usage from sessions the user deleted outright —
     * deleting a session removes its message rows too. It only stops
     * orphaned-but-present rows from being thrown away.
     *
     * [T-token-attribution-snapshot] The model now comes from
     * `COALESCE(m.model_id, s.model_id)`, preferring the per-message snapshot
     * written when the turn was persisted.
     *
     * `s.model_id` remains only as the fallback for rows written before that
     * column existed. It is a single MUTABLE column per session, rewritten on
     * every model switch (including silent failover) with no history, and the
     * join carries no time dimension — so on its own it re-attributed a
     * session's entire history to whatever model it currently pointed at.
     * That is why `hasSnapshot` is selected alongside: the UI must show
     * fallback rows as ESTIMATED rather than passing them off as measured.
     */
    @Query("""
        SELECT COALESCE(m.model_id, s.model_id) AS modelId,
               m.model_display_name  AS modelDisplayName,
               m.provider_type       AS providerType,
               (m.model_id IS NOT NULL) AS hasSnapshot,
               m.token_usage AS tokenUsage, m.created_at AS createdAt, m.session_id AS sessionId
        FROM messages m LEFT JOIN sessions s ON m.session_id = s.id
        WHERE m.token_usage IS NOT NULL
    """)
    suspend fun allUsageRecords(): List<UsageRecord>

    /**
     * [T-usage-step1] Rows for the time-ranged Usage report
     * (com.openminis.app.usage.UsageReportBuilder). Same LEFT JOIN as
     * [allUsageRecords] so orphaned rows still count, but the snapshot and the
     * session model come back separately (the builder does the COALESCE and
     * needs the snapshot alone for attribution), along with the instance id,
     * and only rows at or after [sinceMs] are read. Pass 0 for all time.
     */
    @Query("""
        SELECT m.created_at AS createdAt, m.session_id AS sessionId,
               m.model_id AS modelId, s.model_id AS sessionModelId,
               m.model_display_name AS modelDisplayName, m.provider_type AS providerType,
               m.provider_instance_id AS providerInstanceId, m.token_usage AS tokenUsage
        FROM messages m LEFT JOIN sessions s ON m.session_id = s.id
        WHERE m.token_usage IS NOT NULL AND m.created_at >= :sinceMs
    """)
    suspend fun usageRowsSince(sinceMs: Long): List<UsageRowRecord>

    // Last message preview for session list
    @Query("""
        SELECT parts_json FROM messages
        WHERE session_id = :sessionId
        ORDER BY sort_order DESC LIMIT 1
    """)
    suspend fun lastMessageParts(sessionId: String): String?

    /**
     * [T-android-session-paused-badge-hardkill] The last message (role +
     * parts_json) of every session, in one query — used at launch to derive
     * which sessions were left interrupted, so the PAUSED badge survives a hard
     * process death (where the lifecycle-callback push never runs). Picks the row
     * with the max sort_order per session via a correlated subquery, mirroring
     * iOS ChatStore.interruptedSessionIds().
     */
    @Query("""
        SELECT m.session_id AS session_id, m.role AS role, m.parts_json AS parts_json, m.created_at AS created_at
        FROM messages m
        WHERE m.sort_order = (
            SELECT MAX(m2.sort_order) FROM messages m2 WHERE m2.session_id = m.session_id
        )
    """)
    suspend fun lastMessageTailPerSession(): List<SessionTailRow>

    // Session: memory_enabled
    @Query("UPDATE sessions SET memory_enabled = :enabled, updated_at = :updatedAt WHERE id = :id")
    suspend fun updateMemoryEnabled(id: String, enabled: Int, updatedAt: Long = System.currentTimeMillis())

    // Session: thinking_override (T239) — null clears the explicit choice and
    // falls back to the current model/group default; non-null is a
    // ThinkingLevel.name string ("OFF"/"LOW"/"MEDIUM"/"HIGH"/"XHIGH").
    @Query("UPDATE sessions SET thinking_override = :value, updated_at = :updatedAt WHERE id = :id")
    suspend fun updateThinkingOverride(id: String, value: String?, updatedAt: Long = System.currentTimeMillis())

    // Session: pinned_at
    @Query("UPDATE sessions SET pinned_at = :pinnedAt, updated_at = :updatedAt WHERE id = :id")
    suspend fun updatePinnedAt(id: String, pinnedAt: Long?, updatedAt: Long = System.currentTimeMillis())

    // Session: source
    @Query("UPDATE sessions SET source = :source WHERE id = :id")
    suspend fun updateSource(id: String, source: String?)

    // Messages: increment stream_interrupt_count
    @Query("UPDATE messages SET stream_interrupt_count = stream_interrupt_count + 1, updated_at = :updatedAt WHERE id = :id")
    suspend fun incrementStreamInterruptCount(id: String, updatedAt: Long = System.currentTimeMillis())

    // Messages: rewrite a single row's parts_json in place. Mirrors iOS
    // ChatStore.updateMessageParts. Used by rerunFromToolBlock's block-
    // boundary cut: deleteMessagesAfter drops whole rows after the boundary,
    // but the kept assistant row itself needs its parts trimmed to before the
    // target tool_use — that's an UPDATE of an existing row, not a delete.
    @Query("UPDATE messages SET parts_json = :partsJson, updated_at = :updatedAt WHERE id = :id")
    suspend fun updateMessageParts(id: String, partsJson: String, updatedAt: Long = System.currentTimeMillis())

    // [T-error-persist-android] Write/clear the terminal error sticker on a
    // specific message row by id. Used when the persisted DB id is known
    // (clear-on-retry via sourceDbIds).
    @Query("UPDATE messages SET error_info = :errorInfo WHERE id = :messageId")
    suspend fun updateMessageErrorInfo(messageId: String, errorInfo: String?)

    /**
     * [T-error-persist-android] Stamp the error sticker onto the LAST assistant
     * row of a session (max sort_order among role='assistant'). The agent loop
     * persists each turn with a fresh random row id while the in-memory UI
     * bubble keeps its own id, so setInlineError() can't address the row by the
     * in-memory ChatMessage id. Targeting "last assistant row" matches both iOS
     * (which attaches the error to `messages.last(where role==.assistant)`) and
     * the load-side merge that folds consecutive assistant rows keeping the last
     * row's identity. No-op when the session has no assistant row yet (e.g. a
     * first-turn failure before any turn persisted).
     *
     * [T-android-error-persist-current-turn] Used for CLEARS only now. Writing
     * an error through this stamped the PREVIOUS turn's good reply whenever the
     * failing turn had not persisted a row of its own (GH#263); writes go
     * through [com.openminis.app.data.repository.ChatRepository.persistTurnError].
     */
    @Query("""
        UPDATE messages SET error_info = :errorInfo
        WHERE id = (
            SELECT id FROM messages
            WHERE session_id = :sessionId AND role = 'assistant'
            ORDER BY sort_order DESC LIMIT 1
        )
    """)
    suspend fun updateLastAssistantError(sessionId: String, errorInfo: String?)

    /**
     * [T-android-error-persist-current-turn] The session's row at [offset]
     * counting back from the newest (offset 0 = newest). One row per call on
     * purpose: the caller stops at the first assistant row or turn-starting
     * user row, which is almost always within the last two or three rows, so
     * it never pulls a whole transcript (or several large tool_result blobs)
     * through a CursorWindow just to place an error sticker.
     */
    @Query("""
        SELECT id, role, parts_json FROM messages
        WHERE session_id = :sessionId
        ORDER BY sort_order DESC LIMIT 1 OFFSET :offset
    """)
    suspend fun messageHeadNewestFirst(sessionId: String, offset: Int): MessageHeadRow?

    // Pinned sessions first, then by updated_at
    @Query("SELECT * FROM sessions ORDER BY CASE WHEN pinned_at IS NOT NULL THEN 0 ELSE 1 END, pinned_at DESC, updated_at DESC")
    fun observeSessionsSorted(): Flow<List<ChatSessionEntity>>

    // Compact markers — session-scoped archival summaries. "Append-only": rows
    // are never updated, only inserted and (on session delete) cascade-removed.
    // Lookups prefer id-first columns over the legacy sort-order columns.

    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insertCompactMarker(marker: CompactMarkerEntity)

    /**
     * Replace a marker by id. Used by Phase 2.5 self-heal: when the
     * createdAt fallback resolves an anchor for an orphaned marker, we
     * rewrite that marker in place — same id/summary/createdAt, swapped
     * lcmId + version=2 + cleared legacy fields. Mirrors iOS
     * `ChatStore.updateCompactMarker` (used by `rewriteMarkerForHeal`).
     */
    @androidx.room.Update
    suspend fun updateCompactMarker(marker: CompactMarkerEntity)

    @Query("SELECT * FROM compact_markers WHERE session_id = :sessionId ORDER BY created_at DESC LIMIT 1")
    suspend fun latestCompactMarker(sessionId: String): CompactMarkerEntity?

    @Query("SELECT * FROM compact_markers WHERE session_id = :sessionId ORDER BY created_at ASC")
    suspend fun listCompactMarkers(sessionId: String): List<CompactMarkerEntity>

    @Query("DELETE FROM compact_markers WHERE session_id = :sessionId")
    suspend fun deleteCompactMarkers(sessionId: String)

    /** Delete a single compact marker by id (for revert-compact). */
    @Query("DELETE FROM compact_markers WHERE id = :id")
    suspend fun deleteCompactMarker(id: String): Int

    // ─── T188: minis-sessions-cli backing queries ─────────────────────────────

    /**
     * Run a fully-built sessions meta query. The caller (ChatRepository.
     * querySessionsMeta) composes the WHERE/IN/keyword fragments because
     * @Query templates can't express variable-length IN lists or N-keyword
     * ANDs over `parts_json LIKE`. SELECT shape must produce columns matching
     * [SessionMetaRow].
     */
    @RawQuery
    suspend fun runSessionsMetaQuery(query: SupportSQLiteQuery): List<SessionMetaRow>

    /**
     * Same dynamic-SQL pattern as [runSessionsMetaQuery] but for the messages
     * table. Backs `minis-sessions-cli search`. SELECT must produce columns
     * matching [MessageSearchRow].
     */
    @RawQuery
    suspend fun runMessageSearchQuery(query: SupportSQLiteQuery): List<MessageSearchRow>

    /**
     * Paginated message page for `minis-sessions-cli messages --offset --limit`.
     * Sorted by `sort_order ASC` (stable insertion order) with `created_at ASC`
     * as a tie-breaker for messages inserted in the same millisecond.
     */
    @Query("""
        SELECT * FROM messages
        WHERE session_id = :sessionId
        ORDER BY sort_order ASC, created_at ASC
        LIMIT :limit OFFSET :offset
    """)
    suspend fun loadMessagesPage(sessionId: String, offset: Int, limit: Int): List<MessageEntity>

    /**
     * [T-android-sessions-cli-messages-daterange] GH#200 (iOS 8f3189a73).
     * Date-filtered variant of [loadMessagesPage]. `--start` / `--end` were
     * documented in the CLI help and honoured by `list` / `search`, but
     * `messages` parsed neither and silently returned the whole session.
     *
     * Both bounds are inclusive and independently optional — a NULL bound means
     * "unbounded on that side", which keeps one query serving all four
     * combinations instead of four hand-written ones.
     */
    @Query("""
        SELECT * FROM messages
        WHERE session_id = :sessionId
          AND (:startMs IS NULL OR created_at >= :startMs)
          AND (:endMs IS NULL OR created_at <= :endMs)
        ORDER BY sort_order ASC, created_at ASC
        LIMIT :limit OFFSET :offset
    """)
    suspend fun loadMessagesPageInRange(
        sessionId: String,
        offset: Int,
        limit: Int,
        startMs: Long?,
        endMs: Long?,
    ): List<MessageEntity>

    /** Used by `minis-sessions-cli messages` to surface the total count
     *  alongside the paginated slice so callers can compute `hasMore`. */
    @Query("SELECT COUNT(*) FROM messages WHERE session_id = :sessionId")
    suspend fun messageCountForSession(sessionId: String): Int

    /**
     * [T-android-sessions-cli-messages-daterange] Count under the SAME range as
     * [loadMessagesPageInRange]. Using the unfiltered count alongside a
     * filtered page would make `total` describe the whole session while the
     * slice covers only the filtered subset, so `hasMore` would lie — the
     * specific trap called out in iOS 8f3189a73.
     */
    @Query("""
        SELECT COUNT(*) FROM messages
        WHERE session_id = :sessionId
          AND (:startMs IS NULL OR created_at >= :startMs)
          AND (:endMs IS NULL OR created_at <= :endMs)
    """)
    suspend fun messageCountForSessionInRange(
        sessionId: String,
        startMs: Long?,
        endMs: Long?,
    ): Int
}

/** [T-android-search-visible-only] A search hit: the session, and its newest matching message. */
data class SessionSearchRow(
    @androidx.room.Embedded val session: ChatSessionEntity,
    @ColumnInfo(name = "hit_parts_json") val hitPartsJson: String?,
)

/** [T-android-search-visible-only] One message's parts, for the look-further-back pass. */
data class PartsJsonRow(
    @ColumnInfo(name = "parts_json") val partsJson: String,
)

/** [T-autogroup-folder-titles] One row of [ChatDao.titledFolderMembers]. */
data class FolderMemberTitle(
    val folderId: String,
    val title: String,
    val updatedAt: Long,
    /** [FEAT-261104-02] `"auto"`, `"manual"` or NULL (= manual). */
    val folderSource: String? = null,
)

/** [FIX-261105-08] A message id and its last-change time in epoch ms, see [ChatDao.messageStamps]. */
data class MessageStamp(
    val id: String,
    val stamp: Long,
)
