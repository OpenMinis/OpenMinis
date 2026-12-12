package com.openminis.app.ui.chat

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * [PAR-261111-03] Single flight for turning a draft chat into a stored session
 * (port of iOS ensureSessionReturningId's single flight, e73f76264,
 * INV-261108-02).
 *
 * The draft's "is there a session yet?" check and the assignment of the new id
 * are separated by a DB write that suspends. Two callers in that window (a
 * send and the /memory toggle, a send and a queued turn) each created a row:
 * the chat kept the last one and the other stayed in the list as an empty
 * "New Chat". [promote] runs [create] at most once per draft; a caller that
 * arrives while it runs waits and gets the same id.
 */
class DraftPromotion {
    private val mutex = Mutex()

    /**
     * [current]: the stored id, or "" for a draft. [create] makes the row and
     * must leave [current] returning its id. [onJoin] is told when a caller
     * found the id another caller had just made.
     */
    suspend fun promote(current: () -> String, onJoin: (String) -> Unit = {}, create: suspend () -> String): String {
        current().takeIf { it.isNotEmpty() }?.let { return it }
        return mutex.withLock {
            val made = current()
            if (made.isNotEmpty()) {
                onJoin(made)
                made
            } else {
                create()
            }
        }
    }
}
