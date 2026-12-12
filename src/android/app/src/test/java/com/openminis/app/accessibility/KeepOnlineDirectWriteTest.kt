package com.openminis.app.accessibility

import android.Manifest
import android.app.Application
import android.provider.Settings
import com.openminis.app.accessibility.AccessibilityRecoveryManager.EnabledRead
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** [FEAT-261102-01] The direct writer against real Settings.Secure semantics. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class KeepOnlineDirectWriteTest {

    private val app: Application = RuntimeEnvironment.getApplication()
    private val key = Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES

    private fun list() = Settings.Secure.getString(app.contentResolver, key)
    private fun master() = Settings.Secure.getInt(app.contentResolver, Settings.Secure.ACCESSIBILITY_ENABLED, -1)
    private fun access() = AccessibilityKeepOnline.directAccess(app)

    private fun allow() {
        shadowOf(app).grantPermissions(Manifest.permission.WRITE_SECURE_SETTINGS)
        AccessibilityKeepOnline.setSwitchForTest(true)
    }

    @After fun off() = AccessibilityKeepOnline.setSwitchForTest(false)

    @Test
    fun `no write without the switch, even when the permission is held`() {
        shadowOf(app).grantPermissions(Manifest.permission.WRITE_SECURE_SETTINGS)
        assertFalse(access().write("a/.A"))
        assertEquals(null, list())
    }

    @Test
    fun `no write without the permission, even when the switch is on`() {
        AccessibilityKeepOnline.setSwitchForTest(true)
        assertFalse(access().write("a/.A"))
        assertEquals(null, list())
    }

    @Test
    fun `a write stores the list and turns the master switch on`() {
        allow()
        assertTrue(access().write("a/.A:b/.B"))
        assertEquals("a/.A:b/.B", list())
        assertEquals(1, master())
    }

    @Test
    fun `an empty list clears the key and the master switch`() {
        allow()
        access().write("a/.A")
        assertTrue(access().write(""))
        assertEquals(null, list())
        assertEquals(0, master())
    }

    @Test
    fun `reads pass the list through, unset included`() {
        assertEquals(EnabledRead.Value(null), access().read())
    }
}
