package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import java.util.concurrent.ConcurrentHashMap
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PERF-261126-01] The three review gaps of the PR #613 port: (1) a Stop
 * during any retry / fallback wait must not drain the failed attempt's
 * reasoning, (2) a finished or rolled-back turn leaves Stop's drain, (3) a
 * single-message drain of an idle message stays a no-op.
 */
class ThinkingStreamReviewGapsTest {

    private val id = "assistant"
    private val vm by lazy { ProductionSources.read("ui/chat/ChatViewModel.kt") }

    /** The thinking half of ChatViewModel.flushAllStreamingDeltas. */
    private fun stopDrain(map: ConcurrentHashMap<String, ThinkingStreamBuffer>): Map<String, ThinkingStreamBuffer.Snapshot> =
        map.entries.mapNotNull { (k, b) -> if (map.remove(k, b)) b.closeAndSnapshot()?.let { k to it } else null }.toMap()

    /** The collector's registration on a ThinkingDelta (live turn assumed). */
    private fun register(map: ConcurrentHashMap<String, ThinkingStreamBuffer>, b: ThinkingStreamBuffer) {
        map.compute(id) { _, _ -> b }
    }

    /** ChatViewModel's releaseThinking. */
    private fun release(map: ConcurrentHashMap<String, ThinkingStreamBuffer>, b: ThinkingStreamBuffer, discard: Boolean) {
        map.remove(id, b)
        if (discard) b.clear()
    }

    // ── 1: retry / fallback rollback vs Stop ─────────────────────────────

    @Test fun `a stop while a retry waits finds no failed-attempt reasoning, and the next attempt starts clean`() {
        val map = ConcurrentHashMap<String, ThinkingStreamBuffer>()
        val b = ThinkingStreamBuffer("thinking_1")
        register(map, b)
        b.append("failed reasoning")
        release(map, b, discard = true) // catch, before countdown / Main hop / fallback switch
        assertTrue("Stop has nothing to drain", stopDrain(map).isEmpty())

        val map2 = ConcurrentHashMap<String, ThinkingStreamBuffer>()
        val b2 = ThinkingStreamBuffer("thinking_1")
        register(map2, b2)
        b2.append("failed reasoning")
        release(map2, b2, discard = true)
        register(map2, b2) // the retried attempt's first ThinkingDelta
        b2.append("second attempt")
        assertEquals("second attempt", stopDrain(map2)[id]?.text)
    }

    @Test fun `the catch discards the attempt before any retry path can suspend`() {
        val catchStart = "if (e is CancellationException && isRealStreamCancellation(e)) throw e"
        val body = vm.substringAfter(catchStart).substringBefore("}  // end while (!collectDone)")
        val flush = body.indexOf("if (kotlin.coroutines.coroutineContext.isActive) flushThinking()")
        val discard = body.indexOf("releaseThinking(discard = true)")
        assertTrue(flush >= 0 && discard > flush)
        for (marker in listOf(
            "withContext(Dispatchers.Main)", "delay(", "continue", "throw ",
            "AUTO_RETRY_DELAYS_SEC", "sizeKind", "hasAttemptedOverflowSelfHeal", "nextCandidate",
        )) {
            val at = body.indexOf(marker)
            assertTrue("$marker is in the catch", at >= 0)
            assertTrue("discard comes before the first $marker", discard < at)
        }
    }

    // ── 2: eviction after the turn / DSML retry ──────────────────────────

