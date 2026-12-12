package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [T-port-fold-tools] Port of iOS ToolFoldPlannerTests: which runs of tool
 * calls the chat folds into one "Ran N tools" row, and when.
 *
 * Block notation: T = succeeded tool, F = failed, C = cancelled, R = unfinished
 * (running / streaming), K = thinking, t = non-empty multi-line text, o =
 * non-empty ONE-line text, e = empty text, B = barrier (info / sub agent /
 * user_ask). Output: one "lo-hi:tools/failed/cancelled" per group, or "none".
 * Like the list, [show] runs markingNotes first.
 */
class ToolFoldPlannerTest {

    private fun parse(s: String): List<ToolFoldPlanner.Input> = s.map { c ->
        when (c) {
            'T' -> ToolFoldPlanner.Input.Tool(ToolFoldPlanner.ToolOutcome.SUCCEEDED)
            'F' -> ToolFoldPlanner.Input.Tool(ToolFoldPlanner.ToolOutcome.FAILED)
            'C' -> ToolFoldPlanner.Input.Tool(ToolFoldPlanner.ToolOutcome.CANCELLED)
            'R' -> ToolFoldPlanner.Input.Tool(ToolFoldPlanner.ToolOutcome.UNFINISHED)
            'K' -> ToolFoldPlanner.Input.Thinking
            't', 'o' -> ToolFoldPlanner.Input.Text(isEmpty = false)
            'e' -> ToolFoldPlanner.Input.Text(isEmpty = true)
            else -> ToolFoldPlanner.Input.Barrier
        }
    }

    /** [ended]: plan as a message whose turn is over (FEAT-261105-07); default: the running turn's. */
    private fun show(s: String, enabled: Boolean = true, horizon: Int = s.length, ended: Boolean = false): String {
        val chars = s.take(horizon)
        val inputs = ToolFoldPlanner.markingNotes(parse(chars)) { chars[it] == 'o' }
        val g = ToolFoldPlanner.plan(inputs, enabled, turnEnded = ended)
        if (g.isEmpty()) return "none"
        return g.joinToString(",") { "${it.range.first}-${it.range.last}:${it.toolCount}/${it.failedCount}/${it.cancelledCount}" }
    }

    private val cases = mapOf(
        "three" to ("TTTt" to "0-2:3/0/0"),
        "two" to ("TTt" to "0-1:2/0/0"),
        "one" to ("Tt" to "none"),
        "oneThink" to ("TKKt" to "none"),
        "leadText" to ("tTTTTt" to "1-4:4/0/0"),
        "interleaved" to ("KTKTTt" to "0-4:3/0/0"),
        "thinkOnly" to ("TKKTt" to "0-3:2/0/0"),
        "thinkMid" to ("TKTKTt" to "0-4:3/0/0"),
        "emptyMid" to ("TTeTt" to "0-3:3/0/0"),
        "infoMid" to ("TTBTTt" to "3-4:2/0/0"),
        "delegateSplit" to ("TTTBTTTt" to "4-6:3/0/0"),
        "noReply" to ("tTTTT" to "none"),
        "noReplyEmpty" to ("TTTe" to "none"),
        "running" to ("TTTRt" to "none"),
        "runningFirst" to ("RTTTt" to "1-3:3/0/0"),
        // [PAR-261101-04] A cancelled call ends the run and stays visible.
        "failCancel" to ("TFCTt" to "none"),
        "afterCancel" to ("CTTt" to "1-2:2/0/0"),
        "noteThenCancel" to ("TToCt" to "0-2:2/0/0"),
        "twoRuns" to ("TTTtTTTTt" to "0-2:3/0/0,4-7:4/0/0"),
        "trailingThink" to ("TTTKt" to "0-2:3/0/0"),
        "allThinking" to ("KKKt" to "none"),
        "noteExample" to ("ToTo" to "0-2:2/0/0"),
        "noteThenReply" to ("ToTt" to "0-2:2/0/0"),
        "notesLong" to ("ToToTTt" to "0-5:4/0/0"),
        "multiLineMid" to ("TTtTTt" to "0-1:2/0/0,3-4:2/0/0"),
        "noteLive" to ("TToR" to "0-2:2/0/0"),
        "noteNoReply" to ("TToTT" to "0-2:2/0/0"),
        "noteOneTool" to ("ToR" to "none"),
        "noteLead" to ("oTTt" to "1-2:2/0/0"),
        "noteBeforeBarrier" to ("TToBt" to "0-1:2/0/0"),
        "noteThink" to ("TKoTt" to "0-3:2/0/0"),
        "noteAfterSoftEnd" to ("TToTTR" to "0-2:2/0/0"),
        "leadThink" to ("KTTt" to "0-2:2/0/0"),
        "leadThinks" to ("KKeTTt" to "0-4:2/0/0"),
        "leadThinkAfterText" to ("tKTTt" to "1-3:2/0/0"),
        "leadThinkSecondRun" to ("TTtKTTt" to "0-1:2/0/0,3-5:2/0/0"),
        "leadThinkOneTool" to ("KTt" to "none"),
        "leadThinkNote" to ("KoTTt" to "2-3:2/0/0"),
        "leadThinkBarrier" to ("KBTTt" to "2-3:2/0/0"),
        "leadThinkRunning" to ("KRTTt" to "2-3:2/0/0"),
        // [FEAT-261105-07] sub agent cards between runs (the owner's PPT turn)
        "subagentTurn" to ("KTTTBTTBTTt" to "8-9:2/0/0"),
        "barrierThenOne" to ("TTBT" to "none"),
        "oneThenBarrier" to ("TBTB" to "none"),
        "endTrailingThink" to ("TTK" to "none"),
    )

