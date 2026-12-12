package com.openminis.app.ext

import androidx.compose.runtime.Composable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/**
 * [FEAT-261115-11] A non-blocking message shown at the top of the chat
 * screen, under the title bar and above the conversation. The rest of the
 * screen stays usable while it is up; nothing waits for it.
 *
 * Like [StartupNotice], whether it was already seen is the banner's own
 * business: register it only when it should appear and record what the user
 * chose inside [Content]. The app stores nothing about banners.
 */
interface TopBanner {
    /** Stable id; registering the same id again replaces the earlier banner. */
    val id: String

    /**
     * Draws the banner. Call [onDone] to take it away for good (it leaves the
     * registry); a banner that only hides for now keeps its own state instead.
     */
    @Composable
    fun Content(onDone: () -> Unit)
}

/**
 * [FEAT-261115-11] The banners waiting at the top of the chat screen, in
 * registration order; one is shown at a time. Empty in this repository, and
 * while it is empty the host takes no space at all.
 */
object TopBanners {
    private val _pending = MutableStateFlow<List<TopBanner>>(emptyList())
    val pending: StateFlow<List<TopBanner>> = _pending.asStateFlow()

    fun register(banner: TopBanner) {
        _pending.update { list -> list.filterNot { it.id == banner.id } + banner }
    }

    fun remove(id: String) {
        _pending.update { list -> list.filterNot { it.id == id } }
    }

    internal fun clearForTest() {
        _pending.value = emptyList()
    }
}
