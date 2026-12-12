package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import com.openminis.app.agent.jobs.AgentCallback
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * [FIX-261127-SUBAGENT-QUEUE-ANDROID] The drain race of
 * INV-261127-SUBAGENT-QUEUE: a prompt queued in the window between a run's
 * last drain and `_isStreaming = false` was stranded until the next send,
 * Stop, compaction or model switch. The flag's edge now asks QueueIdleDrain
 * and drains it (iOS startDrainIfIdle).
 */
class QueueIdleDrainRaceTest {

    private val vm by lazy { ProductionSources.read("ui/chat/ChatViewModel.kt") }

    private fun finished(id: String, job: String) = QueuedPrompt(
        id = id,
        text = AgentCallback(kind = AgentCallback.Kind.FINISHED, jobId = job, childSessionId = "s-$job", title = "T$job", status = "done", body = "b$job").xml,
        origin = QueuedPromptOrigin.PROGRAMMATIC,
    )
    private fun user(id: String) = QueuedPrompt(id = id, text = "u$id", origin = QueuedPromptOrigin.USER)
    private fun ids(b: List<QueuedPrompt>) = b.map { it.id }

    // ── the drain race ─────────────────────────────────────────────────

    /**
     * The run's epilogue, step by step, with a prompt landing in the window
     * between the drain's empty check and the flag going false. [fallback]
     * models the fix (the flag's edge asks QueueIdleDrain).
     */
    private fun epilogueWithLateArrival(fallback: Boolean): List<QueuedPrompt> {
        val gate = QueueIdleDrain()
        var isStreaming = true
        val queue = mutableListOf<QueuedPrompt>()
        // 1. drainQueuedPrompts: the queue is empty, so it returns.
        assertTrue(queue.isEmpty())
        // 2. The finally block runs; a sub agent's result lands now. The
        //    session still reads as streaming, so the result is queued.
        if (isStreaming) queue += finished("late", "a")
        // 3. `_isStreaming = false`.
        isStreaming = false
        // 4. The edge: with the fix, a drain starts and takes the queue.
        if (fallback && gate.tryClaim(queue, isStreaming, isCompacting = false, auto = true) == QueueIdleDrain.Verdict.KICK) {
            queue.removeAll(QueuedPromptBatching.nextDrainBatch(queue))
            gate.release()
        }
        return queue
    }

    @Test fun `a result landing after the last drain is no longer stranded`() {
        assertEquals("the bug: stranded", listOf("late"), ids(epilogueWithLateArrival(fallback = false)))
        assertTrue("the fix: drained", epilogueWithLateArrival(fallback = true).isEmpty())
    }

    @Test fun `the gate refuses empty, running, compacting and a second kick`() {
        val g = QueueIdleDrain()
        val q = listOf(finished("1", "a"))
        assertEquals(QueueIdleDrain.Verdict.EMPTY, g.tryClaim(emptyList(), false, false, auto = true))
        assertEquals(QueueIdleDrain.Verdict.STREAMING, g.tryClaim(q, true, false, auto = true))
        assertEquals(QueueIdleDrain.Verdict.COMPACTING, g.tryClaim(q, false, true, auto = true))
        assertEquals(QueueIdleDrain.Verdict.KICK, g.tryClaim(q, false, false, auto = false))
        assertEquals("one loop at a time", QueueIdleDrain.Verdict.IN_FLIGHT, g.tryClaim(q, false, false, auto = false))
        g.release()
        assertEquals(QueueIdleDrain.Verdict.KICK, g.tryClaim(q, false, false, auto = false))
    }

    @Test fun `an automatic kick is not repeated for a prompt the drain could not take`() {
        val g = QueueIdleDrain()
        val q = listOf(user("1"), finished("2", "a"))
        assertEquals(QueueIdleDrain.Verdict.KICK, g.tryClaim(q, false, false, auto = true)); g.release()
        // The drain failed before dequeuing: same head, next flip.
        assertEquals(QueueIdleDrain.Verdict.SAME_HEAD, g.tryClaim(q, false, false, auto = true))
        // An explicit kick (Stop, compaction done) may still try.
        assertEquals(QueueIdleDrain.Verdict.KICK, g.tryClaim(q, false, false, auto = false)); g.release()
        // A new head is a new prompt: automatic kicks resume.
        assertEquals(QueueIdleDrain.Verdict.KICK, g.tryClaim(q.drop(1), false, false, auto = true))
    }

    @Test fun `kicks racing on many threads start exactly one drain`() {
        val g = QueueIdleDrain()
        val q = listOf(finished("1", "a"))
        val kicks = AtomicInteger()
        val pool = Executors.newFixedThreadPool(8)
        val start = CountDownLatch(1)
        repeat(64) {
            pool.submit {
                start.await()
                if (g.tryClaim(q, false, false, auto = false) == QueueIdleDrain.Verdict.KICK) kicks.incrementAndGet()
            }
        }
        start.countDown()
        pool.shutdown()
        assertTrue(pool.awaitTermination(10, TimeUnit.SECONDS))
        assertEquals(1, kicks.get())
    }

    @Test fun `the view model drains on the streaming edge through the gate`() {
        assertTrue(vm.contains("if (justFinished && _promptQueue.value.isNotEmpty()) startDrainIfIdle(\"isStreaming-false\")"))
        assertTrue(vm.contains("resumeQueueAfterCancel(auto = true, reason = reason)"))
        val kick = vm.substringAfter("private fun resumeQueueAfterCancel(auto: Boolean = false, reason: String = \"cancel\") {")
            .substringBefore("\n    private fun handleUserCancelledCleanup(")
        val claim = kick.indexOf("idleDrain.tryClaim(")
        val streamingOn = kick.indexOf("_isStreaming.value = true")
        assertTrue("claim before the stream starts", claim in 0 until streamingOn)
        assertTrue("re-checked after the suspensions, before the stream starts",
            kick.indexOf("if (_isStreaming.value || _promptQueue.value.isEmpty()) {") in claim until streamingOn)
        assertTrue("the claim is always given back", kick.contains("} finally {\n                // Held until `_isStreaming` is true") &&
            kick.contains("idleDrain.release()"))
        assertTrue("an automatic kick never drops the queue", kick.contains("if (auto) {"))
    }
}
