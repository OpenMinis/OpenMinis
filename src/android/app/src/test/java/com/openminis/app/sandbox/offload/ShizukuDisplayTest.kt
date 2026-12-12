package com.openminis.app.sandbox.offload

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * [FEAT-261111-03] `android-shizuku-cli --display` argv and the `display
 * list` ids (ref OpenMinis/OpenMinis#515). Fixtures under
 * test/resources/dumpsys-display: a Pixel 4a (Android 13) excerpt, the same
 * plus a virtual display in the platform's format, and an Android 8 style
 * dump that names no ids.
 */
@RunWith(RobolectricTestRunner::class) // real org.json
class ShizukuDisplayTest {

    private fun fixture(name: String) = javaClass.getResource("/dumpsys-display/$name")!!.readText()
    private fun target(vararg argv: String) = ShizukuDisplay.target(OffloadArgs(argv.toList()))

    // ── --display ─────────────────────────────────────────────────────────

    @Test fun `no --display is the legacy target`() {
        assertEquals(ShizukuDisplay.Target.None, target("tap", "1", "2"))
    }

    @Test fun `a numeric --display is an id`() {
        assertEquals(ShizukuDisplay.Target.Id(2), target("tap", "1", "2", "--display", "2"))
        assertEquals(ShizukuDisplay.Target.Id(0), target("--display=0", "tap", "1", "2"))
    }

    @Test fun `anything else is invalid, never ignored`() {
        assertTrue(target("tap", "--display", "main") is ShizukuDisplay.Target.Invalid)
        assertTrue(target("tap", "--display", "-1") is ShizukuDisplay.Target.Invalid)
        assertTrue("no value", target("tap", "1", "2", "--display") is ShizukuDisplay.Target.Invalid)
    }

    @Test fun `without a display the argv is exactly the old one`() {
        assertEquals(listOf("input", "tap", "10", "20"), ShizukuDisplay.inputArgv(listOf("tap", "10", "20"), null))
        assertEquals(listOf("input", "swipe", "1", "2", "3", "4", "300"),
            ShizukuDisplay.inputArgv(listOf("swipe", "1", "2", "3", "4", "300"), null))
        assertEquals(listOf("input", "keyevent", "--longpress", "KEYCODE_HOME"),
            ShizukuDisplay.inputArgv(listOf("keyevent", "--longpress", "KEYCODE_HOME"), null))
        assertEquals(listOf("input", "text", "a%b"), ShizukuDisplay.inputArgv(listOf("text", "a%b"), null))
        assertEquals(mutableListOf("am", "start", "-W"), ShizukuDisplay.amStartPrefix(null))
    }

    @Test fun `with a display, -d goes before the command`() {
        // `input [<source>] [-d DISPLAY_ID] <command> [<arg>...]`
        assertEquals(listOf("input", "-d", "2", "tap", "10", "20"), ShizukuDisplay.inputArgv(listOf("tap", "10", "20"), 2))
        assertEquals(listOf("input", "-d", "3", "keyevent", "KEYCODE_BACK"),
            ShizukuDisplay.inputArgv(listOf("keyevent", "KEYCODE_BACK"), 3))
        assertEquals(mutableListOf("am", "start", "-W", "--display", "2"), ShizukuDisplay.amStartPrefix(2))
    }

    @Test fun `input display needs Android 10`() {
        assertEquals(29, ShizukuDisplay.INPUT_DISPLAY_MIN_SDK)
    }

    // ── display list ──────────────────────────────────────────────────────

    /** The pre-FEAT-261111-03 displayList body, verbatim, as the reference for the old fields. */
    private fun legacy(dumpsys: String): JSONArray {
        val displays = JSONArray()
        val blockRegex = Regex("""DisplayDeviceInfo\{"[^"]*"[^}]*\}""")
        for (block in blockRegex.findAll(dumpsys)) {
            val text = block.value
            val w = Regex("""(\d+) x (\d+)""").find(text)?.groupValues?.get(1)?.toIntOrNull()
            val h = Regex("""(\d+) x (\d+)""").find(text)?.groupValues?.get(2)?.toIntOrNull()
            val dpi = Regex("""density (\d+)""").find(text)?.groupValues?.get(1)?.toIntOrNull()
            val rate = Regex("""(\d+(?:\.\d+)?) fps""").find(text)?.groupValues?.get(1)?.toDoubleOrNull()
            val rotation = Regex("""rotation (\d+)""").find(text)?.groupValues?.get(1)?.toIntOrNull()
            displays.put(JSONObject()
                .put("width", w ?: -1)
                .put("height", h ?: -1)
                .put("density", dpi ?: -1)
                .put("refreshRate", rate ?: -1.0)
                .put("rotation", rotation ?: 0))
        }
        return displays
    }

    private val oldKeys = listOf("width", "height", "density", "refreshRate", "rotation")

    @Test fun `old fields and values are unchanged on every fixture`() {
        for (f in listOf("pixel4a-android13.txt", "with-virtual-display.txt", "no-ids-android8.txt")) {
            val text = fixture(f)
            val now = ShizukuDisplay.parseDisplayList(text)
            val before = legacy(text)
            assertEquals(f, before.length(), now.length())
            for (i in 0 until before.length()) {
                for (k in oldKeys) assertEquals("$f[$i].$k", before.getJSONObject(i).get(k), now.getJSONObject(i).get(k))
                // The old keys still come first, in the old order.
                assertEquals(oldKeys, now.getJSONObject(i).keys().asSequence().toList().take(5))
            }
        }
    }

    @Test fun `the pixel names its logical id, unique id and name`() {
        val d = ShizukuDisplay.parseDisplayList(fixture("pixel4a-android13.txt"))
        assertEquals(1, d.length())
        val o = d.getJSONObject(0)
        assertEquals(1080, o.getInt("width"))
        assertEquals(2340, o.getInt("height"))
        assertEquals(0, o.getInt("displayId"))
        assertEquals("local:4630946475097398401", o.getString("uniqueId"))
        assertEquals("内置屏幕", o.getString("name"))
    }

    @Test fun `a virtual display is joined to its logical id`() {
        val d = ShizukuDisplay.parseDisplayList(fixture("with-virtual-display.txt"))
        assertEquals(2, d.length())
        assertEquals(0, d.getJSONObject(0).getInt("displayId"))
        val v = d.getJSONObject(1)
        assertEquals(2, v.getInt("displayId"))
        assertEquals("virtual:com.example.mirror,10234,MinisTestVD,0", v.getString("uniqueId"))
        assertEquals("Minis Test VD", v.getString("name"))
        assertEquals(720, v.getInt("width"))
    }

    @Test fun `ids that cannot be read are left out, not invented`() {
        val d = ShizukuDisplay.parseDisplayList(fixture("no-ids-android8.txt"))
        assertEquals(1, d.length())
        val o = d.getJSONObject(0)
        assertFalse(o.has("displayId"))
        assertFalse(o.has("uniqueId"))
        assertEquals("the name is still readable", "Built-in Screen", o.getString("name"))
        assertEquals(oldKeys + "name", o.keys().asSequence().toList())
    }

    @Test fun `a device with no logical display gets no displayId`() {
        val text = fixture("with-virtual-display.txt").substringBefore("Logical Displays:")
        val d = ShizukuDisplay.parseDisplayList(text)
        assertFalse(d.getJSONObject(1).has("displayId"))
        assertTrue(d.getJSONObject(1).has("uniqueId"))
    }
}
