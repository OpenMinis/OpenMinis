package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import com.openminis.app.ui.chat.voice.capsuleModelLabel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261104-15] Replies are read aloud per turn from the view model, not
 * from the voice panel; [FIX-261104-09] the capsule names the picked voice.
 */
class ReplyReadAloudFollowerTest {

    private class Fake : ReplyReader {
        val calls = mutableListOf<String>()
        override fun appendText(chunk: String) { calls += "text:$chunk" }
        override fun flush() { calls += "flush" }
        override fun speakQueued(text: String) { calls += "say:$text" }
        override fun stop() { calls += "stop" }
    }

    private fun delta(text: String, tools: List<AssistantBlock> = emptyList()) =
        StreamingDelta(content = text, toolBlocks = tools, isAwaitingModelResponse = false)

    private val canonical = mutableMapOf<String, String>()
    private val reader = Fake()
    private val follower = ReplyReadAloudFollower(reader, { canonical[it] })

    @Test
    fun `history is never read - nothing streams, nothing is said`() {
        follower.onUpdate(emptyMap(), streaming = false)
        assertEquals(emptyList<String>(), reader.calls)
    }

    @Test
    fun `a turn is read as it streams and its tail flushes at the end`() {
        follower.onUpdate(mapOf("a" to delta("")), streaming = true)
        follower.onUpdate(mapOf("a" to delta("Hello. Wor")), streaming = true)
        follower.onUpdate(mapOf("a" to delta("Hello. World.")), streaming = true)
        canonical["a"] = "Hello. World. Bye"
        follower.onUpdate(emptyMap(), streaming = false)
        assertEquals(listOf("stop", "text:Hello. Wor", "text:ld.", "text: Bye", "flush"), reader.calls)
    }

    @Test
    fun `two bubbles in one turn - the second does not stop or cut the first`() {
        follower.onUpdate(mapOf("a" to delta("First part.")), streaming = true)
        canonical["a"] = "First part. Its tail"
        // The first bubble is sealed and a new one starts in the same turn.
        follower.onUpdate(mapOf("b" to delta("Second.")), streaming = true)
        assertEquals(
            listOf("stop", "text:First part.", "text: Its tail", "flush", "text:Second."),
            reader.calls,
        )
        assertEquals(1, reader.calls.count { it == "stop" })
    }

    @Test
    fun `a new turn stops what is left of the previous one, once`() {
        follower.onUpdate(mapOf("a" to delta("One.")), streaming = true)
        canonical["a"] = "One."
        follower.onUpdate(emptyMap(), streaming = false)
        follower.onUpdate(mapOf("b" to delta("Two.")), streaming = true)
        follower.onUpdate(mapOf("b" to delta("Two. More.")), streaming = true)
        assertEquals(
            listOf("stop", "text:One.", "flush", "stop", "text:Two.", "text: More."),
            reader.calls,
        )
    }

    @Test
    fun `a tool call flushes the text before it, then is announced, once`() {
        val args = """{"command":"ls","tool_title":"List files"}"""
        val tool = AssistantBlock(id = "t1", kind = "tool_use", toolName = "shell_execute", toolStatus = ToolBlockStatus.PENDING, toolTitle = "List files", toolArgs = args)
        follower.onUpdate(mapOf("a" to delta("Let me check")), streaming = true)
        follower.onUpdate(mapOf("a" to delta("Let me check", listOf(tool))), streaming = true)
        follower.onUpdate(mapOf("a" to delta("Let me check", listOf(tool.copy(toolStatus = ToolBlockStatus.RUNNING)))), streaming = true)
        assertEquals(listOf("stop", "text:Let me check", "flush", "say:Executing script: List files"), reader.calls)
    }

    @Test
    fun `thinking blocks are never announced`() {
        val thinking = AssistantBlock(id = "th", kind = "thinking", toolStatus = ToolBlockStatus.SUCCESS, toolTitle = "Thinking")
        follower.onUpdate(mapOf("a" to delta("Hi.", listOf(thinking))), streaming = true)
        assertFalse(reader.calls.any { it.startsWith("say:") })
    }

    @Test
    fun `no model title - a Chinese UI hears a Chinese cue with the argument fallback`() {
        val zh = Fake()
        val f = ReplyReadAloudFollower(zh, { null }, uiChinese = { true })
        val placeholder = AssistantBlock(id = "t1", kind = "tool_use", toolName = "shell_execute", toolStatus = ToolBlockStatus.PENDING, toolTitle = "Execute Shell", toolArgs = """{"command":"df -h"}""")
        val noTitle = AssistantBlock(id = "t2", kind = "tool_use", toolName = "memory_write", toolStatus = ToolBlockStatus.PENDING, toolTitle = "Write Memory", toolArgs = "{}")
        f.onUpdate(mapOf("a" to delta("", listOf(placeholder, noTitle))), streaming = true)
        assertEquals(listOf("say:正在执行脚本:df -h", "say:正在执行:memory_write"), zh.calls.filter { it.startsWith("say:") })
    }

