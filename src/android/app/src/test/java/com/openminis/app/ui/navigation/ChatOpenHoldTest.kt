package com.openminis.app.ui.navigation

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261104-22] Opening a chat from the list on a phone holds the slide
 * until the chat has composed and drawn off screen (and a cold chat's first
 * messages are in, up to 150 ms after the tap), so the heavy frames no longer
 * land inside the slide and stop it half way.
 */
class ChatOpenHoldTest {

    @Test fun `the message wait is what is left of 150 ms after the tap, never negative`() {
        assertEquals(150L, ChatOpenHold.messageWaitMs(0))
        assertEquals(90L, ChatOpenHold.messageWaitMs(60))
        assertEquals(0L, ChatOpenHold.messageWaitMs(150))
        // A slow first frame already used the budget: slide at once.
        assertEquals(0L, ChatOpenHold.messageWaitMs(400))
        assertEquals(150L, ChatOpenHold.MESSAGE_WAIT_CAP_MS)
    }

    private val hold = ProductionSources.read("ui/navigation/ChatOpenHold.kt")
    private val scaffold = ProductionSources.read("ui/navigation/ChatSplitScaffold.kt")

    @Test fun `the chat is seeked in at fraction 0, drawn, and only then navigated to`() {
        val seek = hold.indexOf("state.seekTo(0f, target)")
        val frames = hold.indexOf("withFrameNanos { }", seek)
        assertTrue("seek to the chat at fraction 0", seek >= 0)
        assertTrue("then wait for its frames", frames > seek)
        // The target is the history navigateTo will hold, so its animateTo
        // continues the same transition from 0 instead of starting another.
        assertTrue(hold.contains("ThreePaneScaffoldDestinationItem(ListDetailPaneScaffoldRole.Detail, sessionId)"))
        // A cancelled tap must not fall through to a navigation.
        assertTrue(hold.contains("catch (e: kotlinx.coroutines.CancellationException)"))
    }

    @Test fun `only a single-pane list tap holds, and the detail pane shows the chat being prepared`() {
        val tap = scaffold.substringAfter("openJob = scope.launch {").substringBefore("navigator.navigateTo(ListDetailPaneScaffoldRole.Detail, sessionId)")
        assertTrue("two panes have no slide to hold", tap.contains("if (!twoPane) {"))
        assertTrue(tap.contains("ChatOpenHold.prepare("))
        assertTrue("a cold chat waits for its first messages", tap.contains("awaitSessionLoaded(timeoutMs)"))
        assertTrue("a second tap replaces the first", scaffold.contains("openJob?.cancel()"))
        assertTrue(
            "while seeking, the destination is still the list: the pane needs the id",
            Regex("""\?\.contentKey\s*\n\s*\?: preparingSessionId""").containsMatchIn(scaffold),
        )
    }
}
