package com.openminis.app.ui.sessions

import com.openminis.app.service.SessionUnreadStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * [FIX-261125-RECENTORDER] While a chat is open beside the list (two-pane:
 * tablet, unfolded foldable, wide window), its row in the Recent section
 * stays where it was when it was opened, and the section re-sorts when the
 * chat is left.
 *
 * Opening an unread chat marks it read (SessionUnreadStore.markRead), which
 * takes it out of the unread run of the section and stamps its activity
 * time, so the row the user just tapped slid down - or behind "Show N More"
 * when as many unread rows were left as the section shows. Every run start,
 * run end and message while it stayed open moved it again. On a phone the
 * chat covers the list and nobody sees it; side by side the user watches
 * the row run away.
 *
 * The hold is a view overlay on the store snapshot the section is built
 * from: for the open chat, the four Recent inputs (unread, read, activity
 * time, running / waiting) keep the values of the snapshot ON SCREEN when it
 * was opened - captured from what the list shows, never from the store, so
 * a markRead that already landed cannot leak in. A chat that was not in the
 * section stays out; one that was keeps its run and place, and the header's
 * unread count with it. Every other chat updates as usual. The shared
 * partition rules (UnreadPartition.partitionRecent, the shared spec cases)
 * are untouched. The row's own dot and spinner read the store and change at
 * once, as before.
 *
 * There is no time limit: the hold lasts while the chat is open, and ends
 * when another chat is opened (that one is captured instead), the detail is
 * closed, the window narrows to one pane, or the chat is deleted.
 *
 * Explicit changes are the user's own (as on the Mac, 3248965f3): Mark All
 * as Read, its Undo, and the row menu's Mark as Read / Mark as Unread on the
 * open chat take the hold again from the store as it now is
 * ([requestRecapture]), so the row and the header count follow at once - a
 * Mark All tapped while the held row was the only one still counted unread
 * brings the count to 0 instead of leaving it at 1 with nothing happening.
 */
internal object RecentHold {

    /** The open chat's Recent inputs as the list showed them when it was opened; null = absent. */
    data class Frozen(
        val id: String,
        val unread: Long?,
        val readAt: Long?,
        val activeAt: Long?,
        val running: Boolean,
        val scheduledWaiting: Boolean,
    )

    /**
     * The chat to hold: the one the detail pane shows, only in two-pane
     * mode (the scaffold passes no selection in one pane), never a draft
     * (`__new__…`, not a stored chat), and only while it still exists.
     */
    fun holdableId(selectedSessionId: String?, existingIds: Set<String>): String? =
        selectedSessionId
            ?.takeIf { it.isNotBlank() && !it.startsWith(DRAFT_PREFIX) && it in existingIds }

    /** [id]'s inputs in [shown], the snapshot behind the section on screen. */
    fun capture(id: String, shown: SessionUnreadStore.Snapshot): Frozen = Frozen(
        id = id,
        unread = shown.unread[id],
        readAt = shown.readAt[id],
        activeAt = shown.activeAt[id],
        running = id in shown.running,
        scheduledWaiting = id in shown.scheduledWaiting,
    )

    /** [live] with the held chat's inputs replaced by [frozen]'s; [live] itself when nothing is held. */
    fun overlay(live: SessionUnreadStore.Snapshot, frozen: Frozen?): SessionUnreadStore.Snapshot {
        if (frozen == null) return live
        val id = frozen.id
        fun <V> Map<String, V>.pin(v: V?): Map<String, V> =
            if (v == null) (if (id in this) this - id else this) else if (this[id] == v) this else this + (id to v)
        fun Set<String>.pin(member: Boolean): Set<String> =
            if (member) (if (id in this) this else this + id) else (if (id in this) this - id else this)
        val out = live.copy(
            unread = live.unread.pin(frozen.unread),
            readAt = live.readAt.pin(frozen.readAt),
            activeAt = live.activeAt.pin(frozen.activeAt),
            running = live.running.pin(frozen.running),
            scheduledWaiting = live.scheduledWaiting.pin(frozen.scheduledWaiting),
        )
        return if (out == live) live else out
    }

    /**
     * The hold for the next composition: kept while [holdId] is the chat
     * already held, captured afresh from [shown] when it changes (A -> B:
     * A is released and B frozen as the list showed it), dropped when
     * there is nothing to hold.
     */
    fun next(current: Frozen?, holdId: String?, shown: SessionUnreadStore.Snapshot): Frozen? = when {
        holdId == null -> null
        current?.id == holdId -> current
        else -> capture(holdId, shown)
    }

    /**
     * An explicit change asking for the hold to be taken again: [id] null
     * for every chat (Mark All as Read / Undo), else that chat only. [seq]
     * grows with each request, so the list applies each one once.
     */
    data class Recapture(val seq: Int = 0, val id: String? = null)

    private val _recaptures = MutableStateFlow(Recapture())
    val recaptures: StateFlow<Recapture> = _recaptures.asStateFlow()

    /** Called right after the store change of an explicit user action. */
    fun requestRecapture(id: String?) {
        _recaptures.update { Recapture(it.seq + 1, id) }
    }

    /** The hold and the last recapture request it has seen. */
    data class State(val frozen: Frozen? = null, val seenSeq: Int = 0)

    /**
     * One step of the list's hold: nothing to hold -> none; a chat newly
     * opened (or opened again) -> captured from [shown], what the list
     * shows, so the read that opening it fires cannot leak in; an explicit
     * change aimed at the held chat (or at every chat) not seen yet ->
     * captured again from [live], the store now; anything else -> kept.
     * Requests for other chats are marked seen without moving the hold.
     */
    fun step(
        state: State,
        holdId: String?,
        request: Recapture,
        shown: SessionUnreadStore.Snapshot,
        live: SessionUnreadStore.Snapshot,
    ): State = when {
        holdId == null -> State(null, request.seq)
        state.frozen?.id != holdId -> State(capture(holdId, shown), request.seq)
        request.seq > state.seenSeq && (request.id == null || request.id == holdId) ->
            State(capture(holdId, live), request.seq)
        request.seq != state.seenSeq -> state.copy(seenSeq = request.seq)
        else -> state
    }

    private const val DRAFT_PREFIX = "__new__"
}
