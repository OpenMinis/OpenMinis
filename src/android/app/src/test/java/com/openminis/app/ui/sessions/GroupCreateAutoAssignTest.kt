package com.openminis.app.ui.sessions

import androidx.room.Room
import com.openminis.app.ProductionSources
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.debug.FolderDebugMethods
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/**
 * [FEAT-261108-18] Auto-grouping is ONE global switch (Settings, the group
 * picker's first Groups row, minis-config `chat.autoGrouping`; default off).
 * The per-group "Include in Auto-Grouping" switch (FIX-261104-31 /
 * FIX-261108-02) is gone from the create form, the Edit Group dialog, the
 * group badges and the debug RPC. The `auto_assign` column and its wire field
 * stay for older builds and are never written or read by the UI.
 */
@RunWith(RobolectricTestRunner::class)
class GroupCreateAutoAssignTest {

    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
    }

    @After
    fun tearDown() = db.close()

    /** [PAR-261109-01] Owner decision 2026-11-09: a new group stores the
     *  deprecated flag as false (the iOS value), not NULL, so the four
     *  platforms agree; a NULL row (an older backup) still reads as off. */
    @Test
    fun `a new group stores auto-assign false, not null`() = runBlocking {
        assertEquals(false, repo.createFolder("Plain").autoAssign)
        assertEquals(false, repo.getFolder(repo.createFolder("Plain2").id)!!.autoAssign)
        assertFalse(com.openminis.app.data.db.FolderEntity(id = "x", name = "Old", createdAt = 1, updatedAt = 1).isAutoAssign)
    }

    @Test
    fun `debug create and list carry no auto-assign, setAutoGrouping writes the global key`() = runBlocking {
        val made = FolderDebugMethods.create(repo, JSONObject().put("name", "Work").put("desc", "office").put("autoAssign", true))
        assertFalse(made.has("autoAssign"))
        // The ignored legacy param stores nothing either.
        assertFalse(repo.getFolder(made.getString("id"))!!.isAutoAssign)
        // Stored as false, not NULL (see the test below).
        assertEquals(false, repo.getFolder(made.getString("id"))!!.autoAssign)
        assertEquals("office", made.getString("desc"))
        val listed = FolderDebugMethods.list(repo)
        assertEquals(1, listed.getInt("count"))
        val row = listed.getJSONArray("folders").getJSONObject(0)
        assertFalse(row.has("autoAssign"))
        assertEquals(0, row.getInt("memberCount"))

        val ctx = RuntimeEnvironment.getApplication()
        val src = ProductionSources.read("debug/FolderDebugMethods.kt")
        assertFalse(src.contains("fun setAutoAssign("))
        assertTrue(src.contains("setAutoGroupingEnabled(context, params.getBoolean(\"enabled\"))"))
        com.openminis.app.ui.settings.setAutoGroupingEnabled(ctx, true)
        assertTrue(com.openminis.app.ui.settings.autoGroupingEnabled(ctx))
        com.openminis.app.ui.settings.setAutoGroupingEnabled(ctx, false)
        assertFalse(com.openminis.app.ui.settings.autoGroupingEnabled(ctx))
    }

    @Test
    fun `the debug RPC has setAutoGrouping and no setAutoAssign`() {
        val handler = ProductionSources.read("debug/DebugRPCHandler.kt")
        assertTrue(handler.contains("\"debug.folders.setAutoGrouping\" -> FolderDebugMethods.setAutoGrouping(context, params)"))
        assertFalse(handler.contains("debug.folders.setAutoAssign"))
        val registry = ProductionSources.read("debug/DebugMethodRegistry.kt")
        assertTrue(registry.contains("name = \"debug.folders.setAutoGrouping\""))
        assertFalse(registry.contains("name = \"debug.folders.setAutoAssign\""))
    }

    @Test
    fun `the create form and the edit dialog have no per-group switch, groups no badge`() {
        val sheet = ProductionSources.read("ui/sessions/GroupPickerSheet.kt")
        assertFalse(sheet.contains("newAutoAssign"))
        assertFalse(sheet.contains("AutoAssignSwitchRow"))
        assertFalse(sheet.contains("AutoAssignBadge"))
        assertFalse(sheet.contains("isAutoAssign"))
        val choice = sheet.substringAfter("data class Create(").substringBefore(") : GroupChoice")
        assertFalse(choice.contains("autoAssign"))

        val screen = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertFalse(screen.contains("AutoAssignSwitchRow"))
        assertFalse(screen.contains("AutoAssignBadge"))
        assertFalse(screen.contains("isAutoAssign"))
        assertTrue(screen.contains("viewModel.renameFolder(folder.id, name, desc)"))

        val vm = ProductionSources.read("ui/sessions/SessionListViewModel.kt")
        assertTrue(vm.contains("fun renameFolder(folderId: String, name: String, description: String?) {"))
        val create = vm.substringAfter("is GroupChoice.Create -> {").substringBefore("GroupChoice.RemoveFromGroup ->")
        assertFalse(create.contains("autoAssign"))
        // Nothing switches a group's legacy flag any more.
        val switchers = ProductionSources.allKotlinFiles()
            .filter { Regex("""\.setFolderAutoAssign\(""").containsMatchIn(it.readText()) }
            .map { it.invariantSeparatorsPath.substringAfter("com/openminis/app/") }
            .toSortedSet()
        assertEquals(sortedSetOf("data/repository/ChatRepository.kt"), switchers)
    }

    @Test
    fun `every picker entry point is the same sheet`() {
        val screen = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertEquals(2, Regex("""onMoveToGroup = \{ viewModel\.requestGroupPicker\(it\) \}""").findAll(screen).count())
        assertTrue(screen.contains("onMove = { viewModel.requestGroupPickerForSelection() }"))
        assertEquals(1, Regex("""\bGroupPickerSheet\(""").findAll(screen).count())
    }

    @Test
    fun `no other code creates a group`() {
        val callers = ProductionSources.allKotlinFiles()
            .filter { Regex("""\b(chatRepository|repo)\.createFolder\(""").containsMatchIn(it.readText()) }
            .map { it.invariantSeparatorsPath.substringAfter("com/openminis/app/") }
            .toSortedSet()
        assertEquals(
            sortedSetOf(
                "debug/FolderDebugMethods.kt", // debug.folders.create
                "sandbox/offload/SessionsOffloadHandler.kt", // CLI update --group
                "ui/sessions/SessionListViewModel.kt", // the picker's create form
            ),
            callers,
        )
    }

    @Test
    fun `the legacy column keeps what older builds stored`() = runBlocking {
        // Kept for compatibility: the value survives, only nothing reads it.
        val f = repo.createFolder("G", autoAssign = true)
        assertTrue(repo.getFolder(f.id)!!.isAutoAssign)
        repo.renameFolder(f.id, "G2", "d")
        assertTrue(repo.getFolder(f.id)!!.isAutoAssign)
        val fresh = repo.createFolder("New")
        assertFalse(repo.getFolder(fresh.id)!!.isAutoAssign)
    }

    @Test
    fun `the global switch is the picker's first Groups row, one key everywhere, default off`() {
        val settings = ProductionSources.read("ui/settings/AppearanceScreen.kt")
        assertTrue(settings.contains("const val KEY_AUTO_GROUPING = \"autoGroupingEnabled\""))
        assertTrue(settings.contains("const val AUTO_GROUPING_DEFAULT = false"))
        assertTrue(settings.contains("getBoolean(KEY_AUTO_GROUPING, AUTO_GROUPING_DEFAULT)"))
        val literalReads = ProductionSources.allKotlinFiles()
            .filter { Regex("""getBoolean\(KEY_AUTO_GROUPING, (true|false)\)""").containsMatchIn(it.readText()) }
        assertEquals(emptyList<java.io.File>(), literalReads)
        assertTrue(settings.contains("val autoGrouping by rememberGlobalAutoGrouping()"))
        assertTrue(settings.contains("onCheckedChange = { setAutoGroupingEnabled(context, it) },"))

        val sheet = ProductionSources.read("ui/sessions/GroupPickerSheet.kt")
        val groups = sheet.substringAfter("// ── Existing groups").substringBefore("\n}\n")
        assertFalse(groups.contains("if (folders.isNotEmpty() || anyFiled) {"))
        val list = groups.substringAfter("LazyColumn(")
        val globalAt = list.indexOf("item(key = \"global_auto_grouping\")")
        assertTrue(globalAt >= 0)
        assertTrue(globalAt < list.indexOf("item(key = \"no_group\")"))
        assertTrue(globalAt < list.indexOf("items(folders"))
        assertTrue(list.contains("onCheckedChange = { setAutoGroupingEnabled(context, it) },"))
        assertTrue(sheet.contains("val globalAutoGrouping by rememberGlobalAutoGrouping()"))
        val form = sheet.substringAfter("// ── Create a new group inline").substringBefore("// ── Existing groups")
        assertFalse(form.contains("GlobalAutoGroupingRow("))
        val row = sheet.substringAfter("internal fun GlobalAutoGroupingRow(")
        assertTrue(row.contains("R.string.group_global_auto_grouping_title"))

        val config = ProductionSources.read("config/ConfigBuiltins.kt")
        val reg = config.substringAfter("path = \"chat.autoGrouping\"").substringBefore("\n        )")
        assertTrue(reg.contains("key = com.openminis.app.ui.settings.KEY_AUTO_GROUPING"))
        assertTrue(reg.contains("defaultValue = com.openminis.app.ui.settings.AUTO_GROUPING_DEFAULT"))
        assertTrue(reg.contains("displayName = \"Global Auto-Grouping\""))
    }

    @Test
    fun `classification needs only the global switch`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val gen = vm.substringAfter("val autoGroupOn = com.openminis.app.ui.settings").substringBefore("val effectiveSystemPrompt")
        assertTrue(gen.contains(".autoGroupingEnabled(context)"))
        assertTrue(gen.contains("if (!autoGroupOn) emptyList() else {"))
        assertFalse(gen.contains("isAutoAssign"))
    }
}
