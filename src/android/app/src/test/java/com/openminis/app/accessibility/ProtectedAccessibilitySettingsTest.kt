package com.openminis.app.accessibility

import com.openminis.app.ProductionSources
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProtectedAccessibilitySettingsTest {

    private val guard = ProtectedAccessibilitySettings
    private val own = "com.openminis.app"
    private val perm = "android.permission.WRITE_SECURE_SETTINGS"

    @Test
    fun `both keys are protected in secure, in any case`() {
        assertTrue(guard.isProtectedKey("secure", "enabled_accessibility_services"))
        assertTrue(guard.isProtectedKey("secure", "accessibility_enabled"))
        assertTrue(guard.isProtectedKey("secure", " ENABLED_ACCESSIBILITY_SERVICES "))
    }

    @Test
    fun `other settings keep working`() {
        assertFalse(guard.isProtectedKey("secure", "default_input_method"))
        assertFalse(guard.isProtectedKey("global", "accessibility_enabled"))
        assertFalse(guard.isProtectedKey("system", "screen_brightness"))
    }

    @Test
    fun `only granting Minis itself this permission is blocked`() {
        assertTrue(guard.isProtectedGrant(own, perm, own))
        assertFalse(guard.isProtectedGrant("com.other.app", perm, own))
        assertFalse(guard.isProtectedGrant(own, "android.permission.CAMERA", own))
    }

    @Test
    fun `direct shell writes are caught, in the usual spellings`() {
        for (cmd in listOf(
            "settings put secure enabled_accessibility_services a/.B",
            "settings delete secure accessibility_enabled",
            "cmd settings put secure accessibility_enabled 1",
            "settings put secure 'enabled_accessibility_services' a/.B",
            "settings put secure enabled_\"accessibility\"_services a/.B",
            "true; settings put secure accessibility_enabled 1 && echo ok",
            "content insert --uri content://settings/secure --bind name:s:accessibility_enabled",
        )) {
            assertTrue(cmd, guard.isProtectedCommand(cmd, own))
        }
    }

    @Test
    fun `granting Minis the permission from a shell is caught`() {
        assertTrue(guard.isProtectedCommand("pm grant $own $perm", own))
        assertTrue(guard.isProtectedCommand("cmd package grant $own $perm", own))
    }

    @Test
    fun `reads and unrelated commands pass`() {
        assertFalse(guard.isProtectedCommand("settings get secure enabled_accessibility_services", own))
        assertFalse(guard.isProtectedCommand("settings put secure default_input_method x/.Y", own))
        assertFalse(guard.isProtectedCommand("pm grant com.other.app $perm", own))
        assertFalse(guard.isProtectedCommand("dumpsys accessibility", own))
        assertFalse(guard.isProtectedCommand("ls -la /sdcard", own))
    }

    @Test
    fun `the cli checks before it runs anything`() {
        val src = ProductionSources.read("sandbox/offload/ShizukuOffloadHandler.kt")
        for (fn in listOf("private fun settingsSet", "private fun settingsDelete", "private fun permissionGrantRevoke", "private fun handleExec")) {
            val body = src.substring(src.indexOf(fn))
            val guarded = body.indexOf("ProtectedAccessibilitySettings.")
            assertTrue(fn, guarded in 0 until body.indexOf("ShizukuManager.runProcess"))
        }
    }

    @Test
    fun `nothing an Agent can reach turns the switch on or writes the list`() {
        val root = ProductionSources.mainRoot()!!
        val reachable = root.resolve("sandbox").walkTopDown() + root.resolve("config").walkTopDown()
        val forbidden = listOf(
            "AccessibilityKeepOnline.enable",
            "AccessibilityKeepOnline.disable",
            "AccessibilityKeepOnline.directAccess",
            "AccessibilityKeepOnline.autoRepair",
            "AccessibilityRecoveryManager.restartNow",
            "AccessibilityRecoveryManager.repairNow",
        )
        for (f in reachable.filter { it.isFile && it.extension == "kt" }) {
            val text = f.readText()
            for (call in forbidden) assertFalse("${f.name}: $call", text.contains(call))
        }
    }

    @Test
    fun `write logs count entries and never print the list`() {
        for (f in listOf("accessibility/AccessibilityRecoveryManager.kt", "accessibility/AccessibilityKeepOnline.kt")) {
            val src = ProductionSources.read(f)
            for (line in src.lines().filter { it.contains("AppLogger.") }) {
                assertFalse(line, line.contains("\$list") || line.contains("\$merged") || line.contains(".combined"))
            }
        }
    }
}
