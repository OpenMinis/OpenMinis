package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261104-12] (#521) The provider's Started chunk marks the response
 * headers, not the first token. The T-STALL-DIAG line labelled that time
 * "ttfbMs", which under-reported a gateway's 16-28 s first token as 2-3 s, and
 * the chat showed a bare spinner for the whole wait.
 */
class FirstTokenWaitHintTest {

    private val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")

    @Test
    fun `the header time is no longer called ttfb and the first token is logged on its own`() {
        assertFalse(vm.contains("stream FIRST-CHUNK sid=\$diagSid turn=\$turn \" +\n                            \"ttfbMs="))
        assertTrue(vm.contains("[T-STALL-DIAG] stream FIRST-CONTENT sid="))
        assertTrue(vm.contains("\"firstTokenMs=\${now - streamStartMs}"))
    }

    @Test
    fun `the wait starts at Started, ends at the first other chunk, and is cleared with the turn`() {
        val start = vm.indexOf("if (chunk is LLMStreamChunk.Started) {\n                    headersAtMs =")
        val end = vm.indexOf("} else if (firstContentSeen.compareAndSet(false, true)) {")
        assertTrue(start in 0 until end)
        assertTrue(vm.contains("firstTokenWaitJob?.cancel()\n                        _firstTokenWait.update { if (it?.first == diagSid) null else it }"))
        assertEquals(8, ChatViewModel.FIRST_TOKEN_HINT_AFTER_S)
    }

    @Test
    fun `the typing line shows only this chat's wait`() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains("firstTokenWaitSeconds = firstTokenWait\n                                        ?.takeIf { it.first == viewModel.currentSessionId }?.second ?: 0,"))
        assertTrue(ProductionSources.read("ui/chat/ChatIndicators.kt").contains("R.string.chat_first_token_wait, firstTokenWaitSeconds"))
    }
}