    /**
     * [FEAT-261105-07] The same blocks once the turn is over, where that
     * changes the result (iOS FEAT-261105-06 `end_*`): every run of 2+
     * finished tools folds whole, whatever ends it. Every other case folds
     * as it does while the turn runs.
     */
    private val endedCases = mapOf(
        "subagentTurn" to "0-3:3/0/0,5-6:2/0/0,8-9:2/0/0",
        "infoMid" to "0-1:2/0/0,3-4:2/0/0",
        "delegateSplit" to "0-2:3/0/0,4-6:3/0/0",
        "noReply" to "1-4:4/0/0",
        "noReplyEmpty" to "0-2:3/0/0",
        "noteNoReply" to "0-4:4/0/0",
        "noteAfterSoftEnd" to "0-4:4/0/0",
        "running" to "0-2:3/0/0",
        "failCancel" to "0-1:2/1/0",
        "barrierThenOne" to "0-1:2/0/0",
        "endTrailingThink" to "0-1:2/0/0",
    )

    @Test
    fun `every iOS planner case gives the same groups`() {
        for ((name, c) in cases) assertEquals(name, c.second, show(c.first))
    }

    @Test
    fun `after the turn every run of two or more finished tools folds, whatever ends it`() {
        for ((name, c) in cases) {
            assertEquals("ended $name", endedCases[name] ?: c.second, show(c.first, ended = true))
        }
        // The real message path: a finished message folds the run before a
        // sub agent card; the same blocks still streaming do not.
        val a = tool(); val b = tool(); val sub = tool(name = "subagent_task"); val reply = text("Done.\nAll good.")
        val msg = ChatMessage(id = "m", role = "assistant", content = "", isStreaming = false, toolBlocks = listOf(a, b, sub, reply))
        assertEquals(listOf(listOf(a.id, b.id)), ToolFoldPlanner.foldedRuns(msg).map { it.memberIds })
        assertEquals(emptyList<Any>(), ToolFoldPlanner.foldedRuns(listOf(a, b, sub, reply), turnEnded = false))
    }

    @Test
    fun `threshold, setting off`() {
        assertEquals(2, ToolFoldPlanner.MINIMUM_TOOL_COUNT)
        assertEquals("none", show("TTTTt", enabled = false))
    }

