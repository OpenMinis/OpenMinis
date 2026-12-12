package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import com.openminis.app.agent.jobs.AgentCallback
import com.openminis.app.scheduled.ScheduledTaskMarker
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261127-SUBAGENT-QUEUE-ANDROID] Option 1+ of INV-261127-SUBAGENT-QUEUE:
 *  - finished / interrupted sub agent results go in at the next tool boundary,
 *    merged, with priority user > results > scheduled fire;
 *  - a programmatic prompt arriving during an idle compaction is queued, not
 *    refused, and the compaction's end drains it.
 */
class SubagentQueueOption1PlusTest {

    private val vm by lazy { ProductionSources.read("ui/chat/ChatViewModel.kt") }

    private fun cb(id: String, job: String, kind: AgentCallback.Kind) = QueuedPrompt(
        id = id,
        text = AgentCallback(kind = kind, jobId = job, childSessionId = "s-$job", title = "T$job", status = "done", body = "b$job").xml,
        origin = QueuedPromptOrigin.PROGRAMMATIC,
    )
    private fun finished(id: String, job: String) = cb(id, job, AgentCallback.Kind.FINISHED)
    private fun interrupted(id: String, job: String) = cb(id, job, AgentCallback.Kind.INTERRUPTED)
    private fun progress(id: String, job: String) = cb(id, job, AgentCallback.Kind.PROGRESS)
    private fun expiring(id: String, job: String) = cb(id, job, AgentCallback.Kind.EXPIRING)
    private fun user(id: String) = QueuedPrompt(id = id, text = "u$id", origin = QueuedPromptOrigin.USER)
    private fun rpc(id: String) = QueuedPrompt(id = id, text = "rpc $id", origin = QueuedPromptOrigin.PROGRAMMATIC)
    private fun fire(id: String) = QueuedPrompt(
        id = id, text = ScheduledTaskMarker("T$id", "L", null, "p").xml,
        origin = QueuedPromptOrigin.PROGRAMMATIC, scheduledTaskId = "T$id",
    )
    private fun ids(b: List<QueuedPrompt>) = b.map { it.id }
    private fun insert(vararg q: QueuedPrompt) = ids(QueuedPromptBatching.nextInsertBatch(q.toList()))
    private fun drain(vararg q: QueuedPrompt) = ids(QueuedPromptBatching.nextDrainBatch(q.toList()))

    // ── tool boundary: results go in ────────────────────────────────────

    @Test fun `finished and interrupted results go in at a tool boundary, all merged`() {
        assertEquals(listOf("1", "2", "3"), insert(finished("1", "a"), interrupted("2", "b"), finished("3", "c")))
        assertEquals(QueuedPromptBatching.InsertKind.CALLBACKS,
            QueuedPromptBatching.insertKind(QueuedPromptBatching.nextInsertBatch(listOf(finished("1", "a")))))
    }

    @Test fun `progress and time warnings of running jobs stay for the turn end`() {
        assertTrue(insert(progress("1", "a")).isEmpty())
        assertTrue(insert(expiring("1", "a"), progress("2", "b")).isEmpty())
        assertTrue("an RPC send is not a result", insert(rpc("1")).isEmpty())
        // Another job's progress is not taken with a result.
        assertEquals(listOf("2"), insert(progress("1", "a"), finished("2", "b"), rpc("3")))
    }

    @Test fun `a job's progress waits for the turn end even when its result goes in`() {
        // [FIX-261127-ANDROID-ALIGN] Results only, as iOS / Windows: progress
        // reports (of any job) are not taken along.
        assertEquals(listOf("3"), insert(progress("1", "a"), progress("2", "b"), finished("3", "a")))
    }

    // ── priority ───────────────────────────────────────────────────────

    @Test fun `user beats results beats scheduled fire`() {
        // User present: one batch with the user's message and the result.
        assertEquals(listOf("1", "3"), insert(finished("1", "a"), fire("2"), user("3")))
        assertEquals(QueuedPromptBatching.InsertKind.USER,
            QueuedPromptBatching.insertKind(QueuedPromptBatching.nextInsertBatch(listOf(finished("1", "a"), user("3")))))
        // No user: results before a fire queued ahead of them.
        assertEquals(listOf("2"), insert(fire("1"), finished("2", "a")))
        // Only then the fire, alone.
        assertEquals(listOf("1"), insert(fire("1"), progress("3", "b")))
        assertEquals(QueuedPromptBatching.InsertKind.SCHEDULED,
            QueuedPromptBatching.insertKind(QueuedPromptBatching.nextInsertBatch(listOf(fire("1")))))
        assertEquals(QueuedPromptBatching.InsertKind.NONE, QueuedPromptBatching.insertKind(emptyList()))
    }

    @Test fun `a user message no longer overtakes a queued result`() {
        // Replay 3 of the investigation: toolGap [cbA, user] used to deliver
        // the user alone on iOS. Here both go in one message.
        val batch = insert(finished("cbA", "a"), user("u"))
        assertEquals(listOf("cbA", "u"), batch)
    }

