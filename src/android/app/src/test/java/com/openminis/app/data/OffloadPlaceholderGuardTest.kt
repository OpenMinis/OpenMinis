package com.openminis.app.data

import com.openminis.app.ProductionSources
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261125-37] (iOS OffloadPlaceholderGuardTests, 6408bfb0d) A tool call
 * whose argument is a copied context-trim notice is refused for EVERY tool,
 * not only file_write / file_edit (INV-261125-OFFLOADARG: the model writes
 * these notices into new calls itself; shell_execute ran them, memory_write
 * saved them into the daily memory).
 */
class OffloadPlaceholderGuardTest {

    private val path = "${ContextOffload.LINUX_OFFLOADS_DIR}/tools/args-shell_execute_c1.txt"

    /** The shapes a copied notice takes: what the App wrote, and what the model made of it. */
    private val notices = listOf(
        // The pruned-argument notice path 1 / L2L3 wrote before step A (still in stored history).
        legacyPrunedArgumentNotice(4406, 15220, path),
        // The legacy result-shaped stub.
        ContextOffload.stub(4406, 15220, path),
        // The trim ladder's shortened-argument notice (L3 / SK, no disk copy).
        "${ContextOffload.SYSTEM_REMINDER_OPEN}\n${ContextOffload.SYSTEM_NOTICE_TAG} Argument shortened for context " +
            "(2400 chars). NOT the real value - never reuse it. Starts with: «cat > /tmp/a.py <<'EOF'»\n</system-reminder>",
        // One the model wrote itself: a size the App never produces, its own command inside «...».
        "${ContextOffload.SYSTEM_REMINDER_OPEN}\n${ContextOffload.SYSTEM_NOTICE_TAG} Argument shortened for context " +
            "(812 chars). NOT the real value - never reuse it. Starts with: «git status && git diff --stat",
    )

    /** Per tool, the argument the notice lands in and a real value for it. */
    private val calls = listOf(
        Triple("file_write", "content", "print('hello')\n"),
        Triple("file_edit", "new_string", "return 42"),
        Triple("shell_execute", "command", "ls -la /var/minis/workspace"),
        Triple("memory_write", "content", "The user prefers tabs."),
        Triple("subagent_task", "task", "Summarise the README."),
        Triple("user_ask", "questions", "Which database?"),
        Triple("file_read", "path", "/var/minis/workspace/a.txt"),
    )

    private fun args(key: String, value: String) = JSONObject().put(key, value).put("tool_title", "t")

    @Test
    fun `every tool refuses a notice in any argument and runs the real value`() {
        for ((tool, key, real) in calls) {
            for (n in notices + notices.map { "\n  $it" }) {
                assertEquals("$tool must refuse the notice in `$key`", key, ContextOffload.placeholderArgumentKey(tool, args(key, n)))
                assertNotNull("$tool: the gate refuses", ContextOffload.placeholderGate(tool, "toolu_1", args(key, n).toString()))
            }
            assertNull("$tool: the real value runs", ContextOffload.placeholderArgumentKey(tool, args(key, real)))
            assertNull("$tool: the gate lets it through", ContextOffload.placeholderGate(tool, "toolu_1", args(key, real).toString()))
        }
    }

    @Test
    fun `what stays allowed`() {
        val notice = notices.first()
        // A notice in file_edit's old_string is just a search that does not match.
        assertNull(ContextOffload.placeholderArgumentKey("file_edit", JSONObject().put("old_string", notice).put("new_string", "x")))
        // A bare <system-reminder> (the persona reminder), the tag alone, a mid-body mention.
        assertNull(ContextOffload.placeholderArgumentKey("shell_execute", args("command", "<system-reminder>be brief</system-reminder>")))
        assertNull(ContextOffload.placeholderArgumentKey("memory_write", args("content", "${ContextOffload.SYSTEM_NOTICE_TAG} is a tag")))
        assertNull(ContextOffload.placeholderArgumentKey("file_write", args("content", "notes:\n$notice")))
        // Arguments that do not parse are left to the tool's own validation.
        assertNull(ContextOffload.placeholderGate("shell_execute", "toolu_1", "{not json"))
        // The reported key is stable (sorted).
        val two = JSONObject().put("b", notice).put("a", notice)
        assertEquals("a", ContextOffload.placeholderArgumentKey("subagent_task", two))
    }

