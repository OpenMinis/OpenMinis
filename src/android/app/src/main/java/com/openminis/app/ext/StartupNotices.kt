package com.openminis.app.ext

import androidx.compose.runtime.Composable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * [FEAT-261115-03] Something to show the user once the app is ready, before
 * anything else asks for attention.
 *
 * Whether it was already shown is the notice's own business: register it only
 * when it should appear, and record "shown" inside [Content] or [onDismissed].
 * The app stores nothing about notices.
 */
interface StartupNotice {
    /** Stable id; registering the same id again replaces the earlier notice. */
    val id: String

    /** Draws the notice (a dialog, typically). Call [onDone] when the user is finished with it. */
    @Composable
    fun Content(onDone: () -> Unit)

    /** Called once after [Content] reported done and the notice left the queue. */
    fun onDismissed() = Unit
}

/**
 * [FEAT-261115-03] The notices waiting to be shown, in registration order.
 * Empty in this repository; while it is empty nothing is drawn.
 */
object StartupNotices {
    private val _pending = MutableStateFlow<List<StartupNotice>>(emptyList())
    val pending: StateFlow<List<StartupNotice>> = _pending.asStateFlow()

    fun register(notice: StartupNotice) {
        _pending.update { list -> list.filterNot { it.id == notice.id } + notice }
    }

    /** The notice was shown and closed: drop it and let the next one appear. */
    fun complete(id: String) {
        var done: StartupNotice? = null
        _pending.update { list ->
            done = list.firstOrNull { it.id == id }
            list.filterNot { it.id == id }
        }
        try {
            done?.onDismissed()
        } catch (_: Throwable) {
            // A notice's own failure must not take the app down.
        }
    }

    internal fun clearForTest() {
        _pending.value = emptyList()
    }
}
