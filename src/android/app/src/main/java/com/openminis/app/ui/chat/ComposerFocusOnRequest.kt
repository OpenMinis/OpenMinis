package com.openminis.app.ui.chat

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalWindowInfo
import com.openminis.app.logging.AppLogger
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/**
 * [FEAT-261112-07] Focuses the composer when a preview asked for it (it put
 * its file into the composer, see [AddToChatInput]). The preview is its own
 * window (a sheet, a dialog) and is still closing when the request arrives:
 * a focus request made before the chat's window has focus again raises no
 * keyboard, so this waits for the window first.
 */
@Composable
internal fun ComposerFocusOnRequest(viewModel: ChatViewModel, focusRequester: FocusRequester) {
    val requested by viewModel.composerFocusRequested.collectAsState()
    val windowInfo = LocalWindowInfo.current
    val keyboard = LocalSoftwareKeyboardController.current
    LaunchedEffect(requested) {
        if (!requested) return@LaunchedEffect
        withTimeoutOrNull(3_000) { snapshotFlow { windowInfo.isWindowFocused }.first { it } }
        delay(150)
        viewModel.ackComposerFocus()
        try {
            focusRequester.requestFocus()
            keyboard?.show()
        } catch (e: IllegalStateException) {
            AppLogger.debug("AddToChatInput", "composer focus skipped: ${e.message}")
        }
    }
}
