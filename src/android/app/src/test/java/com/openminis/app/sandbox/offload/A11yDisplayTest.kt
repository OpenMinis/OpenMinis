package com.openminis.app.sandbox.offload

import com.openminis.app.sandbox.offload.A11yDisplay.Selection
import com.openminis.app.sandbox.offload.A11yDisplay.Support
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-261111-04] `android-a11y-cli --display` (ref OpenMinis/OpenMinis#515):
 * no option = the legacy path; with one, that display or an explicit error.
 */
class A11yDisplayTest {

    private var knownCalls = 0
    private fun select(
        raw: String?,
        sdk: Int = 34,
        known: Set<Int> = setOf(0, 2),
        support: Support = Support.TARGETS,
        missing: Boolean = false,
        command: String = "ui dump",
    ): Selection = A11yDisplay.select(raw, missing, sdk, command, support) { knownCalls++; known }

    @Test fun `no option is the legacy path and reads nothing`() {
        assertEquals(Selection.Legacy, select(null))
        assertEquals(Selection.Legacy, select(null, sdk = 26))
        assertEquals(0, knownCalls)
    }

    @Test fun `a reported display is selected`() {
        assertEquals(Selection.On(2), select("2"))
        assertEquals(Selection.On(0), select("0"))
    }

    @Test fun `an unknown display is DISPLAY_NOT_FOUND listing the known ids`() {
        val e = select("5") as Selection.Error
        assertEquals("DISPLAY_NOT_FOUND", e.code)
        assertTrue(e.message, e.message.contains("known: 0, 2"))
        val none = select("1", known = emptySet()) as Selection.Error
        assertTrue(none.message.contains("known: none"))
    }

    @Test fun `older Android is NOT_SUPPORTED, not a fallback`() {
        val e = select("0", sdk = 29) as Selection.Error
        assertEquals("NOT_SUPPORTED", e.code)
        assertEquals("the display list is not read", 0, knownCalls)
    }

    @Test fun `a bad id is INVALID_ARGS`() {
        assertEquals("INVALID_ARGS", (select("main") as Selection.Error).code)
        assertEquals("INVALID_ARGS", (select("-1") as Selection.Error).code)
        assertEquals("INVALID_ARGS", (select(null, missing = true) as Selection.Error).code)
        assertEquals(0, knownCalls)
    }

    @Test fun `input key and the event streams cannot target a display`() {
        val key = select("2", support = A11yDisplay.support("input", "key"), command = "input key") as Selection.Error
        assertEquals("NOT_SUPPORTED", key.code)
        assertTrue(key.message.contains("default display"))
        for (sub in listOf("event", "notify", "service")) {
            assertEquals(Support.REJECT, A11yDisplay.support(sub, "watch"))
        }
    }

    @Test fun `commands handling the option themselves keep their path`() {
        // ui screenshot has had its own --display since before; ui displays lists them.
        assertEquals(Support.OWN, A11yDisplay.support("ui", "screenshot"))
        assertEquals(Support.OWN, A11yDisplay.support("ui", "displays"))
        assertEquals(Selection.Legacy, select("9", support = Support.OWN))
    }

    @Test fun `the targeting commands`() {
        for (v in listOf("dump", "find", "info", "node")) assertEquals(v, Support.TARGETS, A11yDisplay.support("ui", v))
        for (s in listOf("tap", "scroll", "gesture", "wait", "dialog", "extract")) {
            assertEquals(s, Support.TARGETS, A11yDisplay.support(s, "x"))
        }
        assertEquals(Support.TARGETS, A11yDisplay.support("input", "text"))
        assertEquals(Support.TARGETS, A11yDisplay.support("input", "clear"))
    }

    @Test fun `ui displays merges both sides by id`() {
        val rows = A11yDisplay.mergeDisplays(
            a11y = mapOf(0 to A11yDisplay.A11ySide(3, "com.android.launcher"), 2 to A11yDisplay.A11ySide(1, null)),
            dm = listOf(
                A11yDisplay.DmSide(0, "Built-in Screen", 1080, 2340),
                A11yDisplay.DmSide(4, "Private VD", 720, 1280),
            ),
        )
        assertEquals(listOf(0, 2, 4), rows.map { it.displayId })
        assertEquals(A11yDisplay.Row(0, 3, "com.android.launcher", "Built-in Screen", 1080, 2340), rows[0])
        assertEquals("a11y only", A11yDisplay.Row(2, 1, null, null, null, null), rows[1])
        assertEquals("not visible to accessibility", 0, rows[2].windowCount)
    }

    // ── wiring, pinned at the source ──────────────────────────────────────

    private fun src(path: String) = File("src/main/java/com/openminis/app/$path").readText()

    @Test fun `every window, gesture and foreground lookup in the handler goes through display()`() {
        val h = src("sandbox/offload/AccessibilityOffloadHandler.kt")
        for (bare in listOf("svc.rootNodes()", "svc.foregroundPackage()", "svc.windowInfos()")) {
            assertFalse("$bare bypasses --display", h.contains(bare))
        }
        val gestures = Regex("""svc\.dispatch(SimpleGesture|Pinch|Segments)\(""").findAll(h).count()
        // Each call passes it as a named argument (some calls span lines).
        val routed = Regex("""displayId = display\(\)""").findAll(h).count()
        assertEquals(gestures, routed)
        // The per-call choice is cleared when the call returns.
        assertTrue(h.contains("currentDisplay.remove()"))
    }

    @Test fun `a null display runs the original service code`() {
        val s = src("accessibility/MinisAccessibilityService.kt")
        assertTrue(s.contains("if (displayId == null) return rootNodes()"))
        assertTrue(s.contains("if (displayId == null) return windowInfos()"))
        assertTrue(s.contains("if (displayId == null) return foregroundPackage()"))
        assertTrue(s.contains("if (displayId != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setDisplayId(displayId)"))
    }
}