    @Test
    fun `single line, line count and separator match iOS`() {
        assertTrue(ToolFoldPlanner.isSingleLine("  Now checking the logs.  \n"))
        assertFalse(ToolFoldPlanner.isSingleLine("line one\nline two"))
        assertTrue(ToolFoldPlanner.isSingleLine("\n\nOne line after blank lines\n\n"))
        assertTrue(ToolFoldPlanner.isSingleLine(""))
        assertEquals(0, ToolFoldPlanner.nonEmptyLineCount(""))
        assertEquals(1, ToolFoldPlanner.nonEmptyLineCount("Checking the logs now."))
        assertEquals(1, ToolFoldPlanner.nonEmptyLineCount("\n  \nOnly one line\n\n   \n"))
        assertEquals(2, ToolFoldPlanner.nonEmptyLineCount("First line\nSecond line"))
        assertEquals(2, ToolFoldPlanner.nonEmptyLineCount("First\n\n\n   \nSecond\n"))
        assertEquals(2, ToolFoldPlanner.nonEmptyLineCount("First\r\nSecond"))
        assertEquals(3, ToolFoldPlanner.nonEmptyLineCount("- a\n- b\n- c"))
        assertEquals(2, ToolFoldPlanner.SEPARATOR_MINIMUM_LINES)
        assertFalse(ToolFoldPlanner.isFoldSeparator(""))
        assertFalse(ToolFoldPlanner.isFoldSeparator("Now let me check the logs."))
        assertFalse(ToolFoldPlanner.isFoldSeparator("One line\n\n   \n"))
        assertTrue(ToolFoldPlanner.isFoldSeparator("Found it.\nThe config is wrong."))
        assertTrue(ToolFoldPlanner.isFoldSeparator(listOf("First block", "Second block").joinToString("\n")))
    }

    @Test
    fun `fold horizon and the step-by-step timing match iOS`() {
        val ids = listOf("a", "b", "c", "d", "e")
        assertEquals(0, ToolFoldPlanner.foldHorizon(ids, emptySet()))
        assertEquals(3, ToolFoldPlanner.foldHorizon(ids, setOf("c")))
        assertEquals(4, ToolFoldPlanner.foldHorizon(ids, setOf("b", "d")))
        assertEquals(0, ToolFoldPlanner.foldHorizon(ids, setOf("x")))
        assertEquals(2, ToolFoldPlanner.foldHorizon(ids, setOf("b", "x")))
        assertEquals("none", show("TTt", horizon = 0))
        assertEquals("none", show("TToR", horizon = 0))
        assertEquals("0-1:2/0/0", show("TTtR", horizon = 4))
        assertEquals("0-1:2/0/0", show("TTtTT", horizon = 4))
        assertEquals("0-1:2/0/0", show("TTtTTt", horizon = 4))
        assertEquals("0-1:2/0/0,3-4:2/0/0", show("TTtTTt"))
        assertEquals("none", show("TToTTo", horizon = 0))
        assertEquals("0-4:4/0/0", show("TToTTo"))
    }

    @Test
    fun `browse hold matches iOS, row lookup only when needed`() {
        var probed = 0
        fun hb(b: Boolean, f: Boolean, r: Boolean, shown: Boolean) =
            ToolFoldPlanner.holdsBack(b, f, r) { probed++; shown }
        assertFalse(hb(false, false, true, true))
        assertFalse(hb(true, true, true, true))
        assertTrue(hb(true, false, true, false))
        assertTrue(hb(true, false, false, true))
        assertFalse(hb(true, false, false, false))
        probed = 0
        hb(false, false, false, true); hb(true, true, false, true); hb(true, false, true, true)
        assertEquals(0, probed)
    }

    // --- AssistantBlock adapters and the live horizon ---------------------------

    private var n = 0
    private fun tool(status: ToolBlockStatus = ToolBlockStatus.SUCCESS, name: String = "shell_execute", ms: Long = 0) =
        AssistantBlock(id = "tu${n++}", kind = "tool_use", toolStatus = status, toolName = name, durationMs = ms)
    private fun text(s: String) = AssistantBlock(id = "x${n++}", kind = "text", content = s)
    private fun think() = AssistantBlock(id = "k${n++}", kind = "thinking", content = "hmm")

