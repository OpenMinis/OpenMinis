package com.openminis.app.ui.chat.summary

import android.content.Context

/**
 * [T-message-summary] Where the reader stopped in the summary inbox.
 *
 * The inbox opens at the message that was last at the bottom of the viewport,
 * not at the newest one: delivered reports are read in order, and jumping to
 * the newest hides everything that arrived while the user was elsewhere.
 *
 * Stored as the message id (stable across restores, which rewrite sort
 * orders). A missing id — cleared inbox, restored backup, an older anchor —
 * falls back to the newest message.
 */
internal class SummaryReadAnchor(context: Context) {
    private val prefs = context.applicationContext
        .getSharedPreferences("message_summary_read", Context.MODE_PRIVATE)

    fun load(): String? = prefs.getString(KEY_ANCHOR_ID, null)

    fun save(messageId: String) {
        prefs.edit().putString(KEY_ANCHOR_ID, messageId).apply()
    }

    fun clear() {
        prefs.edit().remove(KEY_ANCHOR_ID).apply()
    }

    companion object {
        private const val KEY_ANCHOR_ID = "anchor_id"

        /**
         * The item to scroll to on open: the saved message when it still
         * exists, otherwise the newest one. -1 for an empty inbox.
         */
        internal fun targetIndex(ids: List<String>, savedId: String?): Int {
            if (ids.isEmpty()) return -1
            val saved = savedId?.let(ids::indexOf) ?: -1
            return if (saved >= 0) saved else ids.lastIndex
        }
    }
}
