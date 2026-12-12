package com.openminis.app.ui.navigation

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FEAT-261103-01] Settings on a pad: list on the left, its page on the right. */
class SettingsSplitTest {
    private val base = listOf(null, Routes.SESSION_LIST)

    @Test
    fun `no list unless Settings is under the page`() {
        assertNull(SettingsSplit.selectedRow(base))
        // A provider opened from a chat's model picker stays full width.
        assertNull(SettingsSplit.selectedRow(base + Routes.CHAT + Routes.PROVIDER_DETAIL))
    }

    @Test
    fun `Settings itself shows the list with nothing selected`() {
        assertEquals("", SettingsSplit.selectedRow(base + Routes.SETTINGS))
    }

    @Test
    fun `a page and its deeper pages keep the row that opened them`() {
        assertEquals("Providers", SettingsSplit.selectedRow(base + Routes.SETTINGS + Routes.PROVIDER_LIST))
        assertEquals(
            "Providers",
            SettingsSplit.selectedRow(base + Routes.SETTINGS + Routes.PROVIDER_LIST + Routes.PROVIDER_DETAIL + Routes.MODEL_ENTRY_DETAIL),
        )
        assertEquals("Backup", SettingsSplit.selectedRow(base + Routes.SETTINGS + Routes.BACKUP + Routes.BACKUP_DESTINATIONS))
    }

    @Test
    fun `the terminal and chats take the whole window even from Settings`() {
        assertNull(SettingsSplit.selectedRow(base + Routes.SETTINGS + Routes.TERMINAL))
        assertNull(SettingsSplit.selectedRow(base + Routes.SETTINGS + Routes.SKILLS + Routes.CHAT))
    }

    @Test
    fun `every row the list draws opens a page the split knows`() {
        val screen = ProductionSources.read("ui/settings/SettingsScreen.kt")
        val rows = Regex("""selected = selectedRow == "([A-Za-z]+)"""").findAll(screen).map { it.groupValues[1] }.toSet()
        assertEquals(SettingsSplit.ROW_ROUTES.keys, rows)
    }

    @Test
    fun `the NavHost is not rebuilt when the list appears`() {
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
        val row = nav.indexOf("Row(Modifier.fillMaxSize()")
        val list = nav.indexOf("if (settingsRow != null)")
        val host = nav.indexOf("    NavHost(\n")
        assertTrue(row in 0 until list && list < host)
    }

    @Test
    fun `only the page right above Settings drops its back arrow`() {
        assertEquals(3, SettingsSplit.pageIndex(base + Routes.SETTINGS + Routes.PROVIDER_LIST))
        assertEquals(3, SettingsSplit.pageIndex(base + Routes.SETTINGS + Routes.PROVIDER_LIST + Routes.PROVIDER_DETAIL))
        assertNull(SettingsSplit.pageIndex(base + Routes.SETTINGS))
        assertNull(SettingsSplit.pageIndex(base + Routes.CHAT + Routes.PROVIDER_DETAIL))
    }

    @Test
    fun `every second-level top bar asks before drawing its back arrow`() {
        val scaffold = ProductionSources.read("ui/settings/SettingsComponents.kt")
        assertTrue(scaffold.contains("onBack != null && com.openminis.app.ui.navigation.settingsBackShown() ->"))
        for (f in listOf("ModelGroupsScreen", "MountedFoldersScreen", "SharedFoldersScreen", "BackgroundSettingsScreen")) {
            assertTrue(f, ProductionSources.read("ui/settings/$f.kt").contains("if (com.openminis.app.ui.navigation.settingsBackShown()) {"))
        }
    }

    @Test
    fun `Settings on a pad opens its first page`() {
        val split = ProductionSources.read("ui/navigation/SettingsSplit.kt")
        assertTrue(split.contains("navController.navigate(SettingsSplit.ROW_ROUTES.values.first())"))
        assertEquals(Routes.PROVIDER_LIST, SettingsSplit.ROW_ROUTES.values.first())
    }
}
