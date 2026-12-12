package com.openminis.app.deeplink

/**
 * [FIX-261126-03] Whether a chat a link names can be opened. Pure, so the
 * rule is tested without the activity.
 */
object SessionLinkGuard {
    /** A draft chat (`__new__<uuid>`) has no row until its first message. */
    fun isDraftId(sessionId: String): Boolean = sessionId.startsWith("__new__")

    /**
     * True when [sessionId] names no stored chat. A draft id is never
     * missing, and a lookup that throws (storage not ready) does not turn a
     * working link into a dead one: the chat is opened as before.
     */
    suspend fun isMissing(sessionId: String, find: suspend (String) -> Any?): Boolean {
        if (isDraftId(sessionId)) return false
        return try {
            find(sessionId) == null
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (_: Exception) {
            false
        }
    }
}