    @Test
    fun `block inputs - barriers, statuses and notes`() {
        assertEquals(ToolFoldPlanner.Input.Barrier, ToolFoldPlanner.input(AssistantBlock(id = "i", kind = "info")))
        assertEquals(ToolFoldPlanner.Input.Barrier, ToolFoldPlanner.input(tool(name = "subagent_task")))
        assertEquals(ToolFoldPlanner.Input.Barrier, ToolFoldPlanner.input(tool(name = "delegate_task")))
        assertEquals(ToolFoldPlanner.Input.Barrier, ToolFoldPlanner.input(tool(name = "user_ask")))
        assertEquals(ToolFoldPlanner.Input.Tool(ToolFoldPlanner.ToolOutcome.FAILED), ToolFoldPlanner.input(tool(ToolBlockStatus.TIMEOUT)))
        for (s in listOf(ToolBlockStatus.STREAMING, ToolBlockStatus.PENDING, ToolBlockStatus.RUNNING, null)) {
            assertEquals(ToolFoldPlanner.Input.Tool(ToolFoldPlanner.ToolOutcome.UNFINISHED), ToolFoldPlanner.input(tool(s ?: ToolBlockStatus.RUNNING).copy(toolStatus = s)))
        }
        assertEquals(ToolFoldPlanner.Input.Text(isEmpty = true), ToolFoldPlanner.input(text("  \n ")))
        val blocks = listOf(tool(), text("Now the logs."), tool(), text("Done.\nAll good."))
        assertEquals(ToolFoldPlanner.Input.Note, ToolFoldPlanner.inputs(blocks)[1])
        assertEquals(ToolFoldPlanner.Input.Text(isEmpty = false), ToolFoldPlanner.inputs(blocks)[3])
    }

    @Test
    fun `folded runs carry the first tool's call identity as key, members and summed time`() {
        val k = think()
        val a = tool(ms = 1200)
        val b = tool(ToolBlockStatus.FAILED, ms = 800)
        val reply = text("Done.\nAll good.")
        val runs = ToolFoldPlanner.foldedRuns(listOf(k, a, b, reply), turnEnded = true)
        assertEquals(1, runs.size)
        val r = runs[0]
        assertEquals(ToolFoldPlanner.callIdentity(a.toolName, a.toolArgs), r.key)
        assertEquals(a.id, r.firstToolId)
        assertEquals(k.id, r.firstBlockId)
        assertEquals(listOf(k.id, a.id, b.id), r.memberIds)
        assertEquals(2000L, r.durationMs)
        assertEquals(1, r.group.failedCount)
        // No recorded time at all: no duration.
        assertEquals(null, ToolFoldPlanner.foldedRuns(listOf(tool(), tool(), reply), turnEnded = true).single().durationMs)
    }

    @Test
    fun `live horizon - nothing folds while a reply streams or tools run, a long request end folds`() {
        val t1 = tool(); val t2 = tool()
        // Request 2 is a long reply that is still streaming (no tools yet).
        val long = text("Found it.\nThe config is wrong.")
        assertEquals(0, ToolFoldPlanner.liveHorizon(listOf(t1, t2, long)))
        // It called a tool whose arguments are still streaming: not ended.
        val r = tool(ToolBlockStatus.STREAMING)
        assertEquals(0, ToolFoldPlanner.liveHorizon(listOf(t1, t2, long, r)))
        // Its arguments are complete (the tool runs): that request ended.
        val running = r.copy(toolStatus = ToolBlockStatus.RUNNING)
        assertEquals(4, ToolFoldPlanner.liveHorizon(listOf(t1, t2, long, running)))
        // A one-line remark is no separator.
        assertEquals(0, ToolFoldPlanner.liveHorizon(listOf(t1, t2, text("Next."), running)))
        // A later request started: the earlier long request is ended for sure.
        val t3 = running.copy(toolStatus = ToolBlockStatus.SUCCESS)
        val next = text("Checking")
        assertEquals(4, ToolFoldPlanner.liveHorizon(listOf(t1, t2, long, t3, next)))
        // [PAR-261117-01] A running message is no longer planned up to that
        // horizon: a run that is over folds at once (ToolFoldLiveTest), so the
        // second run folds with the reply's second line, as when it has ended.
        val msg = ChatMessage(id = "m", role = "assistant", content = "", isStreaming = true, toolBlocks = listOf(t1, t2, long, t3, tool(), text("Done.\nOk.")))
        assertEquals(2, ToolFoldPlanner.foldedRuns(msg).size)
        assertEquals(2, ToolFoldPlanner.foldedRuns(msg.copy(isStreaming = false)).size)
    }

