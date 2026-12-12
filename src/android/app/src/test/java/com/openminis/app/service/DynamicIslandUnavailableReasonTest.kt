package com.openminis.app.service

import android.app.Application
import android.content.Intent
import android.provider.Settings
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf

/**
 * [FIX-261031-05, GH #238] The settings screen names which Live Updates
 * condition failed: below Android 16 nothing can be done; on Android 16 the
 * per-app grant may be off, and the screen links to the system page for it.
 *
 * The decision is tested through its pure overload: Robolectric needs Java 21
 * for an SDK 36 sandbox and this build runs on Java 17.
 */
@RunWith(RobolectricTestRunner::class)
class DynamicIslandUnavailableReasonTest {

    private val app: Application = RuntimeEnvironment.getApplication()

    @Test
    fun `below Android 16 the reason is the OS version and the grant is not asked`() {
        var asked = false
        val reason = DynamicIslandSupport.unavailableReason(35) { asked = true; true }
        assertEquals(DynamicIslandSupport.Unavailable.OS_TOO_OLD, reason)
        assertFalse(asked)
    }

    @Test
    fun `on Android 16 without the grant the reason is the grant`() {
        assertEquals(
            DynamicIslandSupport.Unavailable.NOT_ALLOWED,
            DynamicIslandSupport.unavailableReason(36) { false },
        )
    }

    @Test
    fun `on Android 16 with the grant there is no reason`() {
        assertNull(DynamicIslandSupport.unavailableReason(36) { true })
    }

    @Test
    fun `this device's own answer is OS_TOO_OLD below 36`() {
        assertEquals(
            DynamicIslandSupport.Unavailable.OS_TOO_OLD,
            DynamicIslandSupport.unavailableReason(app),
        )
    }

    @Test
    fun `the link opens the promotion page for this package`() {
        DynamicIslandSupport.openPromotionSettings(app)
        val started: Intent = shadowOf(app).nextStartedActivity
        assertEquals("android.settings.APP_NOTIFICATION_PROMOTION_SETTINGS", started.action)
        assertEquals(app.packageName, started.getStringExtra(Settings.EXTRA_APP_PACKAGE))
    }
}
