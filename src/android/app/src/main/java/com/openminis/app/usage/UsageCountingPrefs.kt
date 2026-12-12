package com.openminis.app.usage

import android.content.Context

/**
 * [FEAT-261031-03, GH #449] The Usage page's two counting choices, per device:
 * where the current period starts ("Start a new period") and whether usage
 * of deleted providers is left out.
 *
 * Usage is computed from the messages table every time the page opens (there
 * is no usage table to clear), so neither choice deletes anything: both only
 * narrow what the report counts, and turning them off brings every row back.
 */
class UsageCountingPrefs(context: Context) {

    private val prefs = context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    /** Start of the current period, or null to count everything. */
    var countFromMs: Long?
        get() = prefs.getLong(KEY_COUNT_FROM, 0L).takeIf { it > 0L }
        set(value) {
            prefs.edit().apply {
                if (value == null || value <= 0L) remove(KEY_COUNT_FROM) else putLong(KEY_COUNT_FROM, value)
            }.apply()
        }

    var hideRemovedInstances: Boolean
        get() = prefs.getBoolean(KEY_HIDE_REMOVED, false)
        set(value) = prefs.edit().putBoolean(KEY_HIDE_REMOVED, value).apply()

    private companion object {
        const val FILE = "usage_counting"
        const val KEY_COUNT_FROM = "count_from_ms"
        const val KEY_HIDE_REMOVED = "hide_removed_instances"
    }
}
