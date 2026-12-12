package com.openminis.app.agent.jobs

import com.openminis.app.ui.chat.QueuedCallbackReminder
import com.openminis.app.ui.chat.QueuedPrompt
import com.openminis.app.ui.chat.QueuedPromptOrigin
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-261028-04] A sub agent's time budget: the warning shortly before it runs
 * out, `subagent_task action=extend`, and the budget a resume runs on. The
 * clock vectors are the same as iOS `SubAgentBudgetClockTests.swift`.
 */
class SubAgentBudgetClockTest {
    private val t0 = 1_000_000_000L
    private fun at(s: Double) = t0 + (s * 1000).toLong()
    private val A = SubAgentBudgetClock.Action::class.java.enumConstants!!.associateBy { it.name }

    @Test
    fun `warning lead is a minute, a fifth of a short stretch, never under 15 s`() {
        assertEquals(60_000L, SubAgentBudgetClock.warnLeadMs(600_000))
        assertEquals(60_000L, SubAgentBudgetClock.warnLeadMs(300_000))
        assertEquals(36_000L, SubAgentBudgetClock.warnLeadMs(180_000))
        assertEquals(15_000L, SubAgentBudgetClock.warnLeadMs(60_000))
    }

    @Test
    fun `warn once, then wrap up, stop the tool, cancel`() {
        val c = SubAgentBudgetClock(10, t0)
        assertEquals(A["NONE"], c.tick(at(539.0)))
        assertEquals(A["WARN"], c.tick(at(540.0)))
        assertEquals(A["NONE"], c.tick(at(560.0)))
        assertEquals(A["ASK_WRAP_UP"], c.tick(at(600.0)))
        assertTrue(c.isWrappingUp)
        assertEquals(A["NONE"], c.tick(at(619.0)))
        assertEquals(A["STOP_TOOL"], c.tick(at(620.0)))
        assertEquals(A["NONE"], c.tick(at(621.0)))
        assertEquals(A["NONE"], c.tick(at(689.0)))
        assertEquals(A["CANCEL"], c.tick(at(690.0)))
    }

    @Test
    fun `an extension moves the deadline and warns again before the new one`() {
        val e = SubAgentBudgetClock(10, t0)
        assertEquals(SubAgentBudgetClock.Result.Extended(at(900.0)), e.extend(5, at(100.0)))
        assertEquals(15, e.totalMinutes)
        assertEquals(A["NONE"], e.tick(at(540.0)))
        assertEquals(A["WARN"], e.tick(at(840.0)))

        val w = SubAgentBudgetClock(10, t0)
        w.tick(at(545.0))
        w.extend(2, at(550.0))
        assertEquals(A["WARN"], w.tick(at(690.0)))
    }

    @Test
    fun `an extension inside the wrap-up grace counts from now and pulls the run back`() {
        val g = SubAgentBudgetClock(1, t0)
        assertEquals(A["NONE"], g.tick(at(44.0)))
        assertEquals(A["WARN"], g.tick(at(45.0)))
        assertEquals(A["ASK_WRAP_UP"], g.tick(at(60.0)))
        g.tick(at(80.0))
        assertEquals(SubAgentBudgetClock.Result.Extended(at(310.0)), g.extend(3, at(130.0)))
        assertFalse(g.isWrappingUp)
        assertEquals(A["NONE"], g.tick(at(200.0)))
        assertEquals(A["WARN"], g.tick(at(274.0)))
    }

    @Test
    fun `caps - minutes 1 to 30, total 60, five extensions`() {
        val cap = SubAgentBudgetClock(50, t0)
        assertEquals(SubAgentBudgetClock.Result.Refused(SubAgentBudgetClock.ExtendError.INVALID_MINUTES), cap.extend(0, t0))
        assertEquals(SubAgentBudgetClock.Result.Refused(SubAgentBudgetClock.ExtendError.INVALID_MINUTES), cap.extend(31, t0))
        assertEquals(SubAgentBudgetClock.Result.Refused(SubAgentBudgetClock.ExtendError.BUDGET_CAP), cap.extend(11, t0))
        assertEquals(10, cap.extendableMinutes)
        val many = SubAgentBudgetClock(1, t0)
        repeat(5) { many.extend(1, t0) }
        assertEquals(SubAgentBudgetClock.Result.Refused(SubAgentBudgetClock.ExtendError.EXTENSION_CAP), many.extend(1, t0))
        assertEquals(0, many.extendableMinutes)
        assertEquals(6, many.totalMinutes)
        assertEquals("45s", SubAgentBudgetClock.clock(45_000))
        assertEquals("1m05s", SubAgentBudgetClock.clock(65_000))
    }

