package com.openminis.app.data.session

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update

/**
 * [FIX-261127-03] The sessions deleted in this process, for screens that may
 * be showing one of them (the two-pane detail column).
 *
 * A state, not an event stream: the chat/list pair is not composed while a
 * pushed screen covers it (a delete from Settings > Storage, the debug RPC),
 * and an event fired then would be lost. Reading the set when the pair comes
 * back still finds the deletion. Session ids are UUIDs and never reused, so a
 * process-long set is safe; it is bounded so it cannot grow without limit.
 */
object SessionDeletionEvents {
    const val MAX_REMEMBERED = 512

    /** A delete the user did not ask for: the chat screen tidying away an
     *  empty chat as it closes. It is not announced - the user is already
     *  leaving that chat, and a pane rebuilt in place (resize) must not be
     *  sent elsewhere for it. */
    const val REASON_EMPTY_ON_EXIT = "empty-on-exit"

    private val _deleted = MutableStateFlow<Set<String>>(emptySet())
    val deleted: StateFlow<Set<String>> = _deleted

    fun announces(reason: String): Boolean = reason != REASON_EMPTY_ON_EXIT

    fun markDeleted(ids: Collection<String>) {
        if (ids.isEmpty()) return
        _deleted.update { merge(it, ids) }
    }

    /** Keeps the newest [MAX_REMEMBERED] ids (insertion order, newest last). */
    internal fun merge(current: Set<String>, added: Collection<String>): Set<String> {
        val out = LinkedHashSet<String>(current)
        for (id in added) { out.remove(id); out.add(id) }
        while (out.size > MAX_REMEMBERED) out.remove(out.first())
        return out
    }
}
