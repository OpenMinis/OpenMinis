package com.openminis.app.ui.chat

import com.openminis.app.agent.jobs.AgentCallback
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PAR-261117-01] The sub agent pill (iOS FEAT-261116-10). */
class SubAgentPillTest {
    private fun agent(id: String, started: Long, active: Long = started, turn: Int = 0, tool: String? = null) =
        SubAgentPillModel.Agent(jobId = id, title = "T-$id", startedAtMs = started, lastActivityMs = active, turn = turn, tool = tool)

    @Test fun `most recently active first`() {
        val list = listOf(agent("a", 10, 50), agent("b", 20, 90), agent("c", 30, 50))
        assertEquals(listOf("b", "c", "a"), SubAgentPillModel.ordered(list).map { it.jobId })
    }

    @Test fun `the clock reads like the countdown pill's`() {
        assertEquals("00:07", SubAgentPillModel.clock(7_900))
        assertEquals("12:45", SubAgentPillModel.clock(765_000))
        assertEquals("59:59", SubAgentPillModel.clock(3_599_000))
        assertEquals("1h 5m", SubAgentPillModel.clock(3_900_000))
        assertEquals("00:00", SubAgentPillModel.clock(-5))
    }

    @Test fun `the step is the turn and the tool, either alone, or nothing`() {
        val label: (Int) -> String = { "Turn $it" }
        assertEquals("Turn 3 · shell_execute", SubAgentPillModel.stepText(3, "shell_execute", label))
        assertEquals("Turn 3", SubAgentPillModel.stepText(3, null, label))
        assertEquals("shell_execute", SubAgentPillModel.stepText(0, "shell_execute", label))
        assertEquals("Turn 2", SubAgentPillModel.stepText(2, "thinking", label))
        assertNull(SubAgentPillModel.stepText(0, " ", label))
    }

    @Test fun `the pill shows the turn beside the clock with one sub agent only, never the tool`() {
        val label: (Int) -> String = { "Turn $it" }
        assertEquals("Turn 3", SubAgentPillModel.summaryTurn(1, 3, label))
        assertNull(SubAgentPillModel.summaryTurn(1, 0, label))
        assertNull(SubAgentPillModel.summaryTurn(3, 3, label))
        val pill = File("src/main/java/com/openminis/app/ui/chat/SubAgentPill.kt").readText()
        val face = pill.substringAfter("private fun PillFace(").substringBefore("private fun BreathingRing(")
        assertTrue(pill.contains("SubAgentPillModel.summaryTurn(agents.size, first.turn)"))
        assertTrue(face.contains("SubAgentPillModel.turnWidthTemplate(turn)"))
        // Nothing takes turns in the pill any more, and nothing in it is cut to a width.
        assertTrue(!face.contains("AnimatedContent") && !face.contains("TextOverflow.Ellipsis"))
        assertTrue(!pill.substringBefore("private fun PillFace(").substringAfter("internal fun SubAgentPill(").contains("stepText"))
    }

    @Test fun `the turn holds the room of two digits so the pill keeps its width`() {
        assertEquals("Turn 00", SubAgentPillModel.turnWidthTemplate("Turn 3"))
        assertEquals("Turn 00", SubAgentPillModel.turnWidthTemplate("Turn 9"))
        assertEquals("Turn 00", SubAgentPillModel.turnWidthTemplate("Turn 10"))
        assertEquals("Turn 00", SubAgentPillModel.turnWidthTemplate("Turn 99"))
        assertEquals("Turn 000", SubAgentPillModel.turnWidthTemplate("Turn 100"))
        assertEquals("第 00 轮", SubAgentPillModel.turnWidthTemplate("第 3 轮"))
    }

    @Test fun `the count shows with more than one, and the tap goes to the card or the list`() {
        assertNull(SubAgentPillModel.countBadge(1))
        assertEquals("3", SubAgentPillModel.countBadge(3))
        assertEquals(SubAgentPillModel.Tap.Nothing, SubAgentPillModel.tapAction(emptyList()))
        assertEquals(SubAgentPillModel.Tap.Jump("a"), SubAgentPillModel.tapAction(listOf(agent("a", 1))))
        assertEquals(SubAgentPillModel.Tap.List, SubAgentPillModel.tapAction(listOf(agent("a", 1), agent("b", 2))))
    }