    @Test
    fun `the expiring envelope round-trips`() {
        val cb = AgentCallback(
            AgentCallback.Kind.EXPIRING, "J", "S", "Survey", "running", body = "so far",
            timeLeft = "45s", maxMinutes = 12, extensions = 1, options = "Extend: call subagent_task",
        )
        val xml = cb.xml
        assertTrue(xml.startsWith("<agent_callback kind=\"expiring\" job=\"J\""))
        assertTrue(xml.contains("time_left=\"45s\" max_minutes=\"12\" extensions=\"1\""))
        assertTrue(xml.contains("<last_message>\nso far\n</last_message>\n<options>Extend: call subagent_task</options>"))
        assertEquals(cb, AgentCallback.parse(xml))
    }

    @Test
    fun `a queued time warning is listed on the busy parent's next request`() {
        val warn = AgentCallback(AgentCallback.Kind.EXPIRING, "aaa", "S", "Survey", "running", body = "x", timeLeft = "45s").xml
        val plan = QueuedCallbackReminder.plan(listOf(QueuedPrompt(id = "q1", text = warn, origin = QueuedPromptOrigin.PROGRAMMATIC)))!!.text
        assertTrue(plan.contains("Time warning:"))
        assertTrue(plan.contains("Survey (job aaa, about 45s left)"))
        assertTrue(plan.contains("action=\"extend\""))
        assertNull(QueuedCallbackReminder.plan(emptyList()))
    }

    @Test
    fun `a run whose time ran out reports timeout, not done or no_deliverable`() {
        val t = SubAgentTermination("c", "j", "p", SubAgentTermination.Reason.TIMEOUT, startedAtMs = 0)
        assertEquals("timeout", HelperRunner.reportedStatus("completed", "", t))
        assertEquals("timeout", HelperRunner.reportedStatus("completed", "partial words", t))
        val ok = t.copy(reason = SubAgentTermination.Reason.COMPLETED)
        assertEquals("completed", HelperRunner.reportedStatus("completed", "the answer", ok))
    }

    @Test
    fun `extend is a control call, with or without its arguments`() {
        assertEquals(HelperRunner.SubAgentCall.EXTEND, HelperRunner.classifyCall("""{"action":"extend","job_id":"j","minutes":5}""", null))
        val result = """{"ok":true,"status":"extended","job_id":"j","added_minutes":5}"""
        assertEquals(HelperRunner.SubAgentCall.EXTEND, HelperRunner.classifyCall(null, result))
        assertEquals(5, HelperRunner.controlCount(HelperRunner.SubAgentCall.EXTEND, result))
        assertEquals(
            HelperRunner.SubAgentCall.EXTEND,
            HelperRunner.classifyCall(null, """{"ok":false,"status":"rejected","reason":"budget_cap"}"""),
        )
    }

    @Test
    fun `the budget survives in the termination record, old records read null`() {
        val t = SubAgentTermination("c", "j", "p", SubAgentTermination.Reason.RUNNING, startedAtMs = 5, budgetMinutes = 25)
        assertEquals(25, SubAgentTermination.fromJson(t.toJson())!!.budgetMinutes)
        val old = JSONObject(t.toJson().toString()).apply { remove("budgetMinutes") }
        assertNull(SubAgentTermination.fromJson(old)!!.budgetMinutes)
        val store = SubAgentTerminationStore(null)
        store.begin("c", "j1", "p", budgetMinutes = 25)
        store.end(t.copy(jobId = "j1", reason = SubAgentTermination.Reason.INTERRUPTED, budgetMinutes = null))
        store.begin("c", "j2", "p")
        assertEquals("a resume keeps the recorded budget", 25, store.record("c")!!.budgetMinutes)
    }

