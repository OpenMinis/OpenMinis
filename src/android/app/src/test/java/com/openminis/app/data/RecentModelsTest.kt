package com.openminis.app.data

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.ProviderConfig
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * [FEAT-261125-40] The model picker's "Recent Used" list: what is recorded,
 * in which order, what is shown, and that only a tap in the picker records.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class RecentModelsTest {

    private fun inst(id: String, enabled: Boolean = true) =
        ProviderInstance(id = id, label = id, providerType = ProviderType.openAI, credentialType = ProviderCredential.apiKey, isEnabled = enabled)

    private fun entry(provider: String, model: String, uuid: String = "$provider-$model", hidden: Boolean = false) =
        ModelEntry(providerInstanceId = provider, baseModel = LLMModel(id = model, displayName = model, provider = provider), isHidden = hidden, uuid = uuid)

    private fun keys(vararg pm: String) = pm.map { it.replace(':', '|') }

    @Test
    fun `a pick goes to the front, a repeat moves up, the list keeps ten`() {
        var list = emptyList<String>()
        for (i in 1..12) list = RecentModels.recorded(list, "p|m$i")
        assertEquals("newest first, at most ten", (12 downTo 3).map { "p|m$it" }, list)
        list = RecentModels.recorded(list, "p|m7")
        assertEquals("p|m7", list.first())
        assertEquals("no duplicate", 1, list.count { it == "p|m7" })
        assertEquals(10, list.size)
        assertEquals(listOf("p|m12", "p|m11", "p|m10"), list.drop(1).take(3))
    }

    @Test
    fun `models that are gone, hidden or switched off are skipped`() {
        val config = ProviderConfig(
            instances = mutableListOf(inst("a"), inst("b"), inst("off", enabled = false)),
            modelEntries = mutableListOf(
                entry("a", "gpt", uuid = "new-uuid"), // re-created entry: new uuid, same model
                entry("b", "gpt"),                    // same model id under another provider
                entry("a", "hid", hidden = true),
                entry("off", "x"),
            ),
        )
        val stored = keys("a:hid", "gone:gpt", "a:deleted", "off:x", "b:gpt", "a:gpt")
        val shown = RecentModels.resolve(stored, config)
        assertEquals(listOf("b-gpt", "new-uuid"), shown.map { it.id })
        assertEquals("the key is provider + model, never the uuid", "a|gpt", RecentModels.key(config.modelEntries[0]))
    }

    @Test
    fun `three rows until expanded, ten at most`() {
        val entries = (1..12).map { entry("a", "m$it") }
        assertEquals(3, RecentModels.visible(entries, expanded = false).size)
        assertEquals(10, RecentModels.visible(entries, expanded = true).size)
        assertEquals(7, RecentModels.hiddenCount(entries))
        assertEquals("three or fewer: no expand control", 0, RecentModels.hiddenCount(entries.take(3)))
        assertEquals(2, RecentModels.visible(entries.take(2), expanded = false).size)
    }

    @Test
    fun `the list survives a restart and bad stored data reads as empty`() {
        val context = RuntimeEnvironment.getApplication()
        val store = RecentModelsStore.reopened(context)
        store.recordManual(entry("a", "one"))
        store.recordManual(entry("a", "two"))
        store.recordManual(entry("a", "one"))
        assertEquals(keys("a:one", "a:two"), RecentModelsStore.reopened(context).keys.value)
        assertEquals(emptyList<String>(), RecentModels.decode("not json"))
        assertEquals(emptyList<String>(), RecentModels.decode(null))
    }

    @Test
    fun `only a tap in the chat picker records`() {
        // The two manual paths in ChatScreen: a row tapped in the picker, and
        // the "use anyway" confirmation for a non-text model.
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertEquals("exactly the two manual paths", 2, Regex("recentStore::recordManual").findAll(screen).count())
        val onEntry = screen.substringAfter("onSelectEntry = { entryId ->").substringBefore("recentEntries = recentEntries,")
        assertTrue(onEntry.contains("viewModel.selectEntry(entryId)") && onEntry.contains("entry?.let(recentStore::recordManual)"))
        val confirm = screen.substringAfter("is PendingNonTextSelection.Entry -> {").substringBefore("pendingNonTextSelection = null")
        assertTrue(confirm.contains("entryById(sel.entryId)?.let(recentStore::recordManual)"))
        val groups = screen.substringAfter("onSelectGroup = { groupId ->").substringBefore("onSelectEntry = { entryId ->")
        assertFalse("a group pick is not a model pick", groups.contains("recordManual"))
        // Nothing automatic records: selection, fallback, default resolution,
        // scheduled tasks, sub agents and the debug runner never call it.
        for (path in listOf(
            "ui/chat/ChatViewModel.kt", "debug/HeadlessChatRunner.kt",
            "ui/scheduled/ScheduledTaskEditScreen.kt", "data/repository/ProviderRepository.kt",
        )) {
            assertFalse("$path must not record", ProductionSources.read(path).contains("recordManual"))
        }
    }

    @Test
    fun `the section sits below Model Groups and above the providers, hidden while searching or empty`() {
        val sheet = ProductionSources.read("ui/chat/ChatModelPickerSheet.kt")
        val groups = sheet.indexOf("// ── Model Groups (grouped section card")
        val recent = sheet.indexOf("// -- [FEAT-261125-40] Recent Used")
        val providers = sheet.indexOf("// ── Individual Models by Provider")
        assertTrue(groups in 0 until recent && recent < providers)
        assertTrue(sheet.contains("if (searchText.isEmpty() && recentEntries.isNotEmpty()) {\n                    item(key = \"recent_used\")"))
        assertTrue("its rows select like a model row", sheet.substring(recent, providers).contains(".clickable { onSelectEntry(entry.id) }"))
        assertTrue("the jump target counts its item", sheet.contains("if (searchText.isEmpty() && recentEntries.isNotEmpty()) index += 1"))
    }
}
