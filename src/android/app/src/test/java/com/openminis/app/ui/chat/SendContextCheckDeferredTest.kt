package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PERF-261122-01] In a long chat the pre-send context check (whole-history
 * trim + measure, a re-plan on top) froze the tap for seconds on the main
 * thread. The user's own send now runs it after the frame that shows the send
 * taken; the other callers keep it up front.
 */
class SendContextCheckDeferredTest {

    private val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
    private val planner = ProductionSources.read("ui/chat/ContextTrimPlanner.kt")
    private val meter = ProductionSources.read("data/ContextPolicy.kt")

    private val send = vm.substringAfter("    private fun sendMessage(\n        text: String,\n        skipContextCheck: Boolean,")
        .substringBefore("    private fun holdSendForContext(")

    @Test
    fun `only the user's own plain send defers the check`() {
        assertTrue(send.contains("val deferContextCheck = !skipContextCheck && !headless && _editingMessageId.value == null"))
        assertTrue(send.contains("if (!skipContextCheck && !deferContextCheck) {\n            holdSendForContext(checkContextBeforeSend(), text, prefill, headless, headlessAttachments)?.let { return it }"))
    }

    @Test
    fun `the deferred check runs after a drawn frame and before anything is stored`() {
        val launch = send.substringAfter("viewModelScope.launch {")
        val frame = launch.indexOf("awaitFrameDrawn()")
        val check = launch.indexOf("val action = checkContextBeforeSend()")
        val session = launch.indexOf("val activeSessionId = ensureSession(SessionCreationReason.SEND)")
        val persist = launch.indexOf("chatRepository.appendMessage(")
        assertTrue(frame in 0 until check)
        assertTrue(check in 0 until session)
        assertTrue(session < persist)
        // After the session load wait: the check measures the loaded history.
        assertTrue(launch.indexOf("sessionLoaded.first { it }") in 0 until frame)
    }

    @Test
    fun `a held deferred send stops streaming and gives the files back`() {
        val held = send.substringAfter("if (action != PreSendContextAction.PROCEED) {").substringBefore("return@launch")
        assertTrue(held.contains("_isStreaming.value = false"))
        assertTrue(held.contains("if (_attachments.value.isEmpty()) _attachments.value = currentAttachments"))
        assertTrue(held.contains("holdSendForContext(action, text, prefill, headless = false, headlessAttachments = emptyList())"))
    }

    @Test
    fun `a Stop during the deferred check is honoured, not reset`() {
        val claim = send.indexOf("_isStreaming.value = true")
        val arm = send.indexOf("sendIngestStopped.set(false)")
        assertTrue(arm > claim && arm < send.indexOf("viewModelScope.launch {"))
        assertTrue(send.indexOf("sendIngestStopped.set(false)", arm + 1) < 0)
        val afterCheck = send.substringAfter("val action = checkContextBeforeSend()").substringBefore("ensureSession(SessionCreationReason.SEND)")
        assertTrue(afterCheck.contains("kotlinx.coroutines.yield()\n                if (sendIngestStopped.get()) {"))
        assertTrue(afterCheck.contains("restoreDraftAfterStoppedSend(text, currentAttachments)"))
    }

    @Test
    fun `the frame wait is bounded`() {
        val wait = vm.substringAfter("private suspend fun awaitFrameDrawn() {").substringBefore("\n    }\n")
        assertTrue(wait.contains("withTimeoutOrNull(250) { kotlinx.coroutines.android.awaitFrame() }"))
        assertTrue(wait.contains("kotlinx.coroutines.yield()"))
    }

    @Test
    fun `the estimate key no longer serializes tool arguments on every measurement`() {
        val key = meter.substringAfter("private fun estimateCached(").substringBefore("synchronized(messageEstimateCache)")
        assertFalse(key.contains("part.input.toString()"))
        assertTrue(key.contains("serializedLength(part.input)"))
    }

    @Test
    fun `the trim transforms are memoized per part`() {
        val transform = planner.substringAfter("private fun transform(").substringBefore("private fun isStub(")
        // [FIX-261125-37] The argument memos also carry the notes for the result.
        assertTrue(transform.contains("memos(offloader).shrinkArgs.get(out) { shortenArgs(it, SHRINK_CHARS, offloader) }"))
        assertTrue(transform.contains("memos(offloader).skeletonArgs.get(out) { shortenArgs(it, SKELETON_CHARS, offloader) }"))
        assertTrue(transform.contains("memos(offloader).shrinkResult.get(part) { shrinkResult(it, offloader) }"))
        assertTrue(transform.contains("memos(offloader).skeletonResult.get(shrunk) { skeletonResult(it, offloader) }"))
        assertTrue("the noted result is memoized too", transform.contains("memos(offloader).noted.get(shortened, argumentNoteLine(notes))"))
    }
}
