package com.openminis.app.debug

import com.openminis.app.BuildConfig
import com.openminis.app.service.SessionUnreadStore
import org.json.JSONArray
import org.json.JSONObject

/**
 * [PAR-261028-09] `debug.unread`: drive the home list's Unread section on a
 * device without waiting for real replies or 30 minutes - mark chats unread /
 * read, shorten how long a read row is kept, and run the foreground check as
 * a return from the background would. DEV_TOOLS builds only.
 */
internal object UnreadDebugMethods {

    fun unread(params: JSONObject): JSONObject {
        if (!BuildConfig.DEV_TOOLS) throw RPCException(-32601, "debug.unread is only available in debug builds")
        if (params.has("retentionSeconds")) {
            val seconds = params.optDouble("retentionSeconds", 0.0)
            SessionUnreadStore.debugSetRetentionSeconds(seconds.takeIf { it > 0 })
        }
        ids(params, "markUnread").forEach { SessionUnreadStore.markUnread(it) }
        ids(params, "markRead").forEach { SessionUnreadStore.markRead(it) }
        ids(params, "markActive").forEach { SessionUnreadStore.markActive(it) }
        if (params.optBoolean("foreground", false)) SessionUnreadStore.debugReturnToForeground()
        val s = SessionUnreadStore.state.value
        return JSONObject().apply {
            put("unread", JSONObject(s.unread as Map<*, *>))
            put("readAt", JSONObject(s.readAt as Map<*, *>))
            // [FEAT-261107-09] Recent mode state.
            put("mode", if (com.openminis.app.ui.sessions.HomeSection.RECENT) "recent" else "unread")
            put("activeAt", JSONObject(s.activeAt as Map<*, *>))
            put("running", JSONArray(s.running.sorted()))
            put("retentionSeconds", SessionUnreadStore.debugRetentionMs / 1000.0)
            put("now", System.currentTimeMillis())
        }
    }

    private fun ids(params: JSONObject, key: String): List<String> {
        val a: JSONArray = params.optJSONArray(key) ?: return emptyList()
        return (0 until a.length()).map { a.getString(it) }
    }
}
