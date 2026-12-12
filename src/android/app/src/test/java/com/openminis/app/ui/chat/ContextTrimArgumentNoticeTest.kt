package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import com.openminis.app.data.ContextOffload
import com.openminis.app.data.ContextSizeMeter
import com.openminis.app.data.legacyPrunedArgumentNotice
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261125-37 step A] (iOS ContextTrimArgumentNoticeTests, 4c91c8ab3) A
 * trimmed argument is replayed as the neutral value `[omitted]`, its note on
 * the call's result - no notice in argument position for the model to copy
 * (INV-261125-OFFLOADARG) - and the newest call of each writing tool stays
 * whole as an example, frozen with the plan.
 */
class ContextTrimArgumentNoticeTest {

    private val omitted = ContextOffload.TRIMMED_ARGUMENT_VALUE

    private class FakeOffloader : ContextTrimPlanner.Offloader {
        override fun offload(content: String, toolId: String, toolName: String) = "/var/minis/offloads/tools/${toolName}_$toolId.txt"
    }

    private fun user(text: String) = LLMMessage(LLMMessage.Role.USER, text, contentParts = listOf(AgentContentPart.Text(text)), dbMessageId = "u")

    /** One iteration: a call of [tool] with [args] and a short result. */
    private fun call(i: Int, tool: String, vararg args: Pair<String, String>): List<LLMMessage> {
        val id = "call_$i"
        val input = JSONObject().put("tool_title", "step $i")
        args.forEach { (k, v) -> input.put(k, v) }
        return listOf(
            LLMMessage(LLMMessage.Role.ASSISTANT, "", contentParts = listOf(AgentContentPart.ToolUse(id, tool, input)), dbMessageId = "a$i"),
            LLMMessage(LLMMessage.Role.USER, "", contentParts = listOf(AgentContentPart.ToolResult(id, tool, "ok $i")), dbMessageId = "r$i"),
        )
    }

    private fun uses(list: List<LLMMessage>) = list.flatMap { it.contentParts.filterIsInstance<AgentContentPart.ToolUse>() }
    private fun results(list: List<LLMMessage>) = list.flatMap { it.contentParts.filterIsInstance<AgentContentPart.ToolResult>() }
    private fun use(list: List<LLMMessage>, id: String) = uses(list).first { it.id == id }
    private fun result(list: List<LLMMessage>, id: String) = results(list).first { it.id == id }

    private fun dump(list: List<LLMMessage>) = list.joinToString("\n") { m ->
        "${m.role}|${m.dbMessageId}|" + m.contentParts.joinToString(";") { p ->
            when (p) {
                is AgentContentPart.ToolUse -> "U:${p.id}:${p.input}"
                is AgentContentPart.ToolResult -> "R:${p.id}:${p.content}"
                is AgentContentPart.Text -> "T:${p.text}"
                else -> p.toString()
            }
        }
    }

    /** i0 file_write, i1 file_write, i2 shell_execute (all long), then three short recent reads. */
    private fun history(newestWrite: String = "b".repeat(2_500)) = listOf(user("写")) +
        call(0, "file_write", "path" to "/a", "content" to "a".repeat(2_500)) +
        call(1, "file_write", "path" to "/b", "content" to newestWrite) +
        call(2, "shell_execute", "command" to "c".repeat(2_500)) +
        (3 until 6).flatMap { call(it, "file_read", "path" to "/r$it") }

    private fun skeletonOf(h: List<LLMMessage>, keep: Set<String> = ContextTrimPlanner.intactExamples(h)) =
        ContextTrimPlanner.State(shrinkBefore = ContextTrimPlanner.iterations(h)[3].key, skeletonBefore = ContextTrimPlanner.iterations(h)[3].key, keepIntact = keep)

    @Test
    fun `no notice is replayed in argument position and the keys stay`() {
        val h = listOf(user("写")) + (0 until 6).flatMap { call(it, "subagent_task", "task" to "t".repeat(3_000), "label" to "x".repeat(400)) }
        val applied = ContextTrimPlanner.apply(h, skeletonOf(h, emptySet()), FakeOffloader())!!
        for (i in 0 until 3) {
            val u = use(applied, "call_$i")
            assertEquals(setOf("tool_title", "task", "label"), u.input.keys().asSequence().toSet())
            assertEquals(omitted, u.input.getString("task"))
            assertEquals(omitted, u.input.getString("label"))
            for (k in u.input.keys()) {
                val v = u.input.getString(k)
                for (bad in listOf("<system-reminder>", ContextOffload.SYSTEM_NOTICE_TAG, "Starts with", "CRITICAL", "NOT the real value")) {
                    assertFalse("`$k` carries no '$bad'", v.contains(bad))
                }
            }
        }
    }

    @Test
    fun `the note on the result names the key, the size and the saved path`() {
        val h = listOf(user("写")) + (0 until 6).flatMap { call(it, "shell_execute", "command" to "c".repeat(2_400)) }
        val applied = ContextTrimPlanner.apply(h, skeletonOf(h, emptySet()), FakeOffloader())!!
        assertEquals(
            "[Context note: this call's `command` (2400 chars), original saved at /var/minis/offloads/tools/args-shell_execute_call_0.txt" +
                " - left out of the context to save space; the call itself ran as shown below.]\nok 0",
            result(applied, "call_0").content,
        )
        // Same text as iOS argumentNoteLine, several keys joined, no path when none was saved.
        assertEquals(
            "[Context note: this call's `a` (10 chars); `b` (20 chars), original saved at /p - left out of the context to save space; " +
                "the call itself ran as shown below.]",
            ContextTrimPlanner.argumentNoteLine(listOf(ContextTrimPlanner.ArgumentNote("a", 10, null), ContextTrimPlanner.ArgumentNote("b", 20, "/p"))),
        )
        assertEquals("the recent tail keeps its result as it was", "ok 4", result(applied, "call_4").content)
    }

