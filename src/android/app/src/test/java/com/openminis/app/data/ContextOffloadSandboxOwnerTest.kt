package com.openminis.app.data

import com.openminis.app.ProductionSources
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/**
 * [PAR-261111-04] A sub agent's offloaded tool output and context go to its
 * parent's sandbox, where its own file_read looks. Windows 9991faa46
 * (FIX-261109-05), iOS 44899d9b1 (FIX-261107-23).
 *
 * A sub agent runs in its parent's /var/minis: its shell's bind mounts and
 * its file tools use fsSessionId (the parent's id). But the three offload
 * writers - the tool-result offload, the context-trim ladder and the
 * overflow fallback - wrote under activeSessionId, the child's own folder,
 * so the stub's /var/minis/offloads/tools/... path pointed at a file the
 * child could not read.
 */
@RunWith(RobolectricTestRunner::class)
class ContextOffloadSandboxOwnerTest {

    @Test fun `the owner is the parent for a sub agent, the chat itself otherwise`() {
        assertEquals("P1", ContextOffload.sandboxOwner("P1", "C1"))
        assertEquals("C1", ContextOffload.sandboxOwner(null, "C1"))
        assertEquals("C1", ContextOffload.sandboxOwner("", "C1"))
    }

    @Test fun `a child's offload lands in the parent's offloads folder, under the guest path file_read resolves`() {
        val ctx = RuntimeEnvironment.getApplication()
        val path = ContextOffload.offloadContent(ctx, ContextOffload.sandboxOwner("P1", "C1"), "big output", "toolu_0123456789abcdef", "shell_execute")
        assertTrue(path, path.endsWith(".txt"))
        val name = path.substringAfterLast('/')
        assertTrue(path, path.startsWith(ContextOffload.LINUX_OFFLOADS_DIR + "/tools/"))
        assertTrue("written in P1", File(ctx.filesDir, "minis-sessions/P1/offloads/tools/$name").isFile)
        assertFalse("not in the child's own folder", File(ctx.filesDir, "minis-sessions/C1/offloads/tools/$name").exists())
    }

    @Test fun `source - every offload writer and the file tools name the same sandbox`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("internal val fsSessionId: String get() = ContextOffload.sandboxOwner(helperConfig?.parentSessionId, activeSessionId)"))
        for ((name, start) in listOf(
            "trim ladder" to "private val trimOffloader = ContextTrimPlanner.Offloader { content, toolId, toolName ->",
            "overflow fallback" to "private fun offloadLargestPartForOverflow(): Boolean {",
            "tool-result offload" to "private fun offloadContextIfNeeded(",
        )) {
            val body = vm.substringAfter(start).take(400)
            assertTrue("$name offloads into fsSessionId", body.contains("val sid = fsSessionId"))
            assertFalse("$name no longer uses the child's own id", body.contains("val sid = activeSessionId"))
        }
        assertTrue(vm.contains("FileReadTool.execute(argsJson, fsSessionId, context)"))
    }
}
