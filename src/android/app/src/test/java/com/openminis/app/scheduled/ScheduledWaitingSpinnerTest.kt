package com.openminis.app.scheduled

import com.openminis.app.ProductionSources
import com.openminis.app.service.SessionActivityTracker
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261108-12] A chat waiting on its own scheduled follow-up is marked on
 * the home list for the whole wait (`sessionsKeptActiveBySchedule`, no
 * countdown). Settings > Background's countdown lead (FIX-261025-03) only
 * decides when the foreground service and the ongoing notification come up.
 *
 * [FIX-261124-06] The mark is no longer the spinner: a waiting chat shows a
 * still clock badge (awaitingScheduleSessions) and spins only while it works
 * (spinningSessions), as on Windows. Keep-alive is unchanged.
 */
class ScheduledWaitingSpinnerTest {

    private val now = 1_800_000_000_000L
    private val minute = 60_000L

    /** An AFTER task due [delaySec] from [now], following up in [target]. */
    private fun after(delaySec: Long, id: String = "a", target: String = "S", creator: String? = "S") = ScheduledTask(
        id = id, label = "later", timeOfDayHour = 9, timeOfDayMinute = 0,
        repeatMode = ScheduledRepeatMode.ONCE, customDays = emptySet(), prompt = "p",
        targetMode = ScheduledTargetMode.AppendToSession(target), enabled = true,
        triggerKind = ScheduledTriggerKind.AFTER, delaySec = delaySec, anchorMs = now,
        creatorSessionId = creator,
    )

    @After fun reset() {
        SessionActivityTracker.setPlannedSessions(emptySet())
        SessionActivityTracker.setWaitingSessions(emptySet())
        SessionActivityTracker.setFiringSessions(emptySet())
        SessionActivityTracker.setScheduledSessions(emptySet())
        SessionActivityTracker.setInactive("S")
    }

    // ── The rule (pure) ─────────────────────────────────────────────────

    @Test fun `the waiting set ignores the countdown lead, the keep-alive set does not`() {
        val tasks = listOf(after(delaySec = 2 * 3600))
        // What observeWaiting emits: no lead.
        assertEquals(setOf("S"), ScheduledSessionHold.heldNow(tasks, emptySet(), emptyMap(), now))
        // What observe emits with the default one-minute lead, and with Off.
        assertEquals(emptySet<String>(), ScheduledSessionHold.heldNow(tasks, emptySet(), emptyMap(), now, minute))
        assertEquals(emptySet<String>(), ScheduledSessionHold.heldNow(tasks, emptySet(), emptyMap(), now, 0L))
    }

    @Test fun `only a follow-up into its own chat waits - as on iOS`() {
        val other = after(delaySec = 600, id = "o", target = "T")          // lands in another chat
        val outside = after(delaySec = 600, id = "x", creator = null)      // made outside any chat
        val disabled = after(delaySec = 600, id = "d").copy(enabled = false)
        assertEquals(emptySet<String>(), ScheduledSessionHold.heldNow(listOf(other, outside, disabled), emptySet(), emptyMap(), now))
    }

    @Test fun `a fire being run keeps its chat waiting even after the alarm disabled the task`() {
        val lastFire = after(delaySec = 0).copy(enabled = false)
        assertEquals(setOf("S"), ScheduledSessionHold.heldNow(listOf(lastFire), setOf("a"), emptyMap(), now))
    }

    // ── The tracker ─────────────────────────────────────────────────────

    @Test fun `a waiting chat shows the clock, does not spin, and does not keep the service up`() {
        SessionActivityTracker.setWaitingSessions(setOf("S"))
        SessionActivityTracker.setPlannedSessions(setOf("S"))
        assertEquals("clock badge", setOf("S"), SessionActivityTracker.awaitingScheduleSessions.value)
        assertTrue(SessionActivityTracker.isAwaitingSchedule("S"))
        assertFalse("no spinner", "S" in SessionActivityTracker.spinningSessions.value)
        assertFalse("isRunning / Stop", SessionActivityTracker.isSpinning("S"))
        assertTrue("still processing (storage cleanup, CPU guard)", SessionActivityTracker.isProcessing("S"))
        assertFalse("activeSessions is the loop alone", SessionActivityTracker.isActive("S"))
        assertFalse("the countdown lead still owns keep-alive", SessionActivityTracker.shouldRunServiceNow())
        SessionActivityTracker.setWaitingSessions(emptySet())
        SessionActivityTracker.setPlannedSessions(emptySet())
        assertFalse(SessionActivityTracker.isAwaitingSchedule("S"))
        assertFalse(SessionActivityTracker.isProcessing("S"))
    }

    @Test fun `a loop's fire spins and keeps the clock, then the clock alone while the task is still due`() {
        SessionActivityTracker.setWaitingSessions(setOf("S"))
        SessionActivityTracker.setPlannedSessions(setOf("S"))  // more fires to come
        SessionActivityTracker.setFiringSessions(setOf("S"))   // the run's handoff
        assertEquals(setOf("S"), SessionActivityTracker.spinningSessions.value)
        // [FIX-261125-04] Not exclusive any more: spinner AND clock.
        assertEquals("clock while it runs", setOf("S"), SessionActivityTracker.awaitingScheduleSessions.value)
        assertTrue(SessionActivityTracker.isAwaitingSchedule("S") && SessionActivityTracker.isSpinning("S"))
        SessionActivityTracker.setActive("S")                  // the fire's turn
        SessionActivityTracker.setFiringSessions(emptySet())
        assertEquals(setOf("S"), SessionActivityTracker.spinningSessions.value)
        assertEquals(setOf("S"), SessionActivityTracker.awaitingScheduleSessions.value)
        SessionActivityTracker.setInactive("S")                // the turn ends, the loop is still due
        assertTrue(SessionActivityTracker.spinningSessions.value.isEmpty())
        assertEquals(setOf("S"), SessionActivityTracker.awaitingScheduleSessions.value)
        assertEquals(setOf("S"), SessionActivityTracker.processingSessions.value)
    }

