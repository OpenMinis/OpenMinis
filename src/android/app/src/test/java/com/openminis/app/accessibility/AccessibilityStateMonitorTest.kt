package com.openminis.app.accessibility

import com.openminis.app.ProductionSources
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AccessibilityStateMonitorTest {

    private val monitor = AccessibilityStateMonitor

    @Test
    fun `listed and connected decide the three states`() {
        assertEquals(A11yServiceState.OFF, monitor.stateOf(listed = false, connected = false))
        assertEquals(A11yServiceState.ENABLED_NOT_RUNNING, monitor.stateOf(listed = true, connected = false))
        assertEquals(A11yServiceState.ON, monitor.stateOf(listed = true, connected = true))
    }

    @Test
    fun `a connected service is on even if the list could not be read`() {
        assertEquals(A11yServiceState.ON, monitor.stateOf(listed = false, connected = true))
    }

    @Test
    fun `the service publishes itself only once connected`() {
        val src = ProductionSources.read("accessibility/MinisAccessibilityService.kt")
        val onCreate = src.substring(src.indexOf("override fun onCreate()"))
            .substringBefore("override fun onServiceConnected()")
        assertFalse(onCreate.contains("_instance = this"))
        val onConnected = src.substring(src.indexOf("override fun onServiceConnected()"))
            .substringBefore("override fun onAccessibilityEvent")
        assertTrue(onConnected.contains("_instance = this"))
        assertTrue(onConnected.contains("AccessibilityStateMonitor.onConnected()"))
    }

    @Test
    fun `unbinding clears the instance before the service is destroyed`() {
        val src = ProductionSources.read("accessibility/MinisAccessibilityService.kt")
        val onUnbind = src.substring(src.indexOf("override fun onUnbind"))
            .substringBefore("private fun detach()")
        assertTrue(onUnbind.contains("detach()"))
        assertTrue(onUnbind.contains("AppLogger.info"))
    }

    @Test
    fun `the settings screens follow the monitor instead of polling`() {
        for (f in listOf("ui/settings/PermissionsDeviceControl.kt")) {
            val src = ProductionSources.read(f)
            assertTrue(f, src.contains("AccessibilityStateMonitor.state.collectAsState()"))
            assertFalse(f, src.contains("delay(1000)"))
        }
    }

    @Test
    fun `the monitor observes the list and starts with the app`() {
        val src = ProductionSources.read("accessibility/AccessibilityStateMonitor.kt")
        assertTrue(src.contains("Settings.Secure.getUriFor(Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)"))
        assertTrue(ProductionSources.read("MinisApp.kt").contains("AccessibilityStateMonitor.start(this)"))
    }

    // ── Startup check ────────────────────────────────────────────────────

    private fun loss(
        everGranted: Boolean = true,
        listed: Boolean = true,
        connectedAtStart: Boolean = false,
        connectedSoon: Boolean = false,
    ) = monitor.classifyLoss(everGranted, listed, connectedAtStart, connectedSoon)

    @Test
    fun `a service that was never enabled is not a loss`() {
        assertNull(loss(everGranted = false, listed = false))
    }

    @Test
    fun `a healthy start is not a loss`() {
        assertNull(loss(connectedAtStart = true))
        assertNull(loss(connectedSoon = true))
    }

    @Test
    fun `gone from the list is a removal, listed but never bound is unbound`() {
        assertEquals(A11yLoss.REMOVED, loss(listed = false))
        assertEquals(A11yLoss.UNBOUND, loss(listed = true))
    }

    @Test
    fun `the wait is about five seconds`() {
        assertEquals(5_000L, AccessibilityStateMonitor.START_CHECK_WAIT_MS)
    }

    @Test
    fun `a stored record survives parsing and junk does not`() {
        assertEquals(
            AccessibilityRecoveryManager.LossRecord(A11yLoss.UNBOUND, 42L),
            AccessibilityRecoveryManager.parseLoss("UNBOUND", 42L),
        )
        assertNull(AccessibilityRecoveryManager.parseLoss(null, 0L))
        assertNull(AccessibilityRecoveryManager.parseLoss("FROM_THE_FUTURE", 1L))
    }

    @Test
    fun `service status reports the state and the last loss`() {
        val src = ProductionSources.read("sandbox/offload/AccessibilityOffloadHandler.kt")
        assertTrue(src.contains(".put(\"state\", AccessibilityStateMonitor.state.value.name)"))
        assertTrue(src.contains(".put(\"lastLoss\""))
    }

    // ── The user's own choice ────────────────────────────────────────────

    @Test
    fun `losing the entry while alive is the user's removal`() {
        assertTrue(monitor.isUserRemoval(wasListed = true, nowListed = false, ownWriteActive = false))
    }

    @Test
    fun `the first read is not a removal`() {
        assertFalse(monitor.isUserRemoval(wasListed = null, nowListed = false, ownWriteActive = false))
    }

    @Test
    fun `being added or staying listed is not a removal`() {
        assertFalse(monitor.isUserRemoval(wasListed = false, nowListed = true, ownWriteActive = false))
        assertFalse(monitor.isUserRemoval(wasListed = true, nowListed = true, ownWriteActive = false))
        assertFalse(monitor.isUserRemoval(wasListed = false, nowListed = false, ownWriteActive = false))
    }

    @Test
    fun `our own rewrite is not a removal`() {
        assertFalse(monitor.isUserRemoval(wasListed = true, nowListed = false, ownWriteActive = true))
    }

    @Test
    fun `a user-disabled service gets a plain message and no prompt`() {
        val msg = AccessibilityRecoveryManager.failureMessage(
            AccessibilityRecoveryManager.GrantCheck.USER_DISABLED,
            restricted = false,
        )
        assertTrue(msg.contains("turned off in system Settings"))
        assertFalse(msg.contains("Shizuku"))
        val src = ProductionSources.read("accessibility/AccessibilityRecoveryManager.kt")
        val entry = src.substring(src.indexOf("suspend fun ensureGrantOrPrompt"))
        assertTrue(entry.indexOf("return GrantCheck.USER_DISABLED") in 0 until entry.indexOf("serializedPrompt("))
    }

    @Test
    fun `connecting again clears the choice, and the repair row respects it`() {
        val mgr = ProductionSources.read("accessibility/AccessibilityRecoveryManager.kt")
        val mark = mgr.substring(mgr.indexOf("fun markGranted")).substringBefore("private const val")
        assertTrue(mark.contains("setUserDisabled(context, false)"))
        assertTrue(
            ProductionSources.read("ui/settings/PermissionsDeviceControl.kt")
                .contains("userDisabled = AccessibilityRecoveryManager.isUserDisabled(context),"),
        )
    }

    // ── A disappearance has to last ──────────────────────────────────────

    @Test
    fun `an entry that comes back within the window was never removed`() = runTest {
        assertFalse(monitor.confirmRemoval(1_500, reread = { true }, ownWriteActive = { false }))
    }

    @Test
    fun `an entry still gone after the window counts`() = runTest {
        assertTrue(monitor.confirmRemoval(1_500, reread = { false }, ownWriteActive = { false }))
        assertEquals(1_500L, testScheduler.currentTime)
    }

    @Test
    fun `a failed re-read or our own write decides nothing`() = runTest {
        assertFalse(monitor.confirmRemoval(1_500, reread = { null }, ownWriteActive = { false }))
        assertFalse(monitor.confirmRemoval(1_500, reread = { false }, ownWriteActive = { true }))
    }

    @Test
    fun `the window is between one and two seconds`() {
        assertTrue(AccessibilityStateMonitor.REMOVAL_CONFIRM_MS in 1_000L..2_000L)
    }

    @Test
    fun `a disconnect re-reads the list before publishing`() {
        val src = ProductionSources.read("accessibility/AccessibilityStateMonitor.kt")
        val fn = src.substring(src.indexOf("internal fun onDisconnected()")).substringBefore("/**")
        assertTrue(fn.contains("refreshListed(app)"))
    }

    @Test
    fun `nothing marks the user's choice before the confirmation`() {
        val src = ProductionSources.read("accessibility/AccessibilityStateMonitor.kt")
        val refresh = src.substring(src.indexOf("private fun refreshListed")).substringBefore("private suspend fun settleRemoval")
        assertFalse(refresh.contains("setUserDisabled"))
    }
}
