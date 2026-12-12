package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261104-08] Opening a chat drew the Soul name and "No model selected"
 * in the top bar for a few frames before the session's own title. The title
 * block stays blank until loadSession has read the title and model binding.
 */
class ChatHeaderReadyTest {
    private val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")

    @Test
    fun `header opens after title and model resolve, before the messages load`() {
        val load = vm.substring(vm.indexOf("private fun loadSession(): kotlinx.coroutines.Job?"))
        val title = load.indexOf("_sessionTitle.value = SessionTitleRules.display(session.title")
        val binding = load.indexOf("var resolved = restoreFromBinding(session.modelBinding)")
        val ready = load.indexOf("_headerReady.value = true")
        val messages = load.indexOf("data class LoadedSessionData(")
        assertTrue(title in 0 until binding && binding < ready && ready < messages)
    }

    @Test
    fun `every other exit opens it too, and safe mode starts open`() {
        val fin = vm.substringAfter("sessionLoaded.value = true\n")
        assertTrue(fin.trimStart().startsWith("_headerReady.value = true"))
        assertTrue(vm.contains("MutableStateFlow(com.openminis.app.crash.CrashFrequencyDetector.isSafeMode())"))
    }

    @Test
    fun `the title block is drawn only once the header is ready`() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains(".shownWhen(viewModel.headerReady)"))
        val helper = ProductionSources.read("ui/chat/ChatTopBarScrim.kt").substringAfter("fun Modifier.shownWhen(")
        assertTrue(helper.contains("graphicsLayer { alpha = if (shown) 1f else 0f }"))
    }
}
