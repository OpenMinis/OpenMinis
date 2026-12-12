package com.openminis.app.widget

import android.content.Context
import com.openminis.app.logging.AppLogger

/**
 * [FEAT-WIDGET-V1-ANDROID] The rows the "Chats" widget shows, read from the
 * app's own database in this process.
 *
 * A failed read keeps the rows of the last good one: the widget goes on
 * showing what it had, and only says how old that is. It never shows an
 * error in place of the list.
 */
object WidgetRecentStore {
    /** Shared widget spec, section 4: `recent` holds at most 20 rows. */
    const val LIMIT = 20

    private const val TAG = "WidgetRecent"

    class Snapshot(
        val rows: List<WidgetChatsData.Row>,
        /** Wall-clock time of the last successful read, null if there was none. */
        val loadedAt: Long?,
        /** True when the newest read failed and [rows] are older than that. */
        val stale: Boolean,
    )

    private val EMPTY = Snapshot(emptyList(), null, stale = false)

    /** One snapshot per widget: each has its own content type and scope. */
    private val snapshots = HashMap<Int, Snapshot>()

    /** What [appWidgetId] last read. */
    @Synchronized
    fun snapshot(appWidgetId: Int): Snapshot = snapshots[appWidgetId] ?: EMPTY

    /** Read the rows of one widget, by its own configuration. */
    fun reload(context: Context, appWidgetId: Int): Snapshot = reload(appWidgetId, {
        WidgetChatsData.load(context, WidgetPrefs.chatsConfig(context, appWidgetId))
    })

    /** [load] is injected so the keep-the-last-rows rule is tested without a database. */
    @Synchronized
    fun reload(
        appWidgetId: Int,
        load: () -> List<WidgetChatsData.Row>,
        now: Long = System.currentTimeMillis(),
    ): Snapshot {
        val previous = snapshot(appWidgetId)
        val next = try {
            Snapshot(load(), now, stale = false)
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "could not read sessions: ${t.javaClass.simpleName}")
            Snapshot(previous.rows, previous.loadedAt, stale = true)
        }
        snapshots[appWidgetId] = next
        return next
    }

    @Synchronized
    fun forget(appWidgetIds: IntArray) {
        appWidgetIds.forEach { snapshots.remove(it) }
    }

    @Synchronized
    internal fun resetForTest() {
        snapshots.clear()
    }
}