    @Test
    fun `the newest call of each kind stays whole, one per kind`() {
        val h = history()
        assertEquals(setOf("call_1", "call_2"), ContextTrimPlanner.intactExamples(h))
        val applied = ContextTrimPlanner.apply(h, skeletonOf(h), FakeOffloader())!!
        assertEquals("b".repeat(2_500), use(applied, "call_1").input.getString("content"))
        assertEquals("c".repeat(2_500), use(applied, "call_2").input.getString("command"))
        assertEquals("ok 1", result(applied, "call_1").content)
        assertEquals("the older call of the kind is shortened", omitted, use(applied, "call_0").input.getString("content"))
        // The plan chooses them itself and freezes them in its State.
        val measure: (List<LLMMessage>) -> Int = { ContextSizeMeter.estimateTokens(it) }
        val r = ContextTrimPlanner.plan(h, measure(h) / 3, ContextTrimPlanner.Options(stripReasoning = false), measure, FakeOffloader())
        assertEquals(setOf("call_1", "call_2"), r.state.keepIntact)
    }

    @Test
    fun `no example over the cap and never one that carries a notice`() {
        // The newest file_write is over the cap: no file_write example, and no fallback to an older one.
        val big = history(newestWrite = "b".repeat(ContextTrimPlanner.INTACT_EXAMPLE_MAX_CHARS + 1))
        assertEquals(setOf("call_2"), ContextTrimPlanner.intactExamples(big))
        // The newest one carries a notice (or the neutral value): the one before it is the example.
        for (v in listOf(legacyPrunedArgumentNotice(10, 40, "/var/minis/offloads/tools/x.txt"), omitted)) {
            assertEquals(setOf("call_0", "call_2"), ContextTrimPlanner.intactExamples(history(newestWrite = v)))
        }
    }

    @Test
    fun `the frozen plan re-applies byte-identically, also after the history grew`() {
        val h = history()
        val state = skeletonOf(h)
        val off = FakeOffloader()
        val once = dump(ContextTrimPlanner.apply(h, state, off)!!)
        assertEquals(once, dump(ContextTrimPlanner.apply(h, state, off)!!))
        // Later calls of the same kinds do not move the example until the next re-plan.
        val grown = h + call(6, "file_write", "path" to "/n", "content" to "n") + call(7, "shell_execute", "command" to "ls")
        val again = dump(ContextTrimPlanner.apply(grown, state, off)!!)
        assertTrue("the old part is unchanged", again.startsWith(once))
    }

    @Test
    fun `an older notice becomes the neutral value and its path moves to the note`() {
        val path = "/var/minis/offloads/tools/file_write_old1.txt"
        val h = listOf(user("写")) +
            call(0, "file_write", "path" to "/a", "content" to legacyPrunedArgumentNotice(900, 3_600, path)) +
            call(1, "file_write", "path" to "/b", "content" to ContextOffload.stub(900, 3_600, path)) +
            (2 until 5).flatMap { call(it, "file_read", "path" to "/r$it") }
        val its = ContextTrimPlanner.iterations(h)
        val applied = ContextTrimPlanner.apply(h, ContextTrimPlanner.State(shrinkBefore = its[2].key), FakeOffloader())!!
        for (id in listOf("call_0", "call_1")) {
            assertEquals(omitted, use(applied, id).input.getString("content"))
            assertTrue(result(applied, id).content.startsWith("[Context note: this call's `content` ("))
            assertTrue(result(applied, id).content.contains("original saved at $path - left out"))
        }
    }

    @Test
    fun `path 1 writes the neutral value and puts the note on the result`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("newInput.put(\"content\", ContextOffload.TRIMMED_ARGUMENT_VALUE)"))
        assertTrue(vm.contains("private fun noteOffloadedArgument(toolId: String, note: String, after: Int)"))
        assertTrue("a result stub keeps the note in front", vm.contains("ContextOffload.leadingArgumentNote(part.content)?.let { stub = it + \"\\n\" + stub }"))
        assertFalse("no notice is written into an argument any more", vm.contains("prunedArgumentNotice("))
        assertFalse(ProductionSources.read("data/ContextOffload.kt").contains("fun prunedArgumentNotice("))
    }

    @Test
    fun `a call that sends the neutral value is refused, only as the whole value`() {
        val args = { v: String -> JSONObject().put("content", v) }
        assertEquals("content", ContextOffload.placeholderArgumentKey("file_write", args(omitted)))
        assertEquals("content", ContextOffload.placeholderArgumentKey("memory_write", args("  $omitted\n")))
        assertNull(ContextOffload.placeholderArgumentKey("file_write", args("see $omitted above")))
        assertNull(ContextOffload.placeholderArgumentKey("file_edit", JSONObject().put("old_string", omitted).put("new_string", "x")))
    }
}
