package com.openminis.app.accessibility

import org.junit.Assert.assertEquals
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-a11y-force-stop-recovery] Grant-parsing and timeout contract.
 *
 * [AccessibilityRecoveryManager.isRevokedIn] is deliberately pure so the
 * ENABLED_ACCESSIBILITY_SERVICES parsing rules can be exercised on the JVM —
 * there is no Robolectric in this module, so anything touching Context or
 * Settings.Secure is untestable here. The parsing is the part with real risk:
 * a false "revoked" reading puts a repair dialog in front of the user on every
 * single a11y call.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AccessibilityRecoveryManagerTest {

    private val PKG = "com.openminis.app"
    private val CLS = "com.openminis.app.accessibility.MinisAccessibilityService"

    private fun revoked(value: String?) =
        AccessibilityRecoveryManager.isRevokedIn(value, PKG, CLS)

    // ── The prompt closes with its state ─────────────────────────────────

    @Test
    fun `a timed-out prompt clears its state and resolves to cancel`() = runTest {
        val prompt = AccessibilityRecoveryManager.RepairPrompt(shizukuAvailable = true)
        val decision = async { AccessibilityRecoveryManager.awaitDecision(prompt) }
        runCurrent()
        assertEquals(prompt, AccessibilityRecoveryManager.pendingPrompt.value)

        advanceTimeBy(AccessibilityRecoveryManager.PROMPT_TIMEOUT_MS + 1)
        runCurrent()

        assertNull(AccessibilityRecoveryManager.pendingPrompt.value)
        assertEquals(AccessibilityRecoveryManager.Decision.CANCEL, decision.await())
    }

    @Test
    fun `a late answer after the timeout does nothing`() = runTest {
        val prompt = AccessibilityRecoveryManager.RepairPrompt(shizukuAvailable = true)
        val decision = async { AccessibilityRecoveryManager.awaitDecision(prompt) }
        advanceTimeBy(AccessibilityRecoveryManager.PROMPT_TIMEOUT_MS + 1)
        runCurrent()
        AccessibilityRecoveryManager.respond(AccessibilityRecoveryManager.Decision.REPAIR)
        assertEquals(AccessibilityRecoveryManager.Decision.CANCEL, decision.await())
    }

    @Test
    fun `the activity dismisses the dialog whenever the state changes`() {
        val src = com.openminis.app.ProductionSources.read("MainActivity.kt")
        val block = src.substring(src.indexOf("AccessibilityRecoveryManager.pendingPrompt.collect"))
            .substringBefore("showA11yRepairDialog)")
        assertTrue(block.contains("dialog?.dismiss()"))
        assertFalse("nulls must reach the collector", block.contains("filterNotNull"))
    }

    // ── One matcher for every screen ─────────────────────────────────────

    @Test
    fun `no settings screen matches the service list on its own`() {
        for (f in listOf("ui/settings/PermissionsDeviceControl.kt", "ui/settings/OffloadPermissionScreen.kt")) {
            val src = com.openminis.app.ProductionSources.read(f)
            assertFalse(f, src.contains("Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES"))
        }
    }

    @Test
    fun `the shared matcher goes through isRevokedIn`() {
        val src = com.openminis.app.ProductionSources.read("accessibility/AccessibilityRecoveryManager.kt")
        val fn = src.substring(src.indexOf("fun isListed(context: Context)"))
            .substringBefore("/** Drop the debounce")
        assertTrue(fn.contains("!isRevokedIn("))
    }

    // ── Unattended runs do not wait ──────────────────────────────────────

    private val mgr = AccessibilityRecoveryManager

    @Test
    fun `no prompt without a visible app, a dialog host, or during the cooldown`() {
        assertTrue(mgr.shouldPrompt(true, true, nowMs = 100, cooldownUntilMs = 100))
        assertFalse(mgr.shouldPrompt(false, true, nowMs = 100, cooldownUntilMs = 0))
        assertFalse(mgr.shouldPrompt(true, false, nowMs = 100, cooldownUntilMs = 0))
        assertFalse(mgr.shouldPrompt(true, true, nowMs = 99, cooldownUntilMs = 100))
    }

    @Test
    fun `a background call skips the prompt at once`() = runTest {
        mgr.clearPromptCooldown()
        val prompt = AccessibilityRecoveryManager.RepairPrompt(shizukuAvailable = false)
        val result = mgr.serializedPrompt(prompt, { true }, { false }, { 0L })
        assertEquals(AccessibilityRecoveryManager.PromptResult.Skipped, result)
        assertEquals("no virtual time passed", 0L, testScheduler.currentTime)
    }

    @Test
    fun `no dialog host means no prompt even in the foreground`() = runTest {
        mgr.clearPromptCooldown()
        val prompt = AccessibilityRecoveryManager.RepairPrompt(shizukuAvailable = false)
        val result = mgr.serializedPrompt(prompt, { true }, { true }, { 0L })
        assertEquals(AccessibilityRecoveryManager.PromptResult.Skipped, result)
    }

    @Test
    fun `concurrent calls keep the first waiter, and the second skips after a decline`() = runTest {
        mgr.clearPromptCooldown()
        val prompt = AccessibilityRecoveryManager.RepairPrompt(shizukuAvailable = true)
        val host = launch(UnconfinedTestDispatcher(testScheduler)) { mgr.pendingPrompt.collect {} }
        val first = async { mgr.serializedPrompt(prompt, { true }, { true }, { 1_000L }) }
        val second = async { mgr.serializedPrompt(prompt, { true }, { true }, { 1_000L }) }
        runCurrent()

        mgr.respond(AccessibilityRecoveryManager.Decision.CANCEL)

        assertEquals(
            AccessibilityRecoveryManager.PromptResult.Answered(AccessibilityRecoveryManager.Decision.CANCEL),
            first.await(),
        )
        assertEquals(AccessibilityRecoveryManager.PromptResult.Skipped, second.await())
        host.cancel()
        mgr.clearPromptCooldown()
    }

    @Test
    fun `a call that waited behind a repair finds the grant back`() = runTest {
        mgr.clearPromptCooldown()
        val prompt = AccessibilityRecoveryManager.RepairPrompt(shizukuAvailable = true)
        val result = mgr.serializedPrompt(prompt, { false }, { true }, { 0L })
        assertEquals(AccessibilityRecoveryManager.PromptResult.NotNeeded, result)
    }

    // ── What a failed tool call says ─────────────────────────────────────

    @Test
    fun `a never-enabled service is not described as lost`() {
        val msg = AccessibilityRecoveryManager.failureMessage(
            AccessibilityRecoveryManager.GrantCheck.NEVER_ENABLED,
            restricted = false,
        )
        assertTrue(msg.contains("not been enabled yet"))
        assertFalse(msg.contains("revoked"))
        assertFalse(msg.contains("force-stop"))
    }

    @Test
    fun `a revoked grant names the force-stop and the repair route`() {
        val msg = AccessibilityRecoveryManager.failureMessage(
            AccessibilityRecoveryManager.GrantCheck.REVOKED,
            restricted = false,
        )
        assertTrue(msg.contains("revoked"))
        assertTrue(msg.contains("Shizuku"))
    }

    @Test
    fun `a restricted install wins over both other reasons`() {
        for (check in listOf(
            AccessibilityRecoveryManager.GrantCheck.NEVER_ENABLED,
            AccessibilityRecoveryManager.GrantCheck.REVOKED,
        )) {
            val msg = AccessibilityRecoveryManager.failureMessage(check, restricted = true)
            assertTrue(msg.contains("Restricted setting"))
        }
    }

    @Test
    fun `a never-enabled service returns before any prompt`() {
        val src = com.openminis.app.ProductionSources.read("accessibility/AccessibilityRecoveryManager.kt")
        val entry = src.substring(src.indexOf("suspend fun ensureGrantOrPrompt"))
        assertTrue(
            entry.indexOf("return GrantCheck.NEVER_ENABLED") in 0 until entry.indexOf("serializedPrompt("),
        )
    }

    @Test
    fun `a stuck service gets its own message, even on a flagged install`() {
        val msg = AccessibilityRecoveryManager.failureMessage(
            AccessibilityRecoveryManager.GrantCheck.STUCK,
            restricted = true,
        )
        assertTrue(msg.contains("not running"))
        assertFalse(msg.contains("Restricted setting"))
    }

    @Test
    fun `a stuck service is restarted only after the user answers the prompt`() {
        val src = com.openminis.app.ProductionSources.read("accessibility/AccessibilityRecoveryManager.kt")
        val fn = src.substring(src.indexOf("private suspend fun ensureStuckResolved"))
            .substringBefore("private fun appInForeground")
        assertTrue(fn.indexOf("serializedPrompt(") in 0 until fn.indexOf("restartNow(context) -> GrantCheck.USABLE"))
        assertTrue(fn.contains("result.decision != Decision.REPAIR -> GrantCheck.STUCK"))
    }

    @Test
    fun `a repair that wrote the grant but has no service is pending, not usable`() {
        val src = com.openminis.app.ProductionSources.read("accessibility/AccessibilityRecoveryManager.kt")
        val entry = src.substring(src.indexOf("suspend fun ensureGrantOrPrompt"))
        assertTrue(entry.contains("else -> GrantCheck.REPAIR_PENDING"))
    }

    @Test
    fun `the repair route follows what is actually available`() {
        val r = AccessibilityRecoveryManager
        assertEquals(AccessibilityRecoveryManager.RepairRoute.DIRECT, r.repairRouteFor(canWriteDirectly = true, shizukuReady = false))
        assertEquals(AccessibilityRecoveryManager.RepairRoute.DIRECT, r.repairRouteFor(canWriteDirectly = true, shizukuReady = true))
        assertEquals(AccessibilityRecoveryManager.RepairRoute.SHIZUKU, r.repairRouteFor(canWriteDirectly = false, shizukuReady = true))
        assertEquals(AccessibilityRecoveryManager.RepairRoute.MANUAL, r.repairRouteFor(canWriteDirectly = false, shizukuReady = false))
    }

    @Test
    fun `the direct footers do not mention shizuku`() {
        val root = java.io.File(com.openminis.app.ProductionSources.mainRoot(), "../../../../res")
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = root.resolve("$dir/strings.xml").readText()
            for (key in listOf("a11y_repair_footer_direct", "a11y_restart_footer_direct")) {
                val text = Regex("name=\"$key\">(.*?)</string>").find(xml)!!.groupValues[1]
                assertFalse("$dir/$key", text.contains("Shizuku"))
            }
        }
    }

    // ── Shell commands stay off the main thread ──────────────────────────

    @Test
    fun `both privileged entry points hop to the IO dispatcher`() {
        val src = com.openminis.app.ProductionSources::read
        assertTrue(
            src("accessibility/AccessibilityRecoveryManager.kt").contains(
                "suspend fun repairWithShizuku(context: Context): Boolean = withContext(Dispatchers.IO)",
            ),
        )
        assertTrue(
            src("accessibility/AccessibilityRecoveryManager.kt").contains(
                "suspend fun restartNow(context: Context): Boolean = withContext(Dispatchers.IO)",
            ),
        )
        assertTrue(
            src("accessibility/RestrictedSettingsManager.kt").contains(
                "suspend fun clearWithShizuku(context: Context): Boolean = withContext(Dispatchers.IO)",
            ),
        )
    }

    // ── Reading the list before rewriting it ─────────────────────────────

    @Test
    fun `a failed read is reported as failed, not as an empty list`() {
        val read = AccessibilityRecoveryManager.readEnabledServices {
            throw SecurityException("denied")
        }
        assertEquals(AccessibilityRecoveryManager.EnabledRead.Failed, read)
    }

    @Test
    fun `an unset key is a value, not a failure`() {
        val read = AccessibilityRecoveryManager.readEnabledServices { null }
        assertEquals(AccessibilityRecoveryManager.EnabledRead.Value(null), read)
    }

    @Test
    fun `merging keeps every other service and adds ours last`() {
        assertEquals(
            "a/.A:b/.B:$PKG/$CLS",
            AccessibilityRecoveryManager.mergedEnabledList("a/.A: b/.B", "$PKG/$CLS"),
        )
        assertEquals("$PKG/$CLS", AccessibilityRecoveryManager.mergedEnabledList(null, "$PKG/$CLS"))
    }

    @Test
    fun `the repair path stops on a failed read before any write`() {
        val src = com.openminis.app.ProductionSources.read("accessibility/AccessibilityRecoveryManager.kt")
        val repair = src.substring(src.indexOf("suspend fun repairWithShizuku"))
        val failed = repair.indexOf("EnabledRead.Failed ->")
        assertTrue(failed in 0 until repair.indexOf("ShizukuManager.runProcess"))
        assertTrue(repair.substring(failed, repair.indexOf("ShizukuManager.runProcess")).contains("return false"))
        assertFalse(repair.contains("emptyList()"))
    }

    // ── The force-stop signature ─────────────────────────────────────────

    @Test
    fun `null value reads as revoked`() {
        // Exactly what force-stop leaves behind (verified on Pixel 4a / A13).
        assertTrue(revoked(null))
    }

    @Test
    fun `empty value reads as revoked`() {
        assertTrue(revoked(""))
        assertTrue(revoked("   "))
    }

    // ── Healthy grants must NOT read as revoked ──────────────────────────

    @Test
    fun `fully qualified entry is recognized`() {
        assertFalse(revoked("$PKG/$CLS"))
    }

    @Test
    fun `abbreviated entry is recognized`() {
        // The framework normalizes to this form when it rewrites the value.
        // This is the regression that would otherwise loop the repair prompt.
        assertFalse(revoked("$PKG/.accessibility.MinisAccessibilityService"))
    }

    @Test
    fun `case differences are tolerated`() {
        assertFalse(revoked("$PKG/$CLS".uppercase()))
    }

    @Test
    fun `entry surrounded by whitespace is recognized`() {
        assertFalse(revoked("  $PKG/$CLS  "))
    }

    // ── Coexistence with other services ──────────────────────────────────

    @Test
    fun `ours found among several enabled services`() {
        val talkback = "com.google.android.marvin.talkback/.TalkBackService"
        val bitwarden = "com.x8bit.bitwarden/com.x8bit.bitwarden.Accessibility.AccessibilityService"
        assertFalse(revoked("$talkback:$PKG/$CLS:$bitwarden"))
    }

    @Test
    fun `other services present but ours absent reads as revoked`() {
        // The exact post-force-stop state observed when two services were
        // enabled and only Minis was stopped: the framework surgically removed
        // ours and kept TalkBack.
        val talkback = "com.google.android.marvin.talkback/.TalkBackService"
        assertTrue(revoked(talkback))
    }

    @Test
    fun `a different package with a same-named class does not match`() {
        assertTrue(revoked("com.other.app/com.openminis.app.accessibility.MinisAccessibilityService"))
    }

    @Test
    fun `our package with a different service class does not match`() {
        assertTrue(revoked("$PKG/$PKG.accessibility.SomeOtherService"))
    }

    // ── Timeout contract ─────────────────────────────────────────────────

    @Test
    fun `prompt timeout is 60 seconds`() {
        // Spec'd value. Asserted so a casual edit to the constant trips a test
        // rather than silently changing how long an agent turn can stall.
        assertEquals(60_000L, AccessibilityRecoveryManager.PROMPT_TIMEOUT_MS)
    }

    // ── Idempotence of the UI callback ───────────────────────────────────

    @Test
    fun `respond without a pending prompt is a no-op`() {
        // The dialog host can fire respond() after a timeout already resolved
        // the continuation (button tap racing the 60s expiry). That must not
        // throw or resume a dead continuation.
        AccessibilityRecoveryManager.respond(AccessibilityRecoveryManager.Decision.CANCEL)
        AccessibilityRecoveryManager.respond(AccessibilityRecoveryManager.Decision.REPAIR)
        assertEquals(null, AccessibilityRecoveryManager.pendingPrompt.value)
    }
}
