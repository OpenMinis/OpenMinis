package com.openminis.app.ui.navigation

import androidx.compose.material3.adaptive.ExperimentalMaterial3AdaptiveApi
import androidx.compose.material3.adaptive.layout.ListDetailPaneScaffoldDefaults
import androidx.compose.material3.adaptive.layout.ListDetailPaneScaffoldRole
import androidx.compose.material3.adaptive.layout.MutableThreePaneScaffoldState
import androidx.compose.material3.adaptive.layout.ThreePaneScaffoldDestinationItem
import androidx.compose.material3.adaptive.layout.calculateThreePaneScaffoldValue
import androidx.compose.material3.adaptive.navigation.ThreePaneScaffoldNavigator
import androidx.compose.runtime.withFrameNanos
import com.openminis.app.logging.AppLogger

/**
 * [FIX-261104-22] On a phone, opening a chat from the list slides the list out
 * and the chat in (the scaffold's single-pane ExitToLeft / EnterFromRight).
 * The chat's first composition and measure ran in the slide's first frame:
 * 56-68 ms on a Pixel 6 right after an install (code not yet compiled), with
 * the next frame another 55-77 ms late. The spring kept its clock through
 * that, so the slide jumped from the list to nearly done, and a cold chat's
 * first message fill (another ~50 ms frame) could land in the middle and
 * leave the screen stuck on half list, half chat.
 *
 * The owner chose to hold the slide instead (INV-261104-06 A2 option a): the
 * scaffold is SEEKED to the chat at fraction 0, so the chat composes, lays out
 * and draws off screen while the list stays where it is; once its first frame
 * is done (and, for a chat that has not loaded yet, its first messages, up to
 * [MESSAGE_WAIT_CAP_MS] after the tap) the ordinary navigateTo plays the same
 * spring from the start, with the heavy frames already behind it.
 */
internal object ChatOpenHold {
    /** The longest a tap waits for a cold chat's first messages before the slide starts. */
    const val MESSAGE_WAIT_CAP_MS = 150L

    /** What is left of the message wait [elapsedMs] after the tap; 0 = start now. */
    fun messageWaitMs(elapsedMs: Long, capMs: Long = MESSAGE_WAIT_CAP_MS): Long =
        (capMs - elapsedMs).coerceAtLeast(0L)

    /**
     * Seek [navigator] to [sessionId]'s chat at fraction 0 and return once it
     * is ready to slide. [awaitLoaded] waits up to its timeout for the chat's
     * messages and answers whether they are in (null: no ViewModel to ask). Returns false when the state
     * cannot be seeked, so the caller simply navigates as before.
     */
    @OptIn(ExperimentalMaterial3AdaptiveApi::class)
    suspend fun prepare(
        navigator: ThreePaneScaffoldNavigator<String>,
        maxHorizontalPartitions: Int,
        sessionId: String,
        awaitLoaded: suspend (timeoutMs: Long) -> Boolean?,
    ): Boolean {
        // Dev builds only: `adb shell setprop debug.minis.openhold off` slides at
        // once as before, so one APK measures both (release reads "").
        if (com.openminis.app.diagnostics.StreamJitterProbe.experiment("openhold") == "off") return false
        val state = navigator.scaffoldState as? MutableThreePaneScaffoldState ?: return false
        val tapMs = System.currentTimeMillis()
        // The value navigateTo will animate to: the history it will hold.
        val target = calculateThreePaneScaffoldValue(
            maxHorizontalPartitions,
            ListDetailPaneScaffoldDefaults.adaptStrategies(),
            listOf(
                ThreePaneScaffoldDestinationItem(ListDetailPaneScaffoldRole.List, null),
                ThreePaneScaffoldDestinationItem(ListDetailPaneScaffoldRole.Detail, sessionId),
            ),
        )
        try {
            state.seekTo(0f, target)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            AppLogger.warning("ChatOpenHold", "[ChatOpenHold] seek failed, sliding at once: ${e.message}")
            return false
        }
        // Frame 1 composes and draws the chat at its start offset; frame 2
        // comes after the effects that composition launched.
        withFrameNanos { }
        withFrameNanos { }
        val composedMs = System.currentTimeMillis() - tapMs
        val wait = messageWaitMs(composedMs)
        val loaded = if (wait > 0) awaitLoaded(wait) else null
        // The fill composes in the next frame; let it draw before the slide.
        if (loaded == true) withFrameNanos { }
        AppLogger.info(
            "ChatOpenHold",
            "[ChatOpenHold] session=${sessionId.take(8)} composedMs=$composedMs " +
                "loaded=$loaded holdMs=${System.currentTimeMillis() - tapMs}",
        )
        return true
    }
}