    // --- Rows ------------------------------------------------------------------

    private fun rowsFor(m: ChatMessage) = buildFlatChatItems(listOf(m))

    @Test
    fun `a folded run becomes one group row where its first member was, members back when expanded`() {
        val k = think(); val a = tool(ms = 1000); val b = tool(ms = 2000); val reply = text("Done.\nAll good.")
        val m = ChatMessage(id = "m", role = "assistant", content = "", toolBlocks = listOf(k, a, b, reply))
        val rows = rowsFor(m)
        val runs = mapOf("m" to ToolFoldPlanner.foldedRuns(m.toolBlocks, turnEnded = true))
        val group = "toolgroup:m:${runs.getValue("m").single().key}"
        val folded = applyToolFolds(rows, runs, emptySet())
        val keys = folded.map { it.key }
        assertTrue(keys.toString(), group in keys)
        assertFalse("thinking:m:${k.id}" in keys || "tool:m:${a.id}" in keys || "tool:m:${b.id}" in keys)
        assertTrue(keys.any { it.startsWith("mdblock:m:${reply.id}") })
        assertEquals(keys.indexOf(group), rows.indexOfFirst { it.key == "thinking:m:${k.id}" })
        val g = folded.filterIsInstance<FlatChatItem.AssistantToolGroup>().single()
        assertEquals(2, g.toolCount); assertEquals(3000L, g.durationMs); assertFalse(g.expanded)

        val open = applyToolFolds(rows, runs, setOf(runs.getValue("m").single().key)).map { it.key }
        val gi = open.indexOf(group)
        assertEquals(listOf("thinking:m:${k.id}", "tool:m:${a.id}", "tool:m:${b.id}"), open.subList(gi + 1, gi + 4))
        // Nothing to fold: the same list instance.
        assertSame(rows, applyToolFolds(rows, emptyMap(), emptySet()))
    }

    @Test
    fun `controller - off passes through, toggles, and holds a new fold while browsing`() {
        val a = tool(); val b = tool(); val reply = text("Done.\nAll good.")
        val m = ChatMessage(id = "m", role = "assistant", content = "", toolBlocks = listOf(a, b, reply))
        val rows = rowsFor(m)
        val c = ToolFoldController()
        assertSame(rows, c.fold(rows, listOf(m), emptyList()))
        val shownUnfolded = ToolFoldController().apply { enabled = true; browsing = true }
        // A fresh controller has shown nothing: a just-opened chat folds at once.
        assertTrue(shownUnfolded.fold(rows, listOf(m), emptyList()).any { it is FlatChatItem.AssistantToolGroup })

        val d = ToolFoldController().apply { enabled = true }
        // While the task runs its rows are shown unfolded: the reply has one
        // line so far ([PAR-261117-01] its second line would fold the run)...
        val live = m.copy(isStreaming = true, toolBlocks = listOf(a, b, text("Done.")))
        assertFalse(d.fold(rowsFor(live), listOf(live), listOf(live)).any { it is FlatChatItem.AssistantToolGroup })
        // ...the task ends while the user is scrolled up: held, still rows.
        d.browsing = true
        assertFalse(d.fold(rows, listOf(m), emptyList()).any { it is FlatChatItem.AssistantToolGroup })
        // Back at the bottom: it folds, and stays folded when they scroll up again.
        d.browsing = false
        assertTrue(d.fold(rows, listOf(m), emptyList()).any { it is FlatChatItem.AssistantToolGroup })
        d.browsing = true
        assertTrue(d.fold(rows, listOf(m), emptyList()).any { it is FlatChatItem.AssistantToolGroup })
        // A tap opens it in place and ticks `changes`.
        val before = d.changes.value
        d.toggle(ToolFoldPlanner.callIdentity(a.toolName, a.toolArgs))
        assertTrue(d.changes.value > before)
        assertTrue(d.fold(rows, listOf(m), emptyList()).any { it.key == "tool:m:${a.id}" })
    }