    private fun callback(id: String, job: String, kind: AgentCallback.Kind): FlatChatItem.AgentCallbackCard {
        val cb = AgentCallback(kind = kind, jobId = job, childSessionId = "c", title = "t", status = "running", body = "b")
        return FlatChatItem.AgentCallbackCard(ChatMessage(id = id, role = "user", content = cb.xml), cb)
    }

    private fun toolRow(messageId: String, blockId: String): FlatChatItem.AssistantToolUse {
        val block = AssistantBlock(id = blockId, kind = "tool_use", toolName = "delegate_task")
        return FlatChatItem.AssistantToolUse(messageId = messageId, block = block, allToolBlocks = listOf(block))
    }

    @Test fun `a tap lands on the newest progress card, else the delegate block, else any callback`() {
        val rows = listOf(
            toolRow("m1", "tool-1"),
            callback("p1", "job-1", AgentCallback.Kind.PROGRESS),
            callback("p2", "job-2", AgentCallback.Kind.PROGRESS),
            callback("p3", "job-1", AgentCallback.Kind.PROGRESS),
        )
        assertEquals("callback:p3", SubAgentJump.targetKey(rows, "job-1", "tool-1"))
        assertEquals("tool:m1:tool-1", SubAgentJump.targetKey(rows.take(1), "job-1", "tool-1"))
        assertEquals("tool:m1:tool-1", SubAgentJump.targetKey(rows, "job-3", "tool-1"))
        assertNull(SubAgentJump.targetKey(rows, "job-3", null))
        assertNull(SubAgentJump.targetKey(rows, "job-3", "tool-9"))
    }

    @Test fun `wiring - the pill row replaces the lone countdown pill and jumps through the list's own landing`() {
        val dir = File("src/main/java/com/openminis/app/ui/chat")
        val screen = File(dir, "ChatScreen.kt").readText()
        assertTrue(screen.contains("TopPillRow("))
        assertTrue(screen.contains("onJumpToRow = { chatSearch.jumpToRow(it) }"))
        val pill = File(dir, "SubAgentPill.kt").readText()
        assertTrue(pill.contains("ScheduledTaskPill(currentSessionId = currentSessionId, inRow = true)"))
        assertTrue(pill.contains("it.state == AgentJobState.RUNNING"))
        assertTrue(pill.contains("SubAgentPillModel.tapAction(agents)"))
        assertTrue(pill.contains("ModalBottomSheet("))
        for (suffix in listOf("", "-zh", "-zh-rTW")) {
            val strings = File("src/main/res/values$suffix/strings.xml").readText()
            for (name in listOf("sub_agent_pill_a11y_title", "sub_agent_pill_list_title", "sub_agent_pill_list_empty")) {
                assertTrue("$name in values$suffix", strings.contains("name=\"$name\""))
            }
        }
    }
}

/** [PAR-261117-01] A sub agent's progress reports fold to the newest (iOS ProgressFoldRules). */
class ProgressFoldTest {
    private fun p(id: String, job: String) = ProgressFoldRules.Row(id, progressJob = job)
    private fun end(id: String, job: String) = ProgressFoldRules.Row(id, endsJob = job)
    private fun other(id: String) = ProgressFoldRules.Row(id)

    @Test fun `the newest report of a run stands for the earlier ones`() {
        val plan = ProgressFoldRules.plan(listOf(p("1", "a"), other("x"), p("2", "a"), p("3", "a")), emptySet())
        assertEquals(setOf("1", "2"), plan.hidden)
        assertEquals(mapOf("3" to ProgressFoldRules.Fold("a", 2, false)), plan.folds)
    }

    @Test fun `unfolded, nothing is hidden and the newest card offers to hide them`() {
        val plan = ProgressFoldRules.plan(listOf(p("1", "a"), p("2", "a")), setOf("a"))
        assertEquals(emptySet<String>(), plan.hidden)
        assertEquals(ProgressFoldRules.Fold("a", 1, true), plan.folds["2"])
    }