    @Test fun `the drain gives users and results priority over a fire at the head`() {
        assertEquals(listOf("2"), drain(fire("1"), finished("2", "a")))
        assertEquals(listOf("2", "3"), drain(fire("1"), user("2"), progress("3", "b")))
        assertEquals("only reports: the fire first, as before", listOf("1"), drain(fire("1"), progress("2", "b")))
        assertEquals(listOf("1", "2"), drain(finished("1", "a"), progress("2", "b"), fire("3")))
    }

    @Test fun `walking a mixed queue delivers everything once, in priority order`() {
        var q = listOf(fire("f1"), progress("p", "x"), finished("r1", "a"), fire("f2"), interrupted("r2", "b"))
        val rounds = mutableListOf<List<String>>()
        while (true) {
            val b = QueuedPromptBatching.nextInsertBatch(q)
            if (b.isEmpty()) break
            rounds += ids(b)
            q = q.filterNot { it.id in ids(b) }
        }
        assertEquals(listOf(listOf("r1", "r2"), listOf("f1"), listOf("f2")), rounds)
        assertEquals("progress waits for the drain", listOf("p"), ids(q))
    }

    // ── the notes ──────────────────────────────────────────────────────

    @Test fun `results carry their own reminder and nudge`() {
        val r = ChatMessage.subAgentResultInsertReminder(1)
        assertTrue(r.startsWith("<system-reminder>") && r.endsWith("</system-reminder>"))
        assertTrue(r.contains("not your last tool result") && r.contains("resume your unfinished prior task"))
        val n = ChatMessage.SUBAGENT_RESUME_NUDGE_TEXT
        assertTrue(n.startsWith("<system-reminder>") && n.contains("continue it now"))
    }

    @Test fun `the loop wires results into the insert, the note, the nudge and the mute`() {
        assertTrue(vm.contains("val insertKind = QueuedPromptBatching.insertKind(insertBatch)"))
        assertTrue(vm.contains("insertKind == QueuedPromptBatching.InsertKind.CALLBACKS -> ChatMessage.subAgentResultInsertReminder(queued.size)"))
        assertTrue(vm.contains("scheduledResumeNudgeOwed = scheduledFire != null ||\n                        insertKind == QueuedPromptBatching.InsertKind.CALLBACKS"))
        assertTrue(vm.contains("val nudge = resumeNudgeText"))
        // A tool-only Stop is not kept going by results alone.
        assertTrue(vm.contains("StopScopePolicy.endsTurnAtBoundary(toolStopHere, insertPending = insertKeepsTurn)"))
        // Results alone do not lift a Stop's delegation mute.
        val inject = vm.substringAfter("private suspend fun injectQueuedPromptsAsNewTurn(").substringBefore("val queued = batch")
        assertTrue(inject.contains("if (insertKind != QueuedPromptBatching.InsertKind.CALLBACKS) {"))
    }

    // ── compaction ─────────────────────────────────────────────────────

    @Test fun `during compaction programmatic prompts queue, the user's send is still refused`() {
        assertTrue(CompactionQueuePolicy.queuesDuringCompaction(headless = true, userAskAnswer = false))
        assertFalse(CompactionQueuePolicy.queuesDuringCompaction(headless = false, userAskAnswer = false))
        assertFalse(CompactionQueuePolicy.queuesDuringCompaction(headless = true, userAskAnswer = true))
    }

    @Test fun `a failed compaction drains a programmatic-only queue, never one holding the user's message`() {
        assertTrue(CompactionQueuePolicy.drainsAfterFailedCompaction(listOf(finished("1", "a"), fire("2"))))
        assertFalse(CompactionQueuePolicy.drainsAfterFailedCompaction(listOf(finished("1", "a"), user("2"))))
        assertFalse(CompactionQueuePolicy.drainsAfterFailedCompaction(emptyList()))
    }

    @Test fun `the send funnel and the compaction tail are wired`() {
        val send = vm.substringAfter("    private fun sendMessage(\n").substringBefore("Context pressure check.")
        val compactGate = send.substringAfter("if (_isCompacting.value) {")
        assertTrue(compactGate.indexOf("CompactionQueuePolicy.queuesDuringCompaction(headless = headless, userAskAnswer = userAskAnswer)") in 0 until
            compactGate.indexOf("return SubmitOutcome.Rejected(\"session_compacting\")"))
        assertTrue(compactGate.contains("return SubmitOutcome.Queued"))
        assertTrue(vm.contains("!(_isStreaming.value || _isCompacting.value)) return"))
        assertTrue(vm.contains("} else if (!compactSucceeded && CompactionQueuePolicy.drainsAfterFailedCompaction(_promptQueue.value)) {"))
        assertTrue(vm.contains("resumeQueueAfterCancel(auto = true, reason = \"compaction-failed\")"))
        val runner = ProductionSources.read("debug/HeadlessChatRunner.kt")
        assertTrue(runner.contains("val queuedBehindCompaction = outcome is ChatViewModel.SubmitOutcome.Queued && vm.isCompacting.value"))
        assertTrue(runner.contains("if (outcome is ChatViewModel.SubmitOutcome.Compacting || queuedBehindCompaction) {"))
    }
}