    @Test
    fun `the start payload names the real callback and tool, and carries a warning`() {
        val plain = JSONObject(HelperRunner.backgroundStartJson("J", "C", "m", HelperModelTier.PRIMARY, 10, converted = false))
        assertFalse(plain.getString("note").contains("agent_status"))
        assertFalse(plain.getString("note").contains("[Background task finished"))
        assertTrue(plain.getString("note").contains("<agent_callback kind=\"finished\""))
        val warned = JSONObject(
            HelperRunner.backgroundStartJson(
                "J", "C", "m", HelperModelTier.PRIMARY, 10, converted = true,
                expiring = JSONObject().put("converted_reason", "expiring").put("time_left_s", 58),
            ),
        )
        assertEquals("expiring", warned.getString("converted_reason"))
        assertEquals(58, warned.getInt("time_left_s"))
        assertTrue(warned.getString("note").contains("action=\"extend\""))
    }

    @Test
    fun `an interrupted run is reported to its parent once, and again after a resumed run is cut off`() {
        val store = SubAgentTerminationStore(null)
        store.begin("C", "J1", "P", budgetMinutes = 25)
        assertFalse("never for a run still recorded running", store.markInterruptNotified("C"))
        assertEquals(SubAgentTermination.Reason.INTERRUPTED, store.resolved("C", isLive = false)!!.reason)
        assertTrue(store.markInterruptNotified("C"))
        assertFalse("once", store.markInterruptNotified("C"))
        val back = SubAgentTermination.fromJson(store.record("C")!!.toJson())!!
        assertTrue("the flag survives a restart", back.interruptNotifiedAtMs != null)
        store.begin("C", "J2", "P")
        store.resolved("C", isLive = false)
        assertTrue("a resumed run cut off again is reported again", store.markInterruptNotified("C"))
        assertEquals(25, store.record("C")!!.budgetMinutes)
    }

    @Test
    fun `the interrupted envelope round-trips and reads as an ending`() {
        val cb = AgentCallback(
            AgentCallback.Kind.INTERRUPTED, "J", "S", "Survey", "interrupted", elapsed = "3m10s",
            body = "halfway", maxMinutes = 25, options = "Resume: call subagent_task",
        )
        assertTrue(cb.xml.startsWith("<agent_callback kind=\"interrupted\" job=\"J\" session=\"S\" title=\"Survey\" status=\"interrupted\""))
        assertEquals(cb, AgentCallback.parse(cb.xml))
        assertFalse(cb.isLiveReport)
        assertTrue(HelperRunner.interruptedOptions("S", 25).contains("child_session_id=\"S\""))
    }

    @Test
    fun `source guards - restart notice`() {
        val cvm = File("src/main/java/com/openminis/app/ui/chat/ChatViewModel.kt").readText()
        assertTrue("loading a conversation reports cut-off runs", cvm.contains("healStaleInFlightTools(\"load\")\n            // [FEAT-261028-04] Tell the model about sub agents a restart cut off.\n            notifyInterruptedSubAgents()"))
        val notify = cvm.substringAfter("private fun notifyInterruptedSubAgents() {").substringBefore("internal fun countInterruptedChildren(")
        assertTrue("marked before the send", notify.indexOf("store.markInterruptNotified(c.childId)") in 0 until notify.indexOf("submitPrompt(text)"))
        assertFalse("never resumed by itself", notify.contains("resumeInterruptedChild("))
        assertTrue("status lists interrupted runs", cvm.contains(".put(\"state\", \"interrupted\")"))
        assertTrue(File("src/main/java/com/openminis/app/tools/AgentTools.kt").readText().contains("<agent_callback kind=\\\"interrupted\\\""))
    }

    @Test
    fun `source guards - runner wiring`() {
        val cvm = File("src/main/java/com/openminis/app/ui/chat/ChatViewModel.kt").readText()
        assertTrue("wait mode converts on the warning", cvm.contains("SubAgentBudgetClock.Action.WARN -> {") && cvm.contains("expiring = expiring,"))
        assertTrue("background and resume share the watcher", Regex("watchBudget\\(").findAll(cvm).count() == 3)
        assertTrue("resume no longer waits without a budget", !cvm.contains("A resumed run\n                // has no stated budget"))
        assertTrue("extend is routed", cvm.contains("action == \"cancel\" || action == \"extend\""))
        assertTrue("extend revokes a wrap-up", cvm.contains("child.helperWrapUpRevoked = true"))
        assertTrue("the loop restores tools on revoke", cvm.contains("if (helperWrapUpInjected && helperWrapUpForBudget) {"))
        val runner = File("src/main/java/com/openminis/app/agent/jobs/HelperRunner.kt").readText()
        assertTrue("child prompt states the budget", runner.contains("Your wall-clock budget is \${cfg.budgetMinutes} minutes"))
    }
}