    @Test fun `a single report is not a fold, jobs fold apart, and the final callback always shows`() {
        val rows = listOf(p("1", "a"), p("2", "b"), p("3", "a"), end("4", "a"), p("5", "b"), p("6", "a"))
        val plan = ProgressFoldRules.plan(rows, emptySet())
        // Job a: the run 1,3 ended by 4 folds; its later report 6 is a new run of one.
        assertEquals(setOf("1", "2"), plan.hidden)
        assertEquals(setOf("3", "5"), plan.folds.keys)
        assertTrue("4" !in plan.hidden && "6" !in plan.hidden)
    }

    private fun card(id: String, job: String, kind: AgentCallback.Kind): FlatChatItem.AgentCallbackCard {
        val cb = AgentCallback(kind = kind, jobId = job, childSessionId = "c", title = "t", status = "running", body = "b")
        return FlatChatItem.AgentCallbackCard(ChatMessage(id = id, role = "user", content = cb.xml), cb)
    }

    @Test fun `the list leaves the earlier reports out, with tool folding off too, and a toggle brings them back`() {
        val rows = listOf(card("1", "a", AgentCallback.Kind.PROGRESS), card("2", "a", AgentCallback.Kind.PROGRESS), card("3", "a", AgentCallback.Kind.PROGRESS))
        val c = ToolFoldController()
        assertEquals(listOf("callback:3"), c.fold(rows, emptyList(), emptyList()).map { it.key })
        assertEquals(2, c.progress.folds.getValue("callback:3").earlier)
        val before = c.changes.value
        c.progress.toggle("a")
        assertTrue(c.changes.value > before)
        assertEquals(3, c.fold(rows, emptyList(), emptyList()).size)
        assertTrue(c.progress.folds.getValue("callback:3").expanded)
        // A chat with no progress report is passed through as it is.
        val plain = listOf(card("9", "z", AgentCallback.Kind.FINISHED))
        assertEquals(plain, ToolFoldController().fold(plain, emptyList(), emptyList()))
    }

    @Test fun `the model is told reports are not needed to follow a sub agent`() {
        val tools = File("src/main/java/com/openminis/app/tools/AgentTools.kt").readText()
        assertTrue(tools.contains("(default, recommended): final result only"))
        assertTrue(tools.contains("not recommended: each report is a new turn and a new card in the chat"))
    }

    // ── [PERF-261119-04] the ring breathes on the shared clock ──

    @Test fun `the ring's breath runs 0_25 to 0_9 and back, and is still with animations off`() {
        val ms = 1_000_000L
        assertEquals(0.6f, SubAgentPillModel.ringAlpha(null), 0f)
        assertEquals(0.25f, SubAgentPillModel.ringAlpha(0L), 0.001f)
        assertEquals(0.9f, SubAgentPillModel.ringAlpha(1100 * ms), 0.001f)
        assertEquals(0.25f, SubAgentPillModel.ringAlpha(2200 * ms), 0.001f)
        assertEquals(SubAgentPillModel.ringAlpha(550 * ms), SubAgentPillModel.ringAlpha(1650 * ms), 0.001f)
        for (t in 0..2200 step 50) assertTrue(SubAgentPillModel.ringAlpha(t * ms) in 0.25f..0.9f)
    }

    @Test fun `source - no animation in the app runs its own frame-rate transition`() {
        // A private InfiniteTransition asks for every vsync and nothing can
        // throttle it; decorative motion reads DecorativeClock in a draw or
        // layer lambda instead (ui/components/DecorativeAnimation.kt).
        val offenders = com.openminis.app.ProductionSources.allKotlinFiles().filter { f ->
            f.readLines().any { line ->
                val code = line.trim()
                !code.startsWith("//") && !code.startsWith("*") && !code.startsWith("/*") && code.contains("rememberInfiniteTransition(")
            }
        }.map { it.name }
        assertEquals(emptyList<String>(), offenders)
        val pill = com.openminis.app.ProductionSources.read("ui/chat/SubAgentPill.kt")
        assertTrue(pill.contains("Canvas(modifier = Modifier.size(26.dp).animationLayer())"))
        assertTrue(pill.contains("SubAgentPillModel.ringAlpha(tick?.value)"))
    }
}
