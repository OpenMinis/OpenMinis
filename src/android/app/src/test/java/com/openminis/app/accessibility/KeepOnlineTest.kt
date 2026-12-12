package com.openminis.app.accessibility

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-261102-01] The "keep accessibility online" switch: what it may hold and
 * what it may do with it.
 */
class KeepOnlineTest {

    private val mainDir get() = File(ProductionSources.mainRoot(), "../../../..")

    @Test
    fun `the manifest declares the secure-settings permission as a protected one`() {
        val manifest = File(mainDir, "AndroidManifest.xml").readText()
        val decl = manifest.substring(manifest.indexOf("android.permission.WRITE_SECURE_SETTINGS"))
            .substringBefore("/>")
        assertTrue(decl.contains("tools:ignore=\"ProtectedPermissions\""))
    }

    private val keepOnlineSrc get() = ProductionSources.read("accessibility/AccessibilityKeepOnline.kt")

    @Test
    fun `the switch is off by default and gates every write`() {
        assertTrue(keepOnlineSrc.contains("getBoolean(KEY_ON, false)"))
        assertTrue(AccessibilityKeepOnline.mayWrite(switchOn = true, holdsPermission = true))
        assertFalse("a leftover grant is not consent", AccessibilityKeepOnline.mayWrite(false, true))
        assertFalse(AccessibilityKeepOnline.mayWrite(true, false))
    }

    @Test
    fun `grant and revoke pass argv and the grant is read back`() {
        val src = keepOnlineSrc
        assertTrue(src.contains("arrayOf(\"pm\", \"grant\", context.packageName, Manifest.permission.WRITE_SECURE_SETTINGS)"))
        assertTrue(src.contains("arrayOf(\"pm\", \"revoke\", context.packageName, Manifest.permission.WRITE_SECURE_SETTINGS)"))
        val enable = src.substring(src.indexOf("suspend fun enable"))
        assertTrue(enable.indexOf("if (!holdsPermission(context))") in 0 until enable.indexOf("putBoolean(KEY_ON, true)"))
    }

    @Test
    fun `turning off commits the state before the revoke runs`() {
        val disable = keepOnlineSrc.substring(keepOnlineSrc.indexOf("suspend fun disable"))
        assertTrue(disable.indexOf(".commit()") in 0 until disable.indexOf("finishPendingRevoke(context)"))
    }

    @Test
    fun `the switch appears only after shizuku and a first use, and is not in onboarding`() {
        val src = ProductionSources.read("ui/settings/PermissionsDeviceControl.kt")
        assertTrue(src.contains("val everGranted = AccessibilityRecoveryManager.hasEverBeenGranted(context)"))
        assertFalse(AccessibilityKeepOnline.offered(on = false, revokePending = false, shizukuReady = false, everGranted = true))
        val onboarding = ProductionSources.mainRoot()!!.walkTopDown()
            .filter { it.isFile && it.name.contains("Onboarding") }
        assertFalse(onboarding.any { it.readText().contains("AccessibilityKeepOnline") })
    }

