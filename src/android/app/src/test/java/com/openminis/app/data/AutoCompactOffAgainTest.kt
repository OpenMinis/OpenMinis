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
 * [PAR-261111-04] Auto-compact can be switched off again, and /memory says
 * what off really does. iOS ba25cc829 (FIX-261106-06), Windows 0b2b25f8e.
 *
 *  - "Compact & Enable Auto-Compact" turned auto-compact on, and the only way
 *    back was the chat's "…" menu: no Settings row, no minis-config field. Now
 *    Settings › Appearance › Context has the switch and minis-config has
 *    chat.autoCompact, all on AutoCompactPrefs' one key, and an open chat's
 *    menu follows a change made elsewhere (it kept a copy taken at open).
 *  - /memory said "Writes on/off" and "Reads are unaffected", but off also
 *    stops GLOBAL.md / the memory prompt and drops the memory tools.
 */
@RunWith(RobolectricTestRunner::class)
class AutoCompactOffAgainTest {

    private val res = File("src/main/res")

    private fun strings(dir: String): Map<String, String> =
        Regex("<string name=\"([^\"]+)\">([^<]*)</string>")
            .findAll(File(res, "$dir/strings.xml").readText())
            .associate { it.groupValues[1] to it.groupValues[2] }

    private fun localeDirs() = res.listFiles { f ->
        f.name.startsWith("values") && !f.name.contains("night") && File(f, "strings.xml").isFile
    }!!.map { it.name }.sorted()

    @Test fun `a write straight to the prefs file reaches the live value (minis-config path)`() {
        val ctx = RuntimeEnvironment.getApplication()
        AutoCompactPrefs.prime(ctx)
        AutoCompactPrefs.setEnabled(ctx, true)
        assertTrue(AutoCompactPrefs.enabled.value)
        // What PrefsBoolField(chat.autoCompact).write does: the file, not the object.
        AutoCompactPrefs.prefs(ctx).edit().putBoolean(AutoCompactPrefs.KEY_ENABLED, false).commit()
        assertFalse("switched off from outside the object", AutoCompactPrefs.enabled.value)
        assertFalse(AutoCompactPrefs.isEnabled())
        AutoCompactPrefs.prefs(ctx).edit().putBoolean(AutoCompactPrefs.KEY_ENABLED, true).commit()
        assertTrue(AutoCompactPrefs.isEnabled())
        AutoCompactPrefs.setEnabled(ctx, false)
        assertFalse(AutoCompactPrefs.prefs(ctx).getBoolean(AutoCompactPrefs.KEY_ENABLED, true))
    }

    @Test fun `minis-config chat_autoCompact is registered on AutoCompactPrefs' key`() {
        val builtins = ProductionSources.read("config/ConfigBuiltins.kt")
        val at = builtins.indexOf("path = \"chat.autoCompact\"")
        assertTrue("no builtin registers chat.autoCompact", at >= 0)
        val reg = builtins.substring(at, builtins.indexOf("\n        )", at))
        assertTrue(reg.contains("prefs = com.openminis.app.data.AutoCompactPrefs.prefs(context)"))
        assertTrue(reg.contains("key = com.openminis.app.data.AutoCompactPrefs.KEY_ENABLED"))
        assertTrue(reg.contains("defaultValue = false"))
    }

    @Test fun `Settings has the switch and an open chat follows the live value`() {
        val appearance = ProductionSources.read("ui/settings/AppearanceScreen.kt")
        assertTrue(appearance.contains("val autoCompact by com.openminis.app.data.AutoCompactPrefs.enabled.collectAsState()"))
        assertTrue(appearance.contains("onCheckedChange = { com.openminis.app.data.AutoCompactPrefs.setEnabled(context, it) }"))
        assertTrue(appearance.contains("stringResource(R.string.appearance_auto_compact_footer, stringResource(R.string.context_compact_and_enable_auto))"))
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("val autoCompactEnabled: StateFlow<Boolean> = com.openminis.app.data.AutoCompactPrefs.enabled"))
        assertFalse("no per-chat copy taken at open", vm.contains("MutableStateFlow(com.openminis.app.data.AutoCompactPrefs.isEnabled())"))
    }

    @Test fun `memory off is described as not read or written, in every locale`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        for (wrong in listOf("Reads are unaffected", "Reads remain available", "Reads are still available")) {
            assertFalse("ChatViewModel still says '$wrong'", vm.contains(wrong))
        }
        assertEquals("both memory_write refusals share one message", 2, vm.split("MEMORY_OFF_TOOL_MESSAGE").size - 2)
        assertTrue(vm.contains("context.getString(if (newValue) R.string.memory_toggle_on_notice else R.string.memory_toggle_off_notice)"))
        assertTrue(ProductionSources.read("ui/chat/ChatViewModelSlashExt.kt").contains("R.string.slash_memory_on"))

        val base = strings("values")
        assertEquals("Memory off: not read or written in this chat. Tap to turn on.", base["slash_memory_off"])
        assertEquals("Memory off for this chat: memory is no longer read or written.", base["memory_toggle_off_notice"])
        val keys = listOf("slash_memory_on", "slash_memory_off", "memory_toggle_on_notice", "memory_toggle_off_notice",
            "appearance_section_context", "appearance_auto_compact_footer")
        val dirs = localeDirs()
        assertEquals(26, dirs.size)
        for (d in dirs) {
            val s = strings(d)
            for (k in keys) assertTrue("$d: $k", !s[k].isNullOrBlank())
            assertFalse("$d: the old Writes on/off key is gone", s.containsKey("slash_memory_writes_on") || s.containsKey("slash_memory_writes_off"))
            assertTrue("$d: the footer names the button through %1\$s", s["appearance_auto_compact_footer"]!!.contains("%1\$s"))
        }
    }
}
