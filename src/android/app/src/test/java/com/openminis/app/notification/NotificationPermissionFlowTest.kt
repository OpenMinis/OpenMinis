package com.openminis.app.notification

import android.content.Context
import android.os.Build
import androidx.core.app.NotificationManagerCompat
import com.openminis.app.notification.NotificationPermissionFlow.Route
import com.openminis.app.offload.OffloadPermissionManager
import com.openminis.app.offload.OffloadPermissionManager.AndroidPermissionResult
import com.openminis.app.offload.OffloadPermissionManager.SettingsGateDecision
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** [PAR-261102-03] The 60 s / 2 s wait, and which way a missing permission is asked for. */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.TIRAMISU])
class NotificationPermissionFlowTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val manager get() = shadowOf(app.getSystemService(android.app.NotificationManager::class.java))

    @Before fun setUp() {
        OffloadPermissionManager.init(app)
        OffloadPermissionManager.rationaleProbe = null
        app.getSharedPreferences("offload_permissions_asked", Context.MODE_PRIVATE).edit().clear().commit()
        manager.setNotificationsEnabled(false)
    }

    @After fun tearDown() {
        OffloadPermissionManager.rationaleProbe = null
        manager.setNotificationsEnabled(true)
    }

    @Test fun `the wait is 60 s, looked at every 2 s`() {
        assertEquals(60_000L, OffloadPermissionManager.NOTIF_PERMISSION_WAIT_MS)
        assertEquals(2_000L, OffloadPermissionManager.NOTIF_PERMISSION_POLL_MS)
    }

    @Test fun `granted by the third look - true after about 4 s`() = runTest {
        var looks = 0
        val granted = OffloadPermissionManager.pollForPermissionGrant({ ++looks == 3 })
        assertTrue(granted)
        assertEquals(3, looks)
        assertEquals(4_000L, currentTime)
    }

    @Test fun `never granted - false after 60 s`() = runTest {
        var looks = 0
        val granted = OffloadPermissionManager.pollForPermissionGrant({ looks++; false })
        assertFalse(granted)
        assertEquals(60_000L, currentTime)
        assertEquals(30, looks)
    }

    @Test fun `a person's tool keeps the short poll`() = runTest {
        assertFalse(OffloadPermissionManager.pollForGrantRace { false })
        assertEquals(5_000L, currentTime)
    }

    @Test fun `route`() {
        assertEquals(Route.GRANTED, NotificationPermissionFlow.route(true, false, true, false))
        assertEquals(Route.DIALOG, NotificationPermissionFlow.route(false, true, asked = false, rationale = false))
        assertEquals(Route.DIALOG, NotificationPermissionFlow.route(false, true, asked = true, rationale = true))
        assertEquals(Route.SETTINGS, NotificationPermissionFlow.route(false, true, asked = true, rationale = false))
        assertEquals(Route.WAIT, NotificationPermissionFlow.route(false, false, asked = true, rationale = true))
    }

    @Test fun `refused for good - straight to the gate, the dialog is never requested`() = runTest {
        OffloadPermissionManager.markPermissionAsked(app, NotificationPermissionFlow.PERMISSION)
        OffloadPermissionManager.rationaleProbe = { false }
        val r = async { NotificationPermissionFlow.ensure(StringlessContext(app), foreground = { true }) }
        runCurrent()
        assertNull(OffloadPermissionManager.pendingAndroidPermission.value)
        val gate = assertNotNull2(OffloadPermissionManager.pendingSettingsGate.value)
        assertEquals(NotificationPermissionFlow.PERMISSION, gate.id)
        OffloadPermissionManager.respondToSettingsGate(gate, SettingsGateDecision.CANCEL)
        assertEquals(AndroidPermissionResult.DENIED, r.await())
        assertEquals(0L, currentTime)
    }

    @Test fun `first ask refused - the gate comes after the 60 s wait`() = runTest {
        val r = async { NotificationPermissionFlow.ensure(StringlessContext(app), foreground = { true }) }
        runCurrent()
        assertNotNull(OffloadPermissionManager.pendingAndroidPermission.value)
        OffloadPermissionManager.respondToAndroidPermission(AndroidPermissionResult.DENIED)
        advanceTimeBy(59_000L)
        runCurrent()
        assertNull(OffloadPermissionManager.pendingSettingsGate.value)
        advanceTimeBy(1_001L)
        runCurrent()
        val gate = assertNotNull2(OffloadPermissionManager.pendingSettingsGate.value)
        OffloadPermissionManager.respondToSettingsGate(gate, SettingsGateDecision.CANCEL)
        assertEquals(AndroidPermissionResult.DENIED, r.await())
    }

    @Test fun `refused, then granted in the wait - done within one look, no gate`() = runTest {
        val r = async { NotificationPermissionFlow.ensure(StringlessContext(app), foreground = { true }) }
        runCurrent()
        OffloadPermissionManager.respondToAndroidPermission(AndroidPermissionResult.DENIED)
        advanceTimeBy(3_000L)
        manager.setNotificationsEnabled(true)
        assertTrue(NotificationManagerCompat.from(app).areNotificationsEnabled())
        assertEquals(AndroidPermissionResult.GRANTED, r.await())
        assertEquals(4_000L, currentTime)
        assertNull(OffloadPermissionManager.pendingSettingsGate.value)
    }

    @Test fun `with the app away nothing is shown, it only waits`() = runTest {
        val r = async { NotificationPermissionFlow.ensure(StringlessContext(app), foreground = { false }) }
        runCurrent()
        assertNull(OffloadPermissionManager.pendingAndroidPermission.value)
        assertNull(OffloadPermissionManager.pendingSettingsGate.value)
        assertEquals(AndroidPermissionResult.TIMEOUT, r.await())
        assertEquals(60_000L, currentTime)
    }

    @Test fun `a blocked notifier says why, once per id`() {
        NotificationPermissionFlow.noteBlocked("task-finished", "abc", nowMs = 1L)
        NotificationPermissionFlow.noteBlocked("task-finished", "abc", nowMs = 2L)
        val b = NotificationPermissionFlow.blocked.value
        assertEquals("task-finished", b?.source)
        assertEquals(2L, b?.atMs)
    }

    private fun <T : Any> assertNotNull2(v: T?): T {
        assertNotNull(v)
        return v!!
    }
}
