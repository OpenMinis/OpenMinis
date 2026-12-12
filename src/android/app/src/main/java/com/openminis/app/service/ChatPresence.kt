package com.openminis.app.service

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * [FIX-261030-51] Which chat a `chat/{id}` back-stack entry actually shows, so
 * T166 presence ([SessionActivityTracker.setPresent]) follows the screen
 * instead of the NavHost route.
 *
 * Since the tablet split (T-android-tablet-split) SESSION_LIST and CHAT both
 * render ChatSplitScaffold, and Back from a chat only pops the scaffold's pane
 * navigator: a user who opened a chat from a notification (the user_ask
 * question, the completion notice, a deep link) and pressed Back is looking at
 * the list while the route is still `chat/{id}`. MainActivity kept that chat
 * present, so the foreground service and its ongoing notification ("Task
 * completed", or "In session" after a process restart) stayed up for as long
 * as the activity lived, with nothing running and nothing to answer.
 * T-android-share-routing hit the same split and already reads the pane.
 *
 * The scaffold of a CHAT entry reports what its detail pane shows; MainActivity
 * combines that with the route through [presentSession].
 */
object ChatPresence {

    /** Route session id of each composed CHAT entry -> the chat it shows (null = the list). */
    private val _visible = MutableStateFlow<Map<String, String?>>(emptyMap())
    val visible: StateFlow<Map<String, String?>> = _visible.asStateFlow()

    fun report(routeSessionId: String, visibleSessionId: String?) {
        _visible.update { it + (routeSessionId to visibleSessionId) }
    }

    fun clear(routeSessionId: String) {
        _visible.update { it - routeSessionId }
    }

    /**
     * The chat the activity should hold presence for: none off the CHAT route;
     * on it, the chat the scaffold shows - the list shows none, and a chat
     * switched to inside the pane takes over. Before the scaffold has
     * reported, it is opening on the route's own chat.
     */
    fun presentSession(routeSessionId: String?, visible: Map<String, String?>): String? {
        if (routeSessionId == null) return null
        return if (routeSessionId in visible) visible[routeSessionId] else routeSessionId
    }

    /**
     * [FIX-261114-43] Whether the activity may register presence for the chat
     * it now shows.
     *
     * Field crash (OpenMinis#575, 1.16-beta.5): 370 ms after the window was
     * stopped, presence was set for a `__new__<uuid>` draft id and cleared
     * 10 ms later. That id is the ROUTE's: the entry was opened as a draft and
     * was showing the list, and when the activity's composition was torn down
     * the scaffold's [clear] made [presentSession] fall back to the route id.
     * Nobody was looking at that chat.
     *
     * So a window the user cannot see does not acquire presence. It still
     * hands presence over ([handover]: presence was held for the chat shown
     * until now), because Home with a chat open must keep the process
     * protected even when the chat's id changes behind it (a draft's first
     * message creating its row). A registration withheld here is made when
     * the window starts again.
     */
    fun mayRegister(windowStopped: Boolean, handover: Boolean): Boolean = !windowStopped || handover

    internal fun resetForTest() {
        _visible.value = emptyMap()
    }
}
