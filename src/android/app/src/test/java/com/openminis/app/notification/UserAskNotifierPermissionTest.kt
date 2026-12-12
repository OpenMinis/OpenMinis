package com.openminis.app.notification

import android.app.NotificationManager
import android.content.Context
import android.os.Build
import android.os.Looper
import org.robolectric.RuntimeEnvironment
import com.openminis.app.agent.userask.PendingAsk
import com.openminis.app.agent.userask.UserAskCenter
import com.openminis.app.agent.userask.UserAskDismissReason
import com.openminis.app.agent.userask.UserAskParser
import com.openminis.app.agent.userask.UserAskSettings
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestCoroutineScheduler
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * [PAR-261102-03] With the permission off, a question asked while the app is
 * away used to be marked as notified and lost. It is held, and a grant within
 * the wait really posts it.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.TIRAMISU])
class UserAskNotifierPermissionTest {
    private val app: Context get() = RuntimeEnvironment.getApplication()
    private val manager get() = shadowOf(app.getSystemService(NotificationManager::class.java))
    private val scheduler = TestCoroutineScheduler()

    private fun ask(id: String): PendingAsk {
        val request = UserAskParser.parse(
            """{"questions":[{"type":"options","question":"Which?","options":[{"label":"A"},{"label":"B"}]}]}""",
        ).getOrThrow()
        return PendingAsk.create(id, "session-$id", "tool-$id", request.questions, System.currentTimeMillis(), timeoutMinutes = 0)
    }

    private fun idleMain() = shadowOf(Looper.getMainLooper()).idle()

    @Before fun setUp() {
        UserAskCenter.resetForTest()
        UserAskSettings.setNotifyInBackground(app, true)
        UserAskNotifier.permissionDispatcher = StandardTestDispatcher(scheduler)
        UserAskNotifier.install(StringlessContext(app))
        idleMain()
        manager.setNotificationsEnabled(false)
    }

    @After fun tearDown() {
        manager.setNotificationsEnabled(true)
        UserAskCenter.resetForTest()
        idleMain()
    }

    @Test fun `a grant within the wait posts the held question`() {
        UserAskCenter.begin(ask("granted"), ownedByToolCall = false)
        idleMain()
        scheduler.runCurrent()
        assertEquals(setOf("granted"), UserAskNotifier.heldForPermission.value)
        assertEquals(0, manager.size())
        assertNull(UserAskCenter.asks.value["granted"]?.notifiedIndex)

        scheduler.advanceTimeBy(3_000L)
        scheduler.runCurrent()
        manager.setNotificationsEnabled(true)
        scheduler.advanceTimeBy(1_001L)
        scheduler.runCurrent()
        idleMain()

        assertEquals(1, manager.size())
        assertTrue(UserAskNotifier.heldForPermission.value.isEmpty())
        assertEquals(0, UserAskCenter.asks.value["granted"]?.notifiedIndex)
    }

    @Test fun `a question closed during the wait is no longer held`() {
        UserAskCenter.begin(ask("closed"), ownedByToolCall = false)
        idleMain()
        assertEquals(setOf("closed"), UserAskNotifier.heldForPermission.value)
        UserAskCenter.dismiss("closed", UserAskDismissReason.values().first())
        idleMain()
        assertTrue(UserAskNotifier.heldForPermission.value.isEmpty())
        manager.setNotificationsEnabled(true)
        scheduler.advanceTimeBy(61_000L)
        scheduler.runCurrent()
        idleMain()
        assertEquals(0, manager.size())
    }

    @Test fun `past the wait it stays held and says so`() {
        UserAskCenter.begin(ask("late"), ownedByToolCall = false)
        idleMain()
        scheduler.advanceTimeBy(61_000L)
        scheduler.runCurrent()
        idleMain()
        assertEquals(setOf("late"), UserAskNotifier.heldForPermission.value)
        assertEquals(0, manager.size())
    }
}
