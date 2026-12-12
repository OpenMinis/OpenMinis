package com.openminis.app.ui.sandbox

import android.app.Application
import android.os.Looper
import com.openminis.app.ProductionSources
import com.openminis.app.sandbox.FileStamp
import com.openminis.app.sandbox.SandboxFileChanges
import com.openminis.app.ui.chat.ChatViewModelStore
import com.openminis.app.ui.chat.agentTranscriptLinkHandler
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File

/**
 * [FIX-261116-B-Android] "The AI made a file but I cannot see it / it shows
 * something else" (INV-261116-01, question 2):
 *
 * - a chat started from New Chat opened Files, folder links and the terminal
 *   on its draft key's empty folder;
 * - a file link on a sub agent's transcript page did nothing;
 * - the Files page and the preview read the disk only when opened.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = Application::class)
class SandboxFilesRefreshTest {

    @get:Rule val tmp = TemporaryFolder()

    private fun idleUntil(cond: () -> Boolean) {
        val deadline = System.currentTimeMillis() + 5_000
        while (!cond() && System.currentTimeMillis() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
    }

    // The real chat, not its draft key

    @Test
    fun `a draft key resolves to the chat it became, and the callers pass that on`() {
        val draft = "__new__${java.util.UUID.randomUUID()}"
        val real = "real-${java.util.UUID.randomUUID()}"
        assertEquals("not sent yet: the draft itself", draft, ChatViewModelStore.resolvePersistedId(draft))
        ChatViewModelStore.rename(draft, real)
        assertEquals(real, ChatViewModelStore.resolvePersistedId(draft))
        assertEquals(real, ChatViewModelStore.resolvePersistedId(real))

        val resolved = "com.openminis.app.ui.chat.ChatViewModelStore.resolvePersistedId(sessionId)"
        val pane = ProductionSources.read("ui/navigation/ChatSplitScaffold.kt")
        assertTrue(pane.contains("Routes.terminal(sessionId = $resolved)"))
        assertTrue(pane.contains("Routes.terminal(initCommand = command, sessionId = $resolved)"))
        assertTrue(pane.contains("onBrowseChatFiles = { navController.safeNavigate(Routes.chatFiles($resolved)) }"))
        assertTrue(pane.contains("Routes.chatFiles($resolved, path)"))
        assertTrue(pane.contains("FilePreviewHolder.currentSessionId =\n                            $resolved"))
        // No route is built from the pane's raw key any more.
        assertFalse(pane.contains("Routes.chatFiles(sessionId"))
        assertFalse(pane.contains("Routes.terminal(sessionId = sessionId)"))

        // The routes resolve again themselves, whoever built them.
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
        val files = nav.substringAfter("route = Routes.CHAT_FILES").substringBefore("FileBrowserViewModel(")
        assertTrue(files.contains("ChatViewModelStore.resolvePersistedId("))
        val terminal = nav.substringAfter("val initCommand = backStackEntry.arguments?.getString(\"initCommand\")").substringBefore("TerminalSession(")
        assertTrue(terminal.contains("ChatViewModelStore.resolvePersistedId(it)"))
        // Pictures and media in the chat itself resolve in the real chat's folders too.
        assertTrue(
            ProductionSources.read("ui/chat/ChatScreen.kt")
                .contains("LocalMarkdownSessionId provides ChatViewModelStore.rememberPersistedId(sessionId),"),
        )
    }

    // Links on a sub agent's transcript

    @Test
    fun `a file link on a sub agent's transcript opens the file in its parent's workspace`() {
        val context = RuntimeEnvironment.getApplication()
        val parent = "parent-${java.util.UUID.randomUUID()}"
        val workspace = File(context.filesDir, "minis-sessions/$parent/workspace").apply { mkdirs() }
        File(workspace, "report.md").writeText("# done")
        File(workspace, "out").mkdirs()

        val previewed = mutableListOf<Pair<String, String>>()
        val browsed = mutableListOf<Pair<String, String>>()
        val handler = agentTranscriptLinkHandler(
            context,
            filesSessionId = { parent },
            onPreviewFile = { owner, item -> previewed += owner to item.file.absolutePath },
            onBrowseFolder = { owner, path -> browsed += owner to path },
        )
        handler("minis://workspace/report.md")
        assertEquals(listOf(parent to File(workspace, "report.md").absolutePath), previewed)
        handler("minis://workspace/out")
        assertEquals(listOf(parent to "/var/minis/workspace/out"), browsed)

        // The page provides it, with the parent found from the session row when the vm has none.
        val page = ProductionSources.read("ui/chat/HelperUi.kt")
            .substringAfter("fun AgentTranscriptScreen(").substringBefore("Scaffold(")
        assertTrue(page.contains("LocalMarkdownUrlClickHandler provides linkHandler,"))
        assertTrue(page.contains("LocalMarkdownSessionId provides filesSessionId,"))
        assertTrue(page.contains("chatDao().getSession(sessionId)?.parentSessionId"))
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
            .substringAfter("com.openminis.app.ui.chat.AgentTranscriptScreen(").substringBefore("composable(Routes.ABOUT)")
        assertTrue(nav.contains("navController.safeNavigate(Routes.FILE_PREVIEW)"))
        assertTrue(nav.contains("navController.safeNavigate(Routes.chatFiles(owner, path))"))
    }

    // Re-reading

    @Test
    fun `the open folder is read again in place, without the full-page spinner`() {
        val dir = tmp.newFolder("ws")
        File(dir, "a.txt").writeText("1")
        val vm = FileBrowserViewModel(rootPath = dir, initialPath = dir)
        idleUntil { vm.uiState.value.items.size == 1 }
        assertEquals(listOf("a.txt"), vm.uiState.value.items.map { it.name })

        // The agent writes while the page is open.
        File(dir, "b.txt").writeText("22")
        File(dir, "a.txt").delete()
        assertEquals("nothing re-reads by itself", listOf("a.txt"), vm.uiState.value.items.map { it.name })
        vm.refresh()
        assertFalse("rows stay while it reads", vm.uiState.value.isLoading)
        assertFalse("no pull indicator for an automatic re-read", vm.uiState.value.isRefreshing)
        idleUntil { vm.uiState.value.items.map { it.name } == listOf("b.txt") }
        assertEquals(listOf("b.txt"), vm.uiState.value.items.map { it.name })

        // A pull shows the indicator until the folder is read; an emptied folder reads as empty.
        File(dir, "b.txt").delete()
        val pulledAt = System.nanoTime()
        vm.refresh(byUser = true)
        assertTrue(vm.uiState.value.isRefreshing)
        idleUntil { !vm.uiState.value.isRefreshing }
        // Long enough for the pull indicator to be seen and then close: an
        // indicator that was true for less than a frame stayed on the list.
        assertTrue((System.nanoTime() - pulledAt) / 1_000_000 >= FileBrowserViewModel.MIN_PULL_INDICATOR_MS - 50)
        assertTrue(vm.uiState.value.isEmpty)
        assertFalse(vm.uiState.value.isRefreshing)
    }

    @Test
    fun `only tools that can write files signal a change, and a rewritten file has a new stamp`() {
        val before = SandboxFileChanges.version.value
        SandboxFileChanges.toolFinished("file_read")
        SandboxFileChanges.toolFinished("read_image")
        assertEquals(before, SandboxFileChanges.version.value)
        SandboxFileChanges.toolFinished("file_write")
        SandboxFileChanges.toolFinished("file_edit")
        SandboxFileChanges.toolFinished("shell_execute")
        assertEquals(before + 3, SandboxFileChanges.version.value)

        val f = tmp.newFile("doc.md").apply { writeText("old") }
        val first = FileStamp.of(f)
        assertEquals(first, FileStamp.of(f))
        f.writeText("new and longer")
        assertNotEquals(first, FileStamp.of(f))
        // Same size, later date: still a different stamp.
        val second = FileStamp.of(f)
        f.writeText("NEW AND LONGER")
        f.setLastModified(second.lastModified + 5_000)
        assertNotEquals(second, FileStamp.of(f))
    }

    @Test
    fun `the tools, the Files page and the preview are wired to the signal`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertEquals(3, Regex(Regex.escape("SandboxFileChanges.toolFinished(name)")).findAll(vm).count())
        val browser = ProductionSources.read("ui/sandbox/FileBrowserScreen.kt")
        assertTrue(browser.contains("OnSandboxFilesMayHaveChanged { viewModel.refresh() }"))
        assertTrue(browser.contains("onRefresh = { viewModel.refresh(byUser = true) }"))
        assertTrue(browser.contains("pulltorefresh.PullToRefreshBox("))
        val preview = ProductionSources.read("ui/sandbox/FilePreviewScreen.kt")
        assertTrue(preview.contains("rememberFileStamp(current.file)"))
        assertTrue(preview.contains("androidx.compose.runtime.key(current.file.absolutePath, fileStamp) {"))
        // Back to the front, and a settled tool signal.
        val signal = ProductionSources.read("sandbox/SandboxFileChanges.kt")
        assertTrue(signal.contains("Lifecycle.Event.ON_RESUME"))
        assertTrue(signal.contains("delay(SandboxFileChanges.SETTLE_MS)"))
    }
}
