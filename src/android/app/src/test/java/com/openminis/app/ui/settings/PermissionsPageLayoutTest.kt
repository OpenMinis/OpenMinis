package com.openminis.app.ui.settings

import com.openminis.app.ProductionSources
import com.openminis.app.accessibility.A11yServiceState
import com.openminis.app.ui.settings.DeviceControlRules.KeepOnlineRow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261104-07] Settings > Permissions: what shows where, and when.
 */
class PermissionsPageLayoutTest {

    // ── Keep accessibility online ────────────────────────────────────────

    @Test
    fun `without shizuku the row stays, greyed out, instead of disappearing`() {
        assertEquals(
            KeepOnlineRow.NEEDS_SHIZUKU,
            DeviceControlRules.keepOnlineRow(on = false, revokePending = false, shizukuReady = false, everGranted = true),
        )
        assertEquals(
            KeepOnlineRow.NEEDS_SHIZUKU,
            DeviceControlRules.keepOnlineRow(on = false, revokePending = false, shizukuReady = false, everGranted = false),
        )
    }

    @Test
    fun `with shizuku but no first use the row is greyed out with its own reason`() {
        assertEquals(
            KeepOnlineRow.NEEDS_FIRST_USE,
            DeviceControlRules.keepOnlineRow(on = false, revokePending = false, shizukuReady = true, everGranted = false),
        )
    }

    @Test
    fun `with shizuku and a first use the switch works`() {
        assertEquals(
            KeepOnlineRow.SWITCH,
            DeviceControlRules.keepOnlineRow(on = false, revokePending = false, shizukuReady = true, everGranted = true),
        )
    }

    @Test
    fun `once on, or while a revoke is pending, the switch works without shizuku`() {
        assertEquals(KeepOnlineRow.SWITCH, DeviceControlRules.keepOnlineRow(true, false, false, false))
        assertEquals(KeepOnlineRow.SWITCH, DeviceControlRules.keepOnlineRow(false, true, false, false))
        assertEquals(KeepOnlineRow.SWITCH, DeviceControlRules.keepOnlineRow(true, true, true, true))
    }

    @Test
    fun `the switch works exactly when offered says so`() {
        for (bits in 0 until 16) {
            val on = bits and 1 != 0
            val pending = bits and 2 != 0
            val shizuku = bits and 4 != 0
            val ever = bits and 8 != 0
            assertEquals(
                "on=$on pending=$pending shizuku=$shizuku ever=$ever",
                com.openminis.app.accessibility.AccessibilityKeepOnline.offered(on, pending, shizuku, ever),
                DeviceControlRules.keepOnlineRow(on, pending, shizuku, ever) == KeepOnlineRow.SWITCH,
            )
        }
    }

    @Test
    fun `the greyed row explains itself in every shipped language`() {
        val card = ProductionSources.read("ui/settings/PermissionsDeviceControl.kt")
        assertTrue(card.contains("R.string.a11y_keep_online_unavailable_no_shizuku"))
        assertTrue(card.contains("R.string.a11y_keep_online_unavailable_first_use"))
        assertTrue(card.contains("SettingsSwitch(checked = false, onCheckedChange = {}, enabled = false)"))
    }

    // ── Needs attention ──────────────────────────────────────────────────

    @Test
    fun `repair shows only for a lost grant the user did not take back`() {
        assertTrue(DeviceControlRules.showRepair(A11yServiceState.OFF, everGranted = true, userDisabled = false))
        assertFalse("first run", DeviceControlRules.showRepair(A11yServiceState.OFF, everGranted = false, userDisabled = false))
        assertFalse("user turned it off", DeviceControlRules.showRepair(A11yServiceState.OFF, everGranted = true, userDisabled = true))
        assertFalse(DeviceControlRules.showRepair(A11yServiceState.ON, everGranted = true, userDisabled = false))
        assertFalse(DeviceControlRules.showRepair(A11yServiceState.ENABLED_NOT_RUNNING, everGranted = true, userDisabled = false))
    }

    @Test
    fun `restart shows only for a listed service that is not running, and only when it can be done in place`() {
        assertTrue(DeviceControlRules.showRestart(A11yServiceState.ENABLED_NOT_RUNNING, canRepairInPlace = true))
        assertFalse(DeviceControlRules.showRestart(A11yServiceState.ENABLED_NOT_RUNNING, canRepairInPlace = false))
        assertFalse(DeviceControlRules.showRestart(A11yServiceState.ON, canRepairInPlace = true))
        assertFalse(DeviceControlRules.showRestart(A11yServiceState.OFF, canRepairInPlace = true))
    }

    // ── Device control group ─────────────────────────────────────────────

    @Test
    fun `the shizuku card follows the accessibility card under one header`() {
        val src = ProductionSources.read("ui/settings/OffloadPermissionScreen.kt")
        val a11y = src.indexOf("AccessibilityDeviceCard(")
        val shizuku = src.indexOf("toolName = \"shizuku_cli\"")
        assertTrue(a11y in 0 until shizuku)
        assertTrue(src.contains("header = stringResource(R.string.perm_section_device_control)"))
        // Nothing renders between the two cards.
        val between = src.substring(a11y, shizuku)
        assertEquals(1, Regex("SettingsSection\\(|IntegrationSection\\(").findAll(between).count())
    }