    @Test fun `a one-shot's only run spins without the clock, then the chat is idle`() {
        SessionActivityTracker.setWaitingSessions(setOf("S"))  // heldNow keeps the run
        SessionActivityTracker.setPlannedSessions(emptySet())  // nothing planned after it
        SessionActivityTracker.setFiringSessions(setOf("S"))
        SessionActivityTracker.setActive("S")
        assertEquals(setOf("S"), SessionActivityTracker.spinningSessions.value)
        assertTrue("no clock", SessionActivityTracker.awaitingScheduleSessions.value.isEmpty())
        assertFalse(SessionActivityTracker.isAwaitingSchedule("S"))
        SessionActivityTracker.setFiringSessions(emptySet())
        SessionActivityTracker.setInactive("S")
        SessionActivityTracker.setWaitingSessions(emptySet())
        assertTrue(SessionActivityTracker.spinningSessions.value.isEmpty() && SessionActivityTracker.awaitingScheduleSessions.value.isEmpty())
    }

    @Test fun `an ordinary turn with a task planned - spinner and clock, keep-alive unchanged`() {
        SessionActivityTracker.setWaitingSessions(setOf("S"))
        SessionActivityTracker.setPlannedSessions(setOf("S"))
        SessionActivityTracker.setActive("S")
        assertEquals(setOf("S"), SessionActivityTracker.spinningSessions.value)
        assertEquals(setOf("S"), SessionActivityTracker.awaitingScheduleSessions.value)
        // The countdown lead (scheduledSessions) still owns keep-alive; the
        // turn itself keeps the service up as before.
        assertEquals(SessionActivityTracker.shouldRunServiceNow(), run {
            SessionActivityTracker.setPlannedSessions(emptySet()); SessionActivityTracker.shouldRunServiceNow()
        })
    }

    @Test fun `firing changes never touch the service`() {
        val tracker = ProductionSources.read("service/SessionActivityTracker.kt")
        val setter = tracker.substringAfter("fun setFiringSessions(").substringBefore("\n    }\n")
        assertFalse(setter.contains("Service"))
        val keepAlive = tracker.substringAfter("private fun shouldRunService(): Boolean =").substringBefore("\n\n")
        assertFalse("keep-alive does not read the firing set", keepAlive.contains("_firingSessions"))
        assertFalse("nor the spinner / clock sets", keepAlive.contains("_spinningSessions") || keepAlive.contains("_awaitingScheduleSessions"))
        // [FIX-261125-04] Nor the planned set, whose setter never touches the service.
        assertFalse(keepAlive.contains("_plannedSessions"))
        assertFalse(tracker.substringAfter("fun setPlannedSessions(").substringBefore("\n    }\n").contains("Service"))
        assertFalse("processing keeps the waiting set", tracker.substringAfter("private fun processingUnion()").substringBefore("\n\n").contains("_plannedSessions"))
    }

    // ── Wiring ──────────────────────────────────────────────────────────

    @Test fun `the app feeds the waiting set and the composer reads it`() {
        val app = ProductionSources.read("MinisApp.kt")
        assertTrue(app.contains("ScheduledSessionHold.observeWaiting(this@MinisApp).collect { waiting ->\n                SessionActivityTracker.setWaitingSessions(waiting)"))
        // The keep-alive feed is unchanged: still the lead-gated observe().
        assertTrue(app.contains("ScheduledSessionHold.observe(this@MinisApp).collect { held ->\n                SessionActivityTracker.setScheduledSessions(held)"))
        val tracker = ProductionSources.read("service/SessionActivityTracker.kt")
        val setter = tracker.substringAfter("fun setWaitingSessions(").substringBefore("\n    }\n")
        assertFalse("never touches the service", setter.contains("Service"))
        val keepAlive = tracker.substringAfter("private fun shouldRunService(): Boolean =").substringBefore("\n\n")
        assertFalse("keep-alive does not read the waiting set", keepAlive.contains("_waitingSessions"))
        assertTrue(ProductionSources.read("ui/chat/ChatScreen.kt")
            .contains("com.openminis.app.service.SessionActivityTracker.waitingSessions.collectAsState().value"))
        // [FIX-261124-06] The firing feed.
        assertTrue(app.contains("ScheduledSessionHold.observeFiring(this@MinisApp).collect { firing ->\n                SessionActivityTracker.setFiringSessions(firing)"))
        // [FIX-261125-04] The planned feed, and the clock reads it (not waiting minus spinning).
        assertTrue(app.contains("ScheduledSessionHold.observePlanned(this@MinisApp).collect { planned ->\n                SessionActivityTracker.setPlannedSessions(planned)"))
        assertTrue(tracker.contains("_awaitingScheduleSessions.value = clockBadge(_plannedSessions.value)"))
    }
}