    @Test fun `a turn released after completion cannot be re-added once DSML removed its block`() {
        val text = AssistantBlock(id = "t", kind = "text", content = "reply")
        fun runTurn(releaseAfterCollect: Boolean): List<AssistantBlock> {
            val map = ConcurrentHashMap<String, ThinkingStreamBuffer>()
            val b = ThinkingStreamBuffer("thinking_1")
            register(map, b)
            b.append("<tool markup>")
            var blocks = b.snapshot(0)!!.applyTo(listOf(text)) // post-collect flushThinking
            if (releaseAfterCollect) release(map, b, discard = false)
            blocks = blocks.filterNot { it.id == "thinking_1" } // DSML leak rollback
            val drained = stopDrain(map)[id] // Stop before the next turn thinks
            return drained?.applyTo(blocks) ?: blocks
        }
        assertEquals("unreleased: the zombie comes back", listOf("t", "thinking_1"), runTurn(false).map { it.id })
        assertEquals(listOf("t"), runTurn(true).map { it.id })
    }

    @Test fun `release keeps the finished turn's reasoning for persistence`() {
        val map = ConcurrentHashMap<String, ThinkingStreamBuffer>()
        val b = ThinkingStreamBuffer("thinking_1")
        register(map, b)
        b.append("kept")
        release(map, b, discard = false)
        assertTrue(map.isEmpty())
        assertEquals("kept", b.toString())
    }

    @Test fun `the buffer leaves the drain after collect and on a DSML retry`() {
        assertTrue(vm.contains("}  // end collect\n                    flushThinking()\n                    releaseThinking(discard = false)\n"))
        val retry = vm.substringAfter("is DsmlLeak.Step.Retry -> {").substringBefore("continue")
        val rel = retry.indexOf("releaseThinking(discard = true)")
        assertTrue(rel >= 0 && rel < retry.indexOf("withContext(Dispatchers.Main)"))
        val fn = vm.substringAfter("fun releaseThinking(discard: Boolean) {").substringBefore("\n            }\n")
        assertTrue(fn.contains("thinkingStreamBuffers.remove(thinkingAssistantId, turnThinking)"))
        assertTrue(fn.contains("turnThinking.clear()"))
    }

    // ── 3: idle drain is a no-op ─────────────────────────────────────────

    @Test fun `nothing streaming means nothing to write back`() {
        val canonical = StreamingDelta("done", listOf(AssistantBlock(id = "x", kind = "text", content = "done")), false)
        assertNull(resolveStreamDrain(null, null, canonical, null))
        assertNull(resolveStreamDrain(null, null, null, null))
        val pending = StreamingDelta("", emptyList(), true)
        assertSame(pending, resolveStreamDrain(pending, null, canonical, null))
        val published = canonical.copy(content = "overlay")
        assertSame(published, resolveStreamDrain(null, published, canonical, null))
        val b = ThinkingStreamBuffer("thinking_1").apply { append("tail") }
        val drained = resolveStreamDrain(null, null, canonical, b.closeAndSnapshot())!!
        assertEquals(listOf("x", "thinking_1"), drained.toolBlocks.map { it.id })
    }

    @Test fun `both drains use the no-op rule and the orphan sweeps include thinking-only buffers`() {
        val single = vm.substringAfter("private fun flushStreamingDelta(id: String) {").substringBefore("\n    }\n")
        assertTrue(single.contains("val delta = resolveStreamDrain(pendingStreamSnapshot(id), _streamingById.value[id], canonical, thinking)"))
        assertTrue(single.contains("if (delta == null) {\n            clearStreamFlushState(id)\n            return\n        }"))
        val all = vm.substringAfter("private fun flushAllStreamingDeltas() {").substringBefore("\n    }\n")
        assertTrue(all.contains("resolveStreamDrain(pendingStreamSnapshot(id), published[id], canonical, thinking[id])"))
        val stale = vm.substringAfter("private fun cancelStaleBlock(blockId: String) {").substringBefore("\n    }\n")
        assertTrue(stale.contains("(_streamingById.value.keys + thinkingStreamBuffers.keys).filter { it != liveId }"))
        val heal = vm.substringAfter("internal fun healStaleInFlightTools(").substringBefore("\n    }\n")
        assertTrue(heal.contains("val orphans = (_streamingById.value.keys + thinkingStreamBuffers.keys).filter { it != liveId }"))
    }
}