    @Test
    fun `the message says nothing ran, quotes no notice and sends the model to no file`() {
        val msg = ContextOffload.placeholderGate("file_write", "toolu_1", JSONObject().put("path", "/var/minis/workspace/a.py").put("content", notices[0]).toString())!!
        assertTrue(msg.startsWith("Error: This file_write call was NOT executed."))
        assertTrue(msg.contains("`content`"))
        assertTrue(msg.contains("You wrote it in this call yourself"))
        assertTrue(msg.contains("its sizes and paths are not real"))
        assertTrue(msg.contains("the file at /var/minis/workspace/a.py is unchanged"))
        assertTrue(msg.trimEnd().endsWith("Issue the call again with the complete `content` written out in full."))
        assertFalse("no pointer to a file to read", msg.contains("file_read"))
        assertFalse("the notice is not quoted", msg.contains(path) || msg.contains(ContextOffload.SYSTEM_NOTICE_TAG))
        // Same text as iOS offloadPlaceholderArgumentError.
        assertEquals(
            "Error: This shell_execute call was NOT executed. Its `command` argument is not real content: " +
                "it is a copy of the context-trim notice that stands in for long arguments of earlier " +
                "calls in this conversation. You wrote it in this call yourself; it holds none of the text " +
                "it describes, and its sizes and paths are not real. Nothing was run, written or sent.\n\n" +
                "Issue the call again with the complete `command` written out in full.",
            ContextOffload.placeholderArgumentError("shell_execute", "command", ""),
        )
    }

    @Test
    fun `the gate sits in front of every tool and the handlers check too`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val entry = vm.indexOf("private suspend fun executeTool(")
        val gate = vm.indexOf("ContextOffload.placeholderGate(name, toolId, argsJson)", entry)
        val dispatch = vm.indexOf("return when (name) {", entry)
        assertTrue("the gate is in executeTool", entry in 0 until gate)
        assertTrue("before any tool is dispatched", gate < dispatch)
        // shell_execute: before the command reaches the shell.
        val shell = vm.indexOf("private suspend fun executeShellCommand(")
        val shellCheck = vm.indexOf("ContextOffload.placeholderRefusal(\"shell_execute\", \"command\", command", shell)
        assertTrue("the shell handler checks", shellCheck > shell)
        assertTrue("before anything runs", shellCheck < vm.indexOf("AppEvents.featureUsed(", shell))
        // memory_write: before anything is written.
        val mem = ProductionSources.read("tools/MemoryTools.kt")
        val memCheck = mem.indexOf("ContextOffload.placeholderRefusal(\"memory_write\", \"content\", content")
        assertTrue("the memory handler checks", memCheck >= 0)
        assertTrue("before the memory is written", memCheck < mem.indexOf("repository.writeMemory(content)"))
        assertTrue(mem.contains("else if (placeholder != null)"))
    }
}

/**
 * [FIX-261125-37] The pruned-argument notice the offloader wrote before step A
 * (byte-identical to the removed `ContextOffload.prunedArgumentNotice`). It is
 * still in every session persisted before the change and in history synced
 * from an older peer, so detection must keep recognising it.
 */
internal fun legacyPrunedArgumentNotice(approxTokens: Int, byteCount: Int, linuxPath: String): String =
    "${ContextOffload.SYSTEM_REMINDER_OPEN}\n" +
        "${ContextOffload.SYSTEM_NOTICE_TAG} The original content (~$approxTokens tokens, " +
        "$byteCount bytes) of this tool argument has been pruned to save context " +
        "and offloaded to: $linuxPath\n\n" +
        "CRITICAL: This is a placeholder notice, NOT actual file content. NEVER pass " +
        "this placeholder or reuse it in subsequent file_write or file_edit calls. " +
        "If you need the original content, call file_read on the offloaded path first.\n" +
        "</system-reminder>"