    @Test
    fun `every user-facing string exists in english and both chinese locales`() {
        val keys = Regex("R\\.string\\.(a11y_keep_online_\\w+)")
            .findAll(
                ProductionSources.read("ui/settings/PermissionsDeviceControl.kt") +
                    ProductionSources.read("ui/settings/OffloadPermissionScreen.kt"),
            )
            .map { it.groupValues[1] }.toSet()
        assertTrue(keys.size >= 19)
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = File(mainDir, "res/$dir/strings.xml").readText()
            for (k in keys) assertTrue("$dir/$k", xml.contains("name=\"$k\""))
        }
    }

    // ── Notifications ────────────────────────────────────────────────────

    private val notifierSrc get() = ProductionSources.read("accessibility/KeepOnlineNotifier.kt")

    @Test
    fun `every finished auto repair is reported, either way`() {
        assertTrue(
            keepOnlineSrc.contains(
                "if (ok) KeepOnlineNotifier.restored(context) else KeepOnlineNotifier.failed(context)",
            ),
        )
    }

    @Test
    fun `the notification is low priority and is not gated on the task preference`() {
        assertTrue(notifierSrc.contains("NotificationManager.IMPORTANCE_LOW"))
        assertTrue(notifierSrc.contains("NotificationCompat.PRIORITY_LOW"))
        assertFalse(notifierSrc.contains("taskNotificationsEnabled"))
    }

    @Test
    fun `the restored notification offers view and stop, and stop turns the switch off`() {
        assertTrue(notifierSrc.contains("a11y_keep_online_action_view"))
        assertTrue(notifierSrc.contains("a11y_keep_online_action_stop"))
        val receiver = notifierSrc.substring(notifierSrc.indexOf("class KeepOnlineActionReceiver"))
        assertTrue(receiver.contains("AccessibilityKeepOnline.disable(app)"))
    }

    @Test
    fun `the stop receiver is private to the app`() {
        val manifest = File(mainDir, "AndroidManifest.xml").readText()
        val decl = manifest.substring(manifest.indexOf(".accessibility.KeepOnlineActionReceiver"))
            .substringBefore("/>")
        assertTrue(decl.contains("android:exported=\"false\""))
    }

    @Test
    fun `the failure notification raises the existing prompt`() {
        val activity = ProductionSources.read("MainActivity.kt")
        assertTrue(activity.contains("KeepOnlineNotifier.EXTRA_PROMPT_REPAIR"))
        assertTrue(activity.contains("AccessibilityRecoveryManager.promptFromUser(applicationContext)"))
    }

    @Test
    fun `the settings link resolves to the system permissions screen`() {
        assertTrue(
            ProductionSources.read("deeplink/DeepLinkHandler.kt")
                .contains("\"system-permissions\" -> DeepLinkAction.OpenSettingsScreen(Routes.SYSTEM_PERMISSIONS)"),
        )
    }

    // ── Diagnostics ──────────────────────────────────────────────────────

    @Test
    fun `the diagnostic line reports the state, the switch, the grant and the outcomes`() {
        val line = AccessibilityKeepOnline.diagnosticsLine(
            state = A11yServiceState.ENABLED_NOT_RUNNING,
            switchOn = true,
            permissionHeld = true,
            lastRepair = AccessibilityKeepOnline.LastRepair(ok = false, atMs = 7),
            lastLoss = AccessibilityRecoveryManager.LossRecord(A11yLoss.UNBOUND, 5),
        )
        assertEquals(
            "ENABLED_NOT_RUNNING, keepOnline=true, permission=true, " +
                "lastAutoRepair=failed@7, lastLoss=UNBOUND@5",
            line,
        )
    }

    @Test
    fun `the diagnostic line reads plainly with nothing recorded`() {
        val line = AccessibilityKeepOnline.diagnosticsLine(A11yServiceState.OFF, false, false, null, null)
        assertTrue(line.contains("lastAutoRepair=none, lastLoss=none"))
    }

    @Test
    fun `service status reports the switch, the grant and the last repair`() {
        val src = ProductionSources.read("sandbox/offload/AccessibilityOffloadHandler.kt")
        assertTrue(src.contains(".put(\"keepOnline\", JSONObject()"))
        assertTrue(src.contains(".put(\"lastAutoRepair\""))
    }

    @Test
    fun `a cold-start link waits for the start destination before navigating`() {
        val src = ProductionSources.read("ui/navigation/AppNavigation.kt")
        val effect = src.substring(src.indexOf("LaunchedEffect(initialDeepLink)"))
            .substringBefore("is DeepLinkAction.OpenTerminal")
        assertTrue(effect.contains("navController.awaitCurrentEntryResumed()"))
        val helper = ProductionSources.read("ui/navigation/SafeNavigate.kt")
        assertTrue(helper.contains("it.isAtLeast(Lifecycle.State.RESUMED)"))
    }

    @Test
    fun `a notification's body adds to its title in every language`() {
        val xmlDirs = listOf("values", "values-zh", "values-zh-rTW")
        for (dir in xmlDirs) {
            val xml = File(mainDir, "res/$dir/strings.xml").readText()
            fun text(key: String) = Regex("name=\"$key\">(.*?)</string>").find(xml)!!.groupValues[1]
            assertTrue(dir, text("a11y_keep_online_restored") != text("a11y_keep_online_restored_body"))
            assertTrue(dir, text("a11y_keep_online_failed") != text("a11y_keep_online_failed_body"))
        }
        assertTrue(notifierSrc.contains(".setContentText(body)"))
    }

    // ── A pending revoke stays visible ───────────────────────────────────

    @Test
    fun `the row stays while a revoke is pending and says so`() {
        val src = ProductionSources.read("ui/settings/PermissionsDeviceControl.kt")
        assertTrue(src.contains("revokePending = keepOnlineRevokePending,"))
        assertTrue(src.contains("if (keepOnlineRevokePending) R.string.a11y_keep_online_revoke_pending"))
    }

    @Test
    fun `the notification path reports a pending revoke too`() {
        val receiver = notifierSrc.substring(notifierSrc.indexOf("class KeepOnlineActionReceiver"))
        assertTrue(receiver.contains("KeepOnlineNotifier.revokePending(app)"))
    }

    @Test
    fun `the pending state follows the permission and survives a restart`() {
        val src = keepOnlineSrc
        val finish = src.substring(src.indexOf("private fun finishPendingRevoke"))
        assertTrue(finish.contains("_revokePending.value = stillHeld"))
        val start = src.substring(src.indexOf("fun start(context: Context)")).substringBefore("scope.launch {\n            // A process")
        assertTrue(start.contains("finishPendingRevoke(app)"))
    }

    @Test
    fun `turning the switch back on keeps a held grant without shizuku`() {
        val enable = keepOnlineSrc.substring(keepOnlineSrc.indexOf("suspend fun enable"))
        assertTrue(
            enable.indexOf("if (!holdsPermission(context)) {") in
                0 until enable.indexOf("ShizukuManager.isReady()"),
        )
    }

    @Test
    fun `the copy makes no absolute promise and states the force-stop exception`() {
        val zh = File(mainDir, "res/values-zh/strings.xml").readText()
        assertFalse(zh.contains("不再因无障碍掉线而失败"))
        assertTrue(zh.contains("更少因无障碍掉线而失败"))
        assertTrue(zh.contains("重启后最多恢复一次并通知你"))
        val en = File(mainDir, "res/values/strings.xml").readText()
        assertFalse(en.contains("no longer fail because accessibility dropped"))
    }

    // [FIX-261104-07] The switch lived on a page no settings row opened.
    @Test
    fun `the switch is offered under one rule`() {
        assertTrue(AccessibilityKeepOnline.offered(on = false, revokePending = false, shizukuReady = true, everGranted = true))
        assertFalse(AccessibilityKeepOnline.offered(on = false, revokePending = false, shizukuReady = true, everGranted = false))
        assertFalse(AccessibilityKeepOnline.offered(on = false, revokePending = false, shizukuReady = false, everGranted = true))
        assertTrue("on: still offered so it can be turned off", AccessibilityKeepOnline.offered(true, false, false, false))
        assertTrue("revoke pending", AccessibilityKeepOnline.offered(false, true, false, false))
    }

    @Test
    fun `settings permissions carries the switch, under the same rule`() {
        // [FEAT-261104-07] The switch itself now sits in the accessibility
        // card; whether it works is still decided by offered() alone.
        val card = ProductionSources.read("ui/settings/PermissionsDeviceControl.kt")
        assertTrue(card.contains("AccessibilityKeepOnline.offered("))
        assertTrue(card.contains("AccessibilityKeepOnline.enable(context)"))
        assertTrue(card.contains("AccessibilityKeepOnline.disable(context)"))
        val perm = ProductionSources.read("ui/settings/OffloadPermissionScreen.kt")
        assertTrue(perm.contains("AccessibilityDeviceCard("))
        assertFalse(perm.contains("onOpenKeepOnline"))
    }
}
