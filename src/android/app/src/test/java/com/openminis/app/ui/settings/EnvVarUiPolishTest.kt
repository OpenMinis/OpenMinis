package com.openminis.app.ui.settings

import androidx.compose.ui.unit.dp
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [UI-261113-10] Environment Variables looked unlike the rest of Settings:
 * export ended in list rows instead of buttons, pasting happened in a narrow
 * AlertDialog, and each variable's four 48dp icon buttons took half the row.
 */
class EnvVarUiPolishTest {

    private val screen = ProductionSources.read("ui/settings/EnvironmentVariablesScreen.kt")
    private val import = ProductionSources.read("ui/settings/EnvVarImportSheet.kt")
    private val export = ProductionSources.read("ui/settings/EnvVarExportSheet.kt")

    @Test fun `export ends in the app's buttons, not list rows`() {
        assertTrue(export.contains("MinisButton(onClick = { request(Dest.FILE) }"))
        assertTrue(export.contains("MinisOutlinedButton(onClick = { request(Dest.CLIPBOARD) }"))
        assertFalse(export.contains("ActionRow("))
    }

    @Test fun `import uses the app's buttons too`() {
        assertFalse(Regex("""(?<![A-Za-z])Button\(""").containsMatchIn(import))
        assertFalse(import.contains("import androidx.compose.material3.Button\n"))
    }

    @Test fun `pasting is a sheet with a steady editor, paste and clear`() {
        assertTrue(screen.contains("EnvVarPasteSheet("))
        // The only dialogs left on the screen are confirmations.
        assertFalse(screen.contains("DialogTextField(\n                    value = text,"))
        val sheet = import.substringAfter("fun EnvVarPasteSheet(").substringBefore("internal val PASTE_EDITOR_MIN_HEIGHT")
        assertTrue(sheet.contains("ModalBottomSheet("))
        assertTrue(sheet.contains("heightIn(min = PASTE_EDITOR_MIN_HEIGHT, max = PASTE_EDITOR_MAX_HEIGHT)"))
        assertTrue(sheet.contains("onClick = onPasteClipboard"))
        assertTrue(sheet.contains("onTextChange(\"\")"))
        assertTrue(sheet.contains("autoCorrectEnabled = false"))
        assertTrue(PASTE_EDITOR_MIN_HEIGHT >= 120.dp && PASTE_EDITOR_MAX_HEIGHT > PASTE_EDITOR_MIN_HEIGHT)
    }

    @Test fun `the paste hint exists wherever the paste title does, except by fallback`() {
        val res = File(ProductionSources.mainRoot()!!.parentFile.parentFile.parentFile.parentFile, "res")
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = File(res, "$dir/strings.xml").readText()
            assertTrue(dir, xml.contains("name=\"env_var_import_paste_hint\""))
        }
    }

    @Test fun `a row shows two compact actions and keeps the rest in a menu`() {
        val actions = screen.substringAfter("private fun EnvVarRowActions(").substringBefore("private fun EnvVarFormSheet(")
        assertEquals(3, Regex("""Modifier\.size\(ROW_ACTION_SIZE\)""").findAll(actions).count())
        assertTrue(actions.contains("LocalMinimumInteractiveComponentSize provides 0.dp"))
        val menu = actions.substringAfter("MinisMenu(")
        assertTrue(menu.contains("onToggleEnabled()"))
        assertTrue(menu.contains("onDelete()"))
        // Show / hide and copy stay one tap away.
        val inline = actions.substringBefore("MinisMenu(")
        assertTrue(inline.contains("onClick = onToggleShown"))
        assertTrue(inline.contains("onClick = onCopy"))
    }
}