    @Test
    fun `a running task folds its finished requests - the live copy is checked, not the empty stored one`() {
        // [T-fold-live-turn] During a turn the stored message has no tool blocks
        // (they stream into the overlay); the fold used to test the stored copy's
        // block count first, so a running task never folded until it ended.
        val a = tool(); val b = tool()
        val sep = text((1..ToolFoldPlanner.SEPARATOR_MINIMUM_LINES + 1).joinToString("\n") { "line $it" })
        val c = tool()
        val stored = ChatMessage(id = "m", role = "assistant", content = "", toolBlocks = emptyList(), isStreaming = true)
        val live = stored.copy(toolBlocks = listOf(a, b, sep, c))
        val d = ToolFoldController().apply { enabled = true }
        val out = d.fold(rowsFor(live), listOf(stored), listOf(live))
        assertTrue(out.map { it.key }.toString(), out.any { it is FlatChatItem.AssistantToolGroup && it.runKey == ToolFoldPlanner.callIdentity(a.toolName, a.toolArgs) })
    }

    // --- [PAR-261101-04] The expanded-state key ------------------------------

    private fun call(args: String) =
        AssistantBlock(id = "tu${n++}", kind = "tool_use", toolStatus = ToolBlockStatus.SUCCESS, toolName = "shell_execute", toolArgs = args)

    @Test
    fun `the input hash is FNV-1a over sorted keys`() {
        val a = ToolFoldPlanner.normalizedInputHash("""{"command":"ls -la","tool_title":"List"}""")
        val b = ToolFoldPlanner.normalizedInputHash("""{"tool_title":"List",  "command": "ls -la"}""")
        val c = ToolFoldPlanner.normalizedInputHash("""{"command":"ls -l","tool_title":"List"}""")
        assertEquals(a, b)
        assertFalse(a == c)
        assertEquals("nested objects too",
            ToolFoldPlanner.normalizedInputHash("""{"a":{"x":1,"y":[{"p":1,"q":2}]}}"""),
            ToolFoldPlanner.normalizedInputHash("""{"a":{"y":[{"q":2,"p":1}],"x":1}}"""))
        // The published FNV-1a 64 test value, and iOS's ToolFoldPlannerTests.
        assertEquals("af63dc4c8601ec8c", ToolFoldPlanner.normalizedInputHash("a"))
        assertEquals("not JSON: the raw text", ToolFoldPlanner.normalizedInputHash("{broken"), ToolFoldPlanner.normalizedInputHash("{broken"))
        assertEquals(16, ToolFoldPlanner.normalizedInputHash("").length)
    }

    @Test
    fun `numbering tells two runs of one call apart, across messages`() {
        val reply = text("Done.\nAll good.")
        val one = ToolFoldPlanner.foldedRuns(listOf(call("{}"), call("{}"), reply), turnEnded = true)
        val two = ToolFoldPlanner.foldedRuns(listOf(call("{}"), call("{}"), reply), turnEnded = true)
        val seen = HashMap<String, Int>()
        val first = ToolFoldPlanner.numbered(one, seen).single().key
        val second = ToolFoldPlanner.numbered(two, seen).single().key
        assertEquals(one.single().key, first)
        assertEquals("${one.single().key}#2", second)
    }

    @Test
    fun `an opened group stays open when a re-run sends the same call under a new id`() {
        val reply = text("Done.\nAll good.")
        val before = ChatMessage(id = "m", role = "assistant", content = "", toolBlocks = listOf(call("""{"a":1}"""), call("{}"), reply))
        val d = ToolFoldController().apply { enabled = true }
        val folded = d.fold(rowsFor(before), listOf(before), emptyList())
        val key = folded.filterIsInstance<FlatChatItem.AssistantToolGroup>().single().runKey
        d.toggle(key)
        // The same calls again, with new block ids.
        val after = before.copy(toolBlocks = listOf(call("""{"a":1}"""), call("{}"), reply))
        val out = d.fold(rowsFor(after), listOf(after), emptyList())
        assertTrue(out.filterIsInstance<FlatChatItem.AssistantToolGroup>().single().expanded)
        assertTrue(out.any { it.key == "tool:m:${after.toolBlocks[0].id}" })
    }

