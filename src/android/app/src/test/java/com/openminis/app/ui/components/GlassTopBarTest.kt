package com.openminis.app.ui.components

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [UI-261113-16] The see-through top bar on the settings pages. Source guards:
 * a page takes part only when its bar is transparent AND its content runs
 * behind it; one without the other is either a bar with nothing behind it or
 * content drawn sharp under the title.
 */
class GlassTopBarTest {

    private val root = generateSequence(File("").absoluteFile) { it.parentFile }
        .first { File(it, "app/src/main/java/com/openminis/app").isDirectory }
    private fun source(path: String) = File(root, "app/src/main/java/com/openminis/app/$path").readText()

    @Test
    fun `the shared settings scaffold scrolls behind a transparent bar`() {
        val scaffold = source("ui/settings/SettingsComponents.kt")
            .substringAfter("fun SettingsScaffold(").substringBefore("// ─── Switch")
        assertTrue(scaffold.contains("glassTopBarColors()"))
        assertTrue(scaffold.contains("glassCenterTopBarColors()"))
        assertTrue(scaffold.contains("GlassBarBody("))
        assertTrue(scaffold.contains("behindTopBar()"))
        assertTrue("the first row starts under the bar", scaffold.contains(".padding(top = bar.top)"))
        assertFalse("no opaque bar colour left", scaffold.contains("containerColor = MaterialTheme.colorScheme.background,\n                    )"))
        // A page that scrolls on its own keeps its body below the bar.
        assertTrue(scaffold.contains("if (scrollable) scroll.value > 0 else false"))
    }

    @Test
    fun `a fixed height grows with the node so a short page is not pushed down`() {
        // [UI-261115-24] fillMaxSize().behindTopBar() fixes min = max. Raising
        // only the maximum left a short page at the parent's height; the node
        // then reported less than its minimum and was centred, half a bar low.
        val extend = source("ui/chat/ChatTopBarScrim.kt")
            .substringAfter("fun Modifier.extendBeyondParent(").substringBefore("internal fun chatTopBarScrimStops(")
        assertTrue(extend.contains("if (constraints.minHeight > 0) constraints.minHeight + extra else 0"))
        assertTrue(extend.contains("constraints.copy(minHeight = minHeight, maxHeight = constraints.maxHeight + extra)"))
    }

    @Test
    fun `the node is recorded before it scrolls and padded after`() {
        val helper = source("ui/components/GlassTopBar.kt")
        val column = helper.substringAfter("fun GlassBarScrollColumn(").substringBefore("fun GlassBarLazyColumn(")
        val behind = column.indexOf("behindTopBar()")
        val scroll = column.indexOf(".verticalScroll(scroll)")
        val pad = column.indexOf(".padding(top = bar.top)")
        assertTrue(behind in 0 until scroll && scroll < pad)
        val list = helper.substringAfter("fun GlassBarLazyColumn(").substringBefore("fun glassBarListPadding(")
        assertTrue(list.contains("glassBarListPadding(bar.top, contentPadding)"))
        assertTrue(list.contains("chatTopBarContentBehind("))
    }

    @Test
    fun `the rootfs page is a standard settings page`() {
        // [UI-261113-17] SettingsScaffold gives it the bar; no page colours or ListItems of its own.
        val page = source("ui/sandbox/RootfsManagementScreen.kt")
        assertTrue(page.contains("SettingsScaffold(title = stringResource(R.string.rootfs_management_title)"))
        assertFalse(page.contains("ListItem("))
        assertFalse(page.contains("surfaceContainerLowest"))
        assertTrue(page.contains("ContainerNetworkSection()"))
        assertTrue("the old Info card's text is the Actions footer", page.contains("footer = stringResource(R.string.rootfs_about_description)"))
        val network = source("ui/sandbox/ContainerNetworkSection.kt")
        assertTrue(network.contains("SettingsChoiceRow("))
        assertFalse(network.contains("RadioButton("))
    }

    @Test
    fun `every converted page has both halves`() {
        val pages = listOf(
            "ui/settings/SettingsScreen.kt",
            "ui/settings/ModelGroupsScreen.kt",
            "ui/settings/ModelGroupDetailScreen.kt",
            "ui/settings/AddModelsToGroupScreen.kt",
            "ui/settings/BackgroundSettingsScreen.kt",
            "ui/settings/MountDetailScreen.kt",
            "ui/settings/SharedFolderDetailScreen.kt",
            "ui/settings/SkillsManagementScreen.kt",
            "ui/sandbox/MirrorSettingsScreen.kt",
        )
        for (page in pages) {
            val text = source(page)
            val bars = Regex("glassTopBarColors\\(\\)").findAll(text).count()
            val bodies = Regex("GlassBar(ScrollColumn|LazyColumn)\\(").findAll(text).count()
            assertTrue("$page: a transparent bar", bars >= 1)
            assertTrue("$page: $bars transparent bar(s) but $bodies body/bodies behind", bars == bodies)
        }
    }
}

/**
 * [UI-261113-20] The chat's "... in Session" sheets and Token Usage hold
 * settings-style cards, so they sit on the settings page colour: on the chat
 * colour a card had no visible edge.
 */
class GroupedChatSheetTest {
    private val root = generateSequence(File("").absoluteFile) { it.parentFile }
        .first { File(it, "app/src/main/java/com/openminis/app").isDirectory }
    private fun source(path: String) = File(root, "app/src/main/java/com/openminis/app/$path").readText()

    @Test
    fun `sheets with cards ask for the grouped colour`() {
        for (sheet in listOf("SessionSkillsSheet", "SessionMcpsSheet", "SessionMemorySheet", "TokenUsageSheet")) {
            // The call itself, not the mentions in comments: its first arguments.
            val call = source("ui/chat/$sheet.kt").substringAfter("    StandardChatSheet(\n").take(700)
            assertTrue("$sheet: grouped", call.contains("grouped = true"))
        }
        val shell = source("ui/chat/StandardChatSheet.kt")
        assertTrue(shell.contains("if (grouped) MaterialTheme.colorScheme.background else ChatColors.background"))
        assertTrue("other sheets keep the chat colour", shell.contains("grouped: Boolean = false"))
    }

    @Test
    fun `a card under its own header row leaves no empty band`() {
        for (sheet in listOf("SessionSkillsSheet", "SessionMcpsSheet")) {
            assertTrue(sheet, source("ui/chat/$sheet.kt").contains("topGap = 0.dp"))
        }
        assertTrue(source("ui/settings/SettingsComponents.kt").contains("topGap: Dp = 24.dp"))
    }
}