    @Test
    fun `oem autostart and battery live on background, device control links there`() {
        val card = ProductionSources.read("ui/settings/PermissionsDeviceControl.kt")
        assertTrue(card.contains("title = stringResource(R.string.perm_background_keepalive)"))
        assertTrue(card.contains("onClick = onOpenBackground,"))
        assertFalse(card.contains("openOemAutostartSettings"))
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
        val block = nav.substringAfter("composable(Routes.PERMISSIONS) {").substringBefore("composable(Routes.SHIZUKU)")
        assertTrue(block.contains("onOpenBackground = { navController.safeNavigate(Routes.BACKGROUND) }"))
        // The full version stays on Background & notifications, and is the only one.
        assertTrue(ProductionSources.read("ui/settings/BackgroundSettingsScreen.kt").contains("openOemAutostartSettings(activity)"))
        val settingsDir = java.io.File(ProductionSources.mainRoot()!!, "ui/settings")
        val others = settingsDir.walkTopDown().filter {
            it.isFile && it.name != "BackgroundSettingsScreen.kt" && it.readText().contains("openOemAutostartSettings")
        }.map { it.name }.toList()
        assertEquals(emptyList<String>(), others)
    }

    // ── System permissions is an alias ───────────────────────────────────

    @Test
    fun `the old route opens permissions at device control`() {
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
        val alias = nav.substringAfter("composable(Routes.SYSTEM_PERMISSIONS) {").substringBefore("composable(")
        assertTrue(alias.contains("OffloadPermissionScreen("))
        assertTrue(alias.contains("focusDeviceControl = true,"))
        assertFalse(nav.contains("SystemPermissionsScreen"))
        assertFalse(java.io.File(ProductionSources.mainRoot()!!, "ui/settings/SystemPermissionsScreen.kt").exists())
        // The device control group is the one brought into view.
        val screen = ProductionSources.read("ui/settings/OffloadPermissionScreen.kt")
        assertTrue(screen.contains("if (focusDeviceControl) {"))
        assertTrue(
            screen.contains(
                "PermissionsPage.Section.DEVICE_CONTROL -> Column(\n                Modifier.bringIntoViewRequester(deviceControl),",
            ),
        )
    }

    @Test
    fun `every old way in still resolves to the alias`() {
        assertTrue(
            ProductionSources.read("deeplink/DeepLinkHandler.kt")
                .contains("\"system-permissions\" -> DeepLinkAction.OpenSettingsScreen(Routes.SYSTEM_PERMISSIONS)"),
        )
        assertTrue(
            ProductionSources.read("accessibility/KeepOnlineNotifier.kt")
                .contains("SETTINGS_LINK = \"minis://settings/system-permissions\""),
        )
        // A cold-start link still waits for the start destination (FIX-261102-03 D1).
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
        val initial = nav.substringAfter("LaunchedEffect(initialDeepLink) {").substringBefore("when (initialDeepLink)")
        assertTrue(initial.contains("navController.awaitCurrentEntryResumed()"))
    }

    // ── Privacy & data ───────────────────────────────────────────────────

    @Test
    fun `voice correction learning sits with the privacy tools, unchanged`() {
        val src = ProductionSources.read("ui/settings/OffloadPermissionScreen.kt")
        assertTrue(src.contains("PermissionCategory.PRIVACY -> R.string.perm_section_privacy_data"))
        assertTrue(src.contains("if (privacy) VoiceCorrectionRows()"))
        val rows = src.substring(src.indexOf("private fun VoiceCorrectionRows()"))
            .substringBefore("private fun PermissionRow(")
        for (k in listOf(
            "R.string.voice_correction_toggle", "R.string.voice_correction_clear",
            "R.string.voice_correction_clear_title", "R.string.voice_correction_cleared",
            "R.string.voice_correction_consent_not_now",
            ".setEnabled(context, on)",
            ".setPrompted(context, true)", ".clearAllData(context)",
        )) assertTrue(k, rows.contains(k))
        assertEquals("moved, not copied", 1, Regex("private fun VoiceCorrectionRows\\(").findAll(src).count())
    }

    // ── Group order ──────────────────────────────────────────────────────

    @Test
    fun `device control first, privacy and data next, agent self-configuration last`() {
        assertEquals(
            listOf(
                PermissionsPage.Section.DEVICE_CONTROL,
                PermissionsPage.Section.PRIVACY_DATA,
                PermissionsPage.Section.AGENT_SELF_CONFIG,
            ),
            PermissionsPage.sections,
        )
        val src = ProductionSources.read("ui/settings/OffloadPermissionScreen.kt")
        assertTrue(src.contains("for (section in PermissionsPage.sections) when (section) {"))
        // The minis-config switch is in the last group, under its new header.
        val last = src.substring(src.indexOf("PermissionsPage.Section.AGENT_SELF_CONFIG -> {"))
        assertTrue(last.contains("header = stringResource(R.string.perm_section_agent_self_config)"))
        assertTrue(last.contains("MinisConfigPermissionStore.setEnabled(it)"))
        assertEquals(1, Regex("MinisConfigPermissionStore\\.setEnabled\\(it\\)").findAll(src).count())
    }

    @Test
    fun `new strings exist in english and both chinese locales`() {
        val root = ProductionSources.mainRoot()!!
        val keys = listOf(
            "perm_section_device_control",
            "a11y_keep_online_unavailable_no_shizuku",
            "a11y_keep_online_unavailable_first_use",
            "perm_section_privacy_data",
            "perm_section_agent_self_config",
            "perm_background_keepalive",
        )
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = java.io.File(root, "../../../../res/$dir/strings.xml").readText()
            for (k in keys) assertTrue("$dir/$k", xml.contains("name=\"$k\""))
        }
    }
}