    @Test
    fun `search still finds the numbered run of a block`() {
        val reply = text("Done.\nAll good.")
        val m1 = ChatMessage(id = "m1", role = "assistant", content = "", toolBlocks = listOf(call("{}"), call("{}"), reply))
        val m2 = ChatMessage(id = "m2", role = "assistant", content = "", toolBlocks = listOf(call("{}"), call("{}"), reply))
        val d = ToolFoldController().apply { enabled = true }
        val out = d.fold(rowsFor(m1) + rowsFor(m2), listOf(m1, m2), emptyList())
        val groups = out.filterIsInstance<FlatChatItem.AssistantToolGroup>()
        assertEquals(2, groups.map { it.runKey }.toSet().size)
        assertEquals(groups[1].runKey, d.runKeyContaining("m2", m2.toolBlocks[0].id))
    }

    // --- Wiring ----------------------------------------------------------------

    @Test
    fun `the chat list folds its rows, renders and toggles the group row`() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains("flatItems = toolFold.fold("))
        assertTrue(screen.contains("toolFold.changes,"))
        // [T-user-ask-resolved-expand] The tap also anchors the row's top first (ToggleAnchorTest).
        val tap = screen.substringAfter("is FlatChatItem.AssistantToolGroup -> ToolGroupRow(item) {").substringBefore("\n                            }")
        assertTrue(tap.contains("toolFold.toggle(item.runKey)"))
        assertTrue(screen.contains("snapshotFlow { userScrolledAway }.collect { toolFold.browsing = it }"))
        assertTrue(screen.contains("com.openminis.app.ui.settings.KEY_FOLD_TOOLS, com.openminis.app.ui.settings.FOLD_TOOLS_DEFAULT,"))
        assertTrue(screen.contains("sp.getBoolean(key, com.openminis.app.ui.settings.FOLD_TOOLS_DEFAULT)"))
        assertFalse(screen.contains("KEY_FOLD_TOOLS, false"))
    }

    @Test
    fun `the setting is on by default, in Appearance and the config registry`() {
        // [PAR-261022-05] Every read site goes through one default, so an
        // untouched install folds while a stored false is kept.
        assertTrue(com.openminis.app.ui.settings.FOLD_TOOLS_DEFAULT)
        val app = ProductionSources.read("ui/settings/AppearanceScreen.kt")
        assertTrue(app.contains("const val KEY_FOLD_TOOLS = \"fold_consecutive_tools\""))
        assertTrue(app.contains("mutableStateOf(prefs.getBoolean(KEY_FOLD_TOOLS, FOLD_TOOLS_DEFAULT))"))
        val reg = ProductionSources.read("config/ConfigBuiltins.kt")
        val entry = reg.substringAfter("path = \"chat.foldTools\"").substringBefore(")")
        assertTrue(entry.contains("key = com.openminis.app.ui.settings.KEY_FOLD_TOOLS"))
        assertTrue(entry.contains("defaultValue = com.openminis.app.ui.settings.FOLD_TOOLS_DEFAULT"))
    }

    @Test
    fun `every locale has the fold strings`() {
        val res = File(ProductionSources.mainRoot()!!, "../../../../res")
        val locales = listOf("values", "values-de", "values-es", "values-fil", "values-fr", "values-hr", "values-in", "values-ja",
            "values-ko", "values-ms", "values-pl", "values-pt-rBR", "values-ro", "values-ru", "values-th", "values-tr", "values-zh", "values-zh-rTW")
        val keys = listOf("tool_fold_setting_title", "tool_fold_section", "tool_fold_setting_footer", "tool_fold_ran_n_tools",
            "tool_fold_n_failed", "tool_fold_n_cancelled", "tool_fold_expand_hint", "tool_fold_collapse_hint")
        for (l in locales) {
            val f = File(res, "$l/strings_tool_fold.xml")
            assertTrue("missing ${f.path}", f.isFile)
            val text = f.readText()
            for (k in keys) assertTrue("$l lacks $k", text.contains("name=\"$k\""))
            assertTrue("$l count placeholder", text.contains("%1\$d"))
        }
        assertFalse(File(res, "values/strings_tool_fold.xml").readText().lowercase().contains("default"))
    }
}