    @Test
    fun `reading lives in the view model, the panel only toggles`() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertFalse(screen.contains("replyTts"))
        assertTrue(screen.contains("LaunchedEffect(viewModel) { viewModel.startReplyReadAloud(context) }"))
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val start = vm.substringAfter("internal fun startReplyReadAloud(context: Context) {").substringBefore("\n    override fun onCleared()")
        assertTrue(start.contains("if (replyReadAloudJob != null) return"))
        assertTrue(start.contains("combine(state.isEnabled, state.isMuted) { on, muted -> on && !muted }"))
        assertTrue(start.contains("follower.onUpdate(stream, streaming)"))
        // One shared player: two chats never read over each other.
        assertTrue(start.contains("val player = ReplyReadAloudHub.player(app)"))
        assertFalse(vm.contains("ReadAloudPlayer(app)"))
        val cleared = vm.substringAfter("override fun onCleared() {").take(300)
        assertTrue(cleared.contains("replyReadAloudJob?.cancel()"))
        assertFalse(cleared.contains("shutdown()"))
    }

    @Test
    fun `capsule names the picked voice when idle, the speaking one while reading`() {
        assertEquals("Xiaochen", capsuleModelLabel(false, "System TTS", "Xiaochen", null, "System"))
        assertEquals("System TTS", capsuleModelLabel(true, "System TTS", "Xiaochen", null, "System"))
        assertEquals("Xiaochen", capsuleModelLabel(true, null, "Xiaochen", null, "System"))
        assertEquals("Tingting", capsuleModelLabel(false, "Xiaochen", null, "Tingting", "System"))
        assertEquals("System", capsuleModelLabel(false, null, null, null, "System"))
    }

    // ── [FIX-261104-16] tool announcements wait for the arguments ─────────

    private fun tool(status: ToolBlockStatus, args: String = "", title: String = "Execute Shell", id: String = "t1", name: String = "shell_execute") =
        AssistantBlock(id = id, kind = "tool_use", toolName = name, toolStatus = status, toolTitle = title, toolArgs = args)

    @Test
    fun `a tool is not announced at ToolUseStart, only once its arguments are in, with the model's title`() {
        follower.onUpdate(mapOf("a" to delta("Let me look.", listOf(tool(ToolBlockStatus.STREAMING)))), streaming = true)
        assertFalse("nothing announced while the args stream", reader.calls.any { it.startsWith("say:") })
        val args = """{"command":"ls -la","tool_title":"列出下载目录"}"""
        follower.onUpdate(mapOf("a" to delta("Let me look.", listOf(tool(ToolBlockStatus.PENDING, args, "列出下载目录")))), streaming = true)
        follower.onUpdate(mapOf("a" to delta("Let me look.", listOf(tool(ToolBlockStatus.RUNNING, args, "列出下载目录")))), streaming = true)
        assertEquals(listOf("say:正在执行脚本:列出下载目录"), reader.calls.filter { it.startsWith("say:") })
        // The text before the tool is flushed before the announcement.
        assertTrue(reader.calls.indexOf("flush") < reader.calls.indexOf("say:正在执行脚本:列出下载目录"))
    }

    @Test
    fun `the placeholder title is not a title - the arguments speak instead`() {
        val args = """{"path":"/var/minis/notes/todo.md"}"""
        follower.onUpdate(mapOf("a" to delta("", listOf(tool(ToolBlockStatus.PENDING, args, "Read File", name = "file_read")))), streaming = true)
        assertEquals(listOf("say:Reading file: todo.md"), reader.calls.filter { it.startsWith("say:") })
    }

    @Test
    fun `tools are announced in block order, once, and never after a stop`() {
        val a1 = """{"command":"a","tool_title":"First"}"""
        val a2 = """{"command":"b","tool_title":"Second"}"""
        // The second is ready first: it waits for the first.
        follower.onUpdate(mapOf("a" to delta("", listOf(tool(ToolBlockStatus.STREAMING), tool(ToolBlockStatus.PENDING, a2, "Second", "t2")))), streaming = true)
        assertFalse(reader.calls.any { it.startsWith("say:") })
        follower.onUpdate(mapOf("a" to delta("", listOf(tool(ToolBlockStatus.PENDING, a1, "First"), tool(ToolBlockStatus.RUNNING, a2, "Second", "t2")))), streaming = true)
        follower.onUpdate(mapOf("a" to delta("", listOf(tool(ToolBlockStatus.SUCCESS, a1, "First"), tool(ToolBlockStatus.SUCCESS, a2, "Second", "t2")))), streaming = true)
        assertEquals(listOf("say:Executing script: First", "say:Executing script: Second"), reader.calls.filter { it.startsWith("say:") })
        // A cancelled call, and anything once the stream is over, is not announced.
        val b = Fake()
        val f2 = ReplyReadAloudFollower(b, { null })
        f2.onUpdate(mapOf("x" to delta("", listOf(tool(ToolBlockStatus.STREAMING)))), streaming = true)
        f2.onUpdate(mapOf("x" to delta("", listOf(tool(ToolBlockStatus.CANCELLED, a1, "First")))), streaming = true)
        f2.onUpdate(mapOf("x" to delta("", listOf(tool(ToolBlockStatus.PENDING, a1, "First", "t9")))), streaming = false)
        assertFalse(b.calls.any { it.startsWith("say:") })
    }
}
