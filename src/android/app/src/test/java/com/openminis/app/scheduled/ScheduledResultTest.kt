package com.openminis.app.scheduled

import com.openminis.app.ProductionSources
import com.openminis.app.debug.HeadlessChatRunner
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261111-05] `minis-scheduled result`: the latest fire's status and
 * answer (ref OpenMinis/OpenMinis#514).
 */
class ScheduledResultTest {

    private fun task(
        enabled: Boolean = true,
        lastRun: ScheduledLastRun? = null,
        history: List<ScheduledRun> = emptyList(),
        lastFiredAt: Long? = null,
    ) = ScheduledTask(id = "T1", label = "L", timeOfDayHour = 9, timeOfDayMinute = 0, repeatMode = ScheduledRepeatMode.ONCE, prompt = "p", enabled = enabled, lastRun = lastRun, runHistory = history, lastFiredAt = lastFiredAt)

    private fun state(t: ScheduledTask, live: Boolean = false) = ScheduledResult.state(t, live)

    // ── status ────────────────────────────────────────────────────────────

    @Test fun `never fired`() {
        assertEquals(ScheduledResult.NOT_FIRED, state(task()).status)
        assertFalse(state(task()).hasRun)
    }

    @Test fun `disabled and never fired is disabled`() {
        assertEquals(ScheduledResult.DISABLED, state(task(enabled = false)).status)
    }

    @Test fun `disabled with a result reports the result`() {
        val s = state(task(enabled = false, lastRun = ScheduledLastRun(10, "S", "done", 20)))
        assertEquals(ScheduledResult.DONE, s.status)
        assertTrue(s.hasRun)
    }

    @Test fun `started and held is running, with the fire's session`() {
        val s = state(task(lastRun = ScheduledLastRun(10, "S-new")), live = true)
        assertEquals(ScheduledResult.RUNNING, s.status)
        assertEquals("S-new", s.sessionId)
        assertEquals(10L, s.firedAt)
        assertNull(s.finishedAt)
    }

    @Test fun `started but no longer held is interrupted, not running forever`() {
        val s = state(task(lastRun = ScheduledLastRun(10, "S")), live = false)
        assertEquals(ScheduledResult.FAILED, s.status)
        assertEquals(ScheduledResult.INTERRUPTED, s.error)
    }

    @Test fun `ended runs carry their finish time and error`() {
        val done = state(task(lastRun = ScheduledLastRun(10, "S", "done", 25)))
        assertEquals(ScheduledResult.DONE to 25L, done.status to done.finishedAt)
        val failed = state(task(lastRun = ScheduledLastRun(10, "S", "failed", 25, "timeout")))
        assertEquals(ScheduledResult.FAILED, failed.status)
        assertEquals("timeout", failed.error)
    }

    @Test fun `fires recorded before lastRun existed come from the run history`() {
        val ok = state(task(history = listOf(ScheduledRun(10, "S", "x", ok = true))))
        assertEquals(ScheduledResult.DONE, ok.status)
        assertEquals("S", ok.sessionId)
        assertNull(ok.finishedAt)
        val bad = state(task(history = listOf(ScheduledRun(10, "S", null, ok = false))))
        assertEquals(ScheduledResult.FAILED, bad.status)
        assertEquals("unknown", bad.error)
    }

    // ── recording ─────────────────────────────────────────────────────────

    @Test fun `a finished fire completes its record`() {
        val r = ScheduledTaskManager.finishedLastRun(ScheduledLastRun(10, "S"), 10, "S", ok = true, error = null, finishedAt = 30)
        assertEquals(ScheduledLastRun(10, "S", "done", 30, null), r)
        val f = ScheduledTaskManager.finishedLastRun(ScheduledLastRun(10, "S"), 10, "S", ok = false, error = "timeout", finishedAt = 30)
        assertEquals(ScheduledLastRun(10, "S", "failed", 30, "timeout"), f)
    }

    @Test fun `an older fire ending does not overwrite a newer running one`() {
        val newer = ScheduledLastRun(20, "S2")
        assertEquals(newer, ScheduledTaskManager.finishedLastRun(newer, 10, "S1", ok = true, error = null, finishedAt = 30))
    }

    @Test fun `a fire with no start record still gets one`() {
        assertEquals(
            ScheduledLastRun(10, "S", "done", 30, null),
            ScheduledTaskManager.finishedLastRun(null, 10, "S", ok = true, error = null, finishedAt = 30),
        )
    }

    @Test fun `failure reasons are short`() {
        fun r(status: String, text: String?) = ScheduledAgentRunner.failureReason(HeadlessChatRunner.PromptResult(status, text, false))
        assertNull(r("Completed", "fine"))
        assertEquals("timeout", r("Timeout", "partial"))
        assertEquals("rejected: compact_required", r("Rejected", "compact_required"))
        assertEquals("boom", r("Error", "Error: boom"))
        assertEquals("error", r("Error", null))
    }

    @Test fun `lastRun round-trips and old rows read as null`() {
        val t = task(lastRun = ScheduledLastRun(10, "S", "failed", 30, "timeout"))
        assertEquals(t.lastRun, ScheduledTask.fromJson(JSONObject(t.toJson().toString())).lastRun)
        val old = task().toJson()
        assertFalse(old.has("lastRun"))
        assertNull(ScheduledTask.fromJson(old).lastRun)
        val running = task(lastRun = ScheduledLastRun(10, null))
        assertEquals(running.lastRun, ScheduledTask.fromJson(running.toJson()).lastRun)
    }

    @Test fun `an edit keeps the last run`() {
        val prev = task(lastRun = ScheduledLastRun(10, "S", "done", 30))
        assertEquals(prev.lastRun, ScheduledTaskManager.mergeBookkeeping(task(), prev).lastRun)
    }

    // ── text ──────────────────────────────────────────────────────────────

    private fun text(t: String) = """[{"type":"text","value":${JSONObject.quote(t)}}]"""
    private fun envelope(fired: Long) = ScheduledTaskMarker("T1", "L", null, "p", firedAtMs = fired).xml
    private val toolUse = """[{"type":"toolUse","value":{"toolUseId":"c1","name":"shell_execute"}}]"""
    private val toolResult = """[{"type":"toolResult","value":{"toolUseId":"c1","content":"ok"}}]"""

    @Test fun `the text is that fire's full conclusion`() {
        val long = "x".repeat(5000)
        val rows = listOf(
            "user" to text(envelope(10)),
            "assistant" to text("first fire answer"),
            "user" to text(envelope(20)),
            "assistant" to text("Let me check."),
            "assistant" to toolUse,
            "user" to toolResult,
            "assistant" to text(long),
        )
        assertEquals(long, ScheduledResult.fireText(rows, "T1", 20, rerun = false))
        assertEquals("first fire answer", ScheduledResult.fireText(rows, "T1", 10, rerun = false))
        // No envelope with that time: the task's last envelope.
        assertEquals(long, ScheduledResult.fireText(rows, "T1", 99, rerun = false))
        assertNull(ScheduledResult.fireText(rows, "OTHER", 20, rerun = false))
    }

    @Test fun `a rerun has no envelope and reports the last answer`() {
        val rows = listOf("user" to text("q"), "assistant" to text("a1"), "assistant" to text("a2"), "assistant" to toolUse)
        assertEquals("a2", ScheduledResult.fireText(rows, "T1", 10, rerun = true))
    }

    @Test fun `the text is capped at 256 KB on a character boundary`() {
        assertEquals("abc" to false, ScheduledResult.capUtf8("abc"))
        val (cut, truncated) = ScheduledResult.capUtf8("é".repeat(10), capBytes = 5)
        assertTrue(truncated)
        assertEquals("éé", cut)
        val big = "a".repeat(ScheduledResult.TEXT_CAP_BYTES + 1)
        assertEquals(ScheduledResult.TEXT_CAP_BYTES, ScheduledResult.capUtf8(big).first.length)
    }

    // ── wiring ────────────────────────────────────────────────────────────

    @Test fun `the runner records the start after taking the hold`() {
        val runner = ProductionSources.read("scheduled/ScheduledAgentRunner.kt")
        val begin = runner.indexOf("ScheduledSessionHold.beginRun(task.id)")
        assertTrue(begin in 0 until runner.indexOf("markStarted(task.id, sessionId, firedAt)"))
        // The record is written before the hold is released.
        val record = runner.substringAfter("private suspend fun runAndRecord(")
        assertTrue(record.indexOf("markFired(") in 0 until record.indexOf("ScheduledSessionHold.endRun(task.id)"))
    }

    @Test fun `result and list are wired`() {
        val h = ProductionSources.read("sandbox/offload/ScheduledTaskOffloadHandler.kt")
        assertTrue(h.contains("\"result\" -> handleResult(args)"))
        assertTrue(h.contains("put(\"lastRunStatus\", state.status)"))
        assertTrue(h.contains("put(\"lastFinishedAt\", it)"))
    }

    /**
     * [PAR-261111-04] iOS 4f43e7368 (FIX-261111-15) / Windows 85ab685f5: a
     * loop or cron fire the app was stopped in the middle of reads failed:
     * interrupted after the restart, not running until the next fire. Android
     * already resolves it when read (both commits cite it); this pins it for
     * the repeating kinds, which are the ones those fixes were about.
     */
    @Test fun `a loop or cron fire stopped mid-run reads failed - interrupted, and keeps its session`() {
        val started = ScheduledLastRun(10, "S")
        val loop = task(lastRun = started).copy(triggerKind = ScheduledTriggerKind.INTERVAL, intervalSec = 600)
        val cron = task(lastRun = started).copy(repeatMode = ScheduledRepeatMode.WEEKDAYS)
        for (t in listOf(loop, cron)) {
            val s = state(t, live = false)
            assertEquals(ScheduledResult.FAILED, s.status)
            assertEquals(ScheduledResult.INTERRUPTED, s.error)
            assertEquals("S", s.sessionId)
            assertEquals(10L, s.firedAt)
            assertNull("when it really stopped is not known", s.finishedAt)
            assertEquals("while this process still holds it, it runs", ScheduledResult.RUNNING, state(t, live = true).status)
        }
    }
}
