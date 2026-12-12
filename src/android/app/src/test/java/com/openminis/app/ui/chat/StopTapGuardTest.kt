package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261028-01] The composer's stop button ignores taps for one second after
 * a send, so a second tap meant for Send cannot stop the task just sent.
 */
class StopTapGuardTest {

    private val sent = 50_000L
    private val until = StopTapGuard.lockedUntil(sent)

    @Test
    fun `locked for one second after a send, then free`() {
        assertTrue(StopTapGuard.isLocked(sent, until))
        assertTrue(StopTapGuard.isLocked(sent + 990, until))
        assertFalse(StopTapGuard.isLocked(sent + 1_000, until))
        assertFalse(StopTapGuard.isLocked(sent + 1_010, until))
        assertEquals(400L, StopTapGuard.remainingMs(sent + 600, until))
    }

    @Test
    fun `no send means no lock`() {
        assertFalse(StopTapGuard.isLocked(sent, null))
        assertEquals(0L, StopTapGuard.remainingMs(sent, null))
    }

    @Test
    fun `a second send starts the window over`() {
        val again = StopTapGuard.lockedUntil(sent + 800)
        assertTrue(StopTapGuard.isLocked(sent + 1_500, again))
        assertFalse(StopTapGuard.isLocked(sent + 1_800, again))
    }

    @Test
    fun `a deadline further away than the window never locks`() {
        assertFalse(StopTapGuard.isLocked(sent - 5_000, until))
    }

    /** Drift guard: the composer send stamps it, the stop button reads it. */
    @Test
    fun `the send stamps the deadline and the stop button honours it`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val publicSend = vm.substringAfter("fun sendMessage(text: String) {").substringBefore("\n    }\n")
        assertTrue(publicSend.contains("_stopTapLockedUntil.value = StopTapGuard.lockedUntil("))
        val button = ProductionSources.read("ui/chat/SendReturnModeMenu.kt")
            .substringAfter("fun ComposerStopButton(").substringBefore("ComposerChoiceMenu(")
        assertTrue(button.contains("enabled = !locked"))
        assertTrue(button.contains("if (StopTapGuard.isLocked(SystemClock.elapsedRealtime(), lockedUntil)) return@combinedClickable"))
        assertTrue(ProductionSources.read("ui/chat/ChatScreen.kt")
            .contains("lockedUntil = viewModel.stopTapLockedUntil.collectAsState().value"))
    }
}
