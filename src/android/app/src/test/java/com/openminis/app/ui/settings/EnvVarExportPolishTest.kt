package com.openminis.app.ui.settings

import com.openminis.app.R
import com.openminis.app.data.EnvVarExport
import com.openminis.app.data.EnvVarImport
import com.openminis.app.data.ExportMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-261110-03] Two fixes to the #548 export, found on the R8 device run:
 * the Plain export's confirm text spoke of base64, and the saved file came out
 * as `minis.env.txt` because the save picker was given `text/plain`.
 */
class EnvVarExportPolishTest {

    @Test fun `plain and base64 confirm with their own text`() {
        assertEquals(R.string.env_var_export_confirm_message, exportConfirmMessage(ExportMode.BASE64))
        assertEquals(R.string.env_var_export_confirm_message_plain, exportConfirmMessage(ExportMode.PLAIN))
        assertNotEquals(exportConfirmMessage(ExportMode.BASE64), exportConfirmMessage(ExportMode.PLAIN))
    }

    /** Unit tests run with the module directory (src/android/app) as cwd. */
    private fun strings(dir: String): String = File("src/main/res/$dir/strings.xml").readText()

    private fun value(xml: String, key: String): String =
        Regex("""<string name="$key">(.*?)</string>""").find(xml)?.groupValues?.get(1)
            ?: error("$key missing")

    @Test fun `the plain text names plain text and never base64, in en zh and zh-TW`() {
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = strings(dir)
            val plain = value(xml, "env_var_export_confirm_message_plain")
            assertFalse("$dir: $plain", plain.contains("base64", ignoreCase = true))
            assertTrue("$dir keeps one count placeholder: $plain", plain.contains("%1\$d"))
            // Base64 keeps its original wording.
            assertTrue(value(xml, "env_var_export_confirm_message").contains("base64", ignoreCase = true))
        }
    }

    @Test fun `the save picker gets a type that keeps the minis_env name`() {
        assertEquals("application/octet-stream", EnvVarExport.MIME_TYPE)
        assertEquals("minis.env", EnvVarExport.DEFAULT_FILE_NAME)
    }

    @Test fun `the import picker accepts that type and a minis_env file reads as dotenv`() {
        val screen = File("src/main/java/com/openminis/app/ui/settings/EnvironmentVariablesScreen.kt").readText()
        assertTrue(screen.contains("\"application/octet-stream\""))
        val text = EnvVarExport.serialize(listOf(EnvVarExport.Entry("A_KEY", "v")), ExportMode.BASE64)
        assertEquals(EnvVarImport.Format.ENV, EnvVarImport.detectFormat(text, EnvVarExport.DEFAULT_FILE_NAME))
    }
}
