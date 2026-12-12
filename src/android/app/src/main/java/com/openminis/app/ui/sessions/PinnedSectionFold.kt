package com.openminis.app.ui.sessions

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/**
 * [FEAT-261115-17] Whether the home list's Pinned section is folded.
 *
 * Process memory only, on purpose: it is not written to preferences, the
 * database or saved instance state, so every app start shows Pinned open.
 * It lives outside the screen so leaving the list for a chat, a list refresh,
 * a rotation or a window resize keeps it. (The Recent section's fold next to
 * it is a saved preference; this one must not be.)
 */
internal object PinnedSectionFold {
    var collapsed by mutableStateOf(false)
        private set

    fun toggle() {
        collapsed = !collapsed
    }

    /**
     * Whether the Pinned rows are hidden right now. Only in the plain list:
     * search and selection show every matching row, as they drop the Recent
     * section altogether, and the fold comes back when they end.
     */
    fun hides(listMode: Boolean): Boolean = collapsed && listMode

    /** The Pinned group as drawn: its header alone while folded. */
    fun <P, T> drawn(groups: List<Pair<P, List<T>>>, listMode: Boolean): List<Pair<P, List<T>>> =
        if (hides(listMode)) groups.map { it.first to emptyList() } else groups

    /** What a new process starts with. */
    internal fun resetForTest() {
        collapsed = false
    }
}
