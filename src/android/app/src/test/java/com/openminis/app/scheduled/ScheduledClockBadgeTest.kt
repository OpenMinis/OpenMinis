package com.openminis.app.scheduled

import com.openminis.app.ProductionSources
import com.openminis.app.service.SessionActivityTracker
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261124-06] The home list's row state for scheduled tasks, as on Windows
 * (sidebar row_activity, commit 00664843a): a chat only WAITING for its own
 * scheduled task shows a still clock badge and does not spin; it spins only
 * while it works (its turn, sub agents, or a scheduled fire being run).
 *
 * Built from the same pure pieces the app wires together:
 * waiting = ScheduledSessionHold.heldNow (observeWaiting, no lead),
 * firing = ScheduledSessionHold.firingSessions (observeFiring),
 * spinning = SessionActivityTracker.spinningUnion,
 * clock = SessionActivityTracker.clockBadge of ScheduledSessionHold.plannedNow.
 *
 * [FIX-261125-04] The spinner and the clock are independent (iOS cb12eb381):
 * a chat that works while a task of its own is still planned shows both; a
 * one-shot's only run has nothing planned after it, so that chat only spins.
 */
class ScheduledClockBadgeTest {

    private val now = 1_800_000_000_000L

    private fun task(
        target: ScheduledTargetMode = ScheduledTargetMode.AppendToSession("S"),
        creator: String? = "S",
        enabled: Boolean = true,
        kind: ScheduledTriggerKind = ScheduledTriggerKind.INTERVAL,
        of: String? = null,
        id: String = "t",
    ) = ScheduledTask(
        id = id, label = "task", timeOfDayHour = 9, timeOfDayMinute = 0, repeatMode = ScheduledRepeatMode.DAILY,
        customDays = emptySet(), prompt = "p", targetMode = target, enabled = enabled, triggerKind = kind,
        delaySec = if (kind == ScheduledTriggerKind.AFTER) 600 else null,
        intervalSec = if (kind == ScheduledTriggerKind.INTERVAL) 60 else null,
        maxFires = if (kind == ScheduledTriggerKind.INTERVAL) 3 else null,
        onCompletionOf = of,
        anchorMs = if (kind == ScheduledTriggerKind.INTERVAL || kind == ScheduledTriggerKind.AFTER) now else null,
        triggeredCount = if (kind == ScheduledTriggerKind.INTERVAL) 1 else null,
        creatorSessionId = creator,
    )

    private data class Row(val spinning: Set<String>, val clock: Set<String>)

    private fun row(
        tasks: List<ScheduledTask>,
        runningTaskIds: Set<String> = emptySet(),
        active: Set<String> = emptySet(),
        agentWork: Set<String> = emptySet(),
    ): Row {
        val planned = ScheduledSessionHold.plannedNow(tasks, runningTaskIds, emptyMap(), now)
        val firing = ScheduledSessionHold.firingSessions(tasks, runningTaskIds)
        val spinning = SessionActivityTracker.spinningUnion(active, agentWork, firing)
        return Row(spinning, SessionActivityTracker.clockBadge(planned))
    }

    private val idle = Row(emptySet(), emptySet())
    private val clock = Row(emptySet(), setOf("S"))
    private val spins = Row(setOf("S"), emptySet())
    private val both = Row(setOf("S"), setOf("S"))

    // ── The rule table ──────────────────────────────────────────────────

    @Test fun `waiting for the next fire - clock, no spinner`() {
        assertEquals(clock, row(listOf(task())))
        assertEquals(clock, row(listOf(task(kind = ScheduledTriggerKind.AFTER))))
        assertEquals(clock, row(listOf(task(kind = ScheduledTriggerKind.CALENDAR))))
    }

    @Test fun `a loop's fire being run - spinner and clock, more fires are planned`() {
        // The handoff before the fire's turn starts: only the run is in flight.
        assertEquals(both, row(listOf(task()), runningTaskIds = setOf("t")))
        // The fire's turn itself.
        assertEquals(both, row(listOf(task()), runningTaskIds = setOf("t"), active = setOf("S")))
        // A daily calendar task being fired: tomorrow is planned.
        assertEquals(both, row(listOf(task(kind = ScheduledTriggerKind.CALENDAR)), runningTaskIds = setOf("t"), active = setOf("S")))
    }

    @Test fun `a one-shot that has run - nothing, its last fire still spins`() {
        val ran = task(kind = ScheduledTriggerKind.AFTER, enabled = false)   // the alarm disabled it
        assertEquals("last fire in flight", spins, row(listOf(ran), runningTaskIds = setOf("t")))
        assertEquals("done", idle, row(listOf(ran)))
        // Before the alarm's "disabled" write lands (beginRun comes first), or
        // a Run now of a one-shot: its only run has started, nothing is planned.
        val running = task(kind = ScheduledTriggerKind.AFTER)
        assertEquals("one-shot handed over", spins, row(listOf(running), runningTaskIds = setOf("t")))
        assertEquals("one-shot being run", spins, row(listOf(running), runningTaskIds = setOf("t"), active = setOf("S")))
        val once = task(kind = ScheduledTriggerKind.CALENDAR).copy(repeatMode = ScheduledRepeatMode.ONCE)
        assertEquals("calendar once being run", spins, row(listOf(once), runningTaskIds = setOf("t"), active = setOf("S")))
        // An interval's last fire: the alarm disabled it before the run.
        assertEquals("interval's last of --count", spins, row(listOf(task(enabled = false)), runningTaskIds = setOf("t"), active = setOf("S")))
        // A one-shot being run while a loop of the same chat is still planned: the loop's clock stays.
        assertEquals(both, row(listOf(running, task(id = "loop")), runningTaskIds = setOf("t"), active = setOf("S")))
    }

    @Test fun `a loop back between fires - clock again`() {
        val loop = task()
        assertEquals(both, row(listOf(loop), runningTaskIds = setOf("t"), active = setOf("S")))
        assertEquals(clock, row(listOf(loop)))
    }

    @Test fun `an ordinary turn or sub agents while a task is planned - spinner and clock together`() {
        assertEquals(both, row(listOf(task()), active = setOf("S")))
        assertEquals(both, row(listOf(task()), agentWork = setOf("S")))
        assertEquals(both, row(listOf(task(kind = ScheduledTriggerKind.AFTER)), active = setOf("S")))
    }

    @Test fun `running with nothing scheduled - spinner only`() {
        assertEquals(spins, row(emptyList(), active = setOf("S")))
        assertEquals(spins, row(emptyList(), agentWork = setOf("S")))
        assertEquals(spins, row(listOf(task(enabled = false)), active = setOf("S")))
        assertEquals(spins, row(listOf(task(target = ScheduledTargetMode.NewSession)), active = setOf("S")))
    }

    @Test fun `disabled - nothing`() {
        assertEquals(idle, row(listOf(task(enabled = false))))
    }

    @Test fun `new, child, rerun and other-chat targets - no clock on any chat`() {
        assertEquals(idle, row(listOf(task(target = ScheduledTargetMode.NewSession))))
        assertEquals(idle, row(listOf(task(target = ScheduledTargetMode.ChildOfCurrent("S")))))
        assertEquals(idle, row(listOf(task(target = ScheduledTargetMode.RerunMessage("S", "m")))))
        assertEquals(idle, row(listOf(task(target = ScheduledTargetMode.AppendToSession("OTHER")))))
        assertEquals(idle, row(listOf(task(creator = null))))
        // Their fires do not mark the creator as firing either (runHold is null).
        assertEquals(idle, row(listOf(task(target = ScheduledTargetMode.NewSession)), runningTaskIds = setOf("t")))
    }

    @Test fun `on-completion - clock while its upstream is due, nothing once it ended`() {
        val up = task(id = "UP", target = ScheduledTargetMode.NewSession)          // a due upstream, no clock itself
        val waiter = task(id = "W", kind = ScheduledTriggerKind.ON_COMPLETION, of = "UP")
        assertEquals(clock, row(listOf(up, waiter)))
        assertEquals("upstream gone", idle, row(listOf(waiter)))
        assertEquals("upstream disabled", idle, row(listOf(up.copy(enabled = false), waiter)))
    }

    // ── The row (source guards for what a unit test cannot render) ──────

    private val list = ProductionSources.read("ui/sessions/SessionListScreen.kt")

    @Test fun `the row spins for work only and shows the clock for a wait`() {
        assertTrue(list.contains("val spinningSessions by SessionActivityTracker.spinningSessions.collectAsState()\n        val isActive = session.id in spinningSessions"))
        assertTrue(list.contains("val isAwaitingSchedule = session.id in awaitingScheduleSessions"))
        assertTrue("folders and groups spin for work only",
            list.contains("val activeSessionIds by SessionActivityTracker.spinningSessions.collectAsState()"))
        assertTrue("no list reader of processing is left", !list.contains("processingSessions.collectAsState()"))
    }

    @Test fun `the clock is the lowest branch of the corner - answer card and paused win`() {
        val answer = list.indexOf("if (session.id in awaitingIds) {\n                AwaitingAnswerBadge(")
        val paused = list.indexOf("} else if (badgeHead != null) {\n                SessionBadgeOverlay(")
        val clockAt = list.indexOf("} else if (isAwaitingSchedule) {")
        assertTrue(answer in 0 until paused && paused < clockAt)
        assertTrue(list.substring(clockAt, clockAt + 300).contains("ScheduledWaitingBadge(modifier = Modifier.align(Alignment.BottomEnd))"))
    }

    @Test fun `the clock badge - Windows orange, the paused badge's shape, still`() {
        val badge = list.substringAfter("private fun ScheduledWaitingBadge(").substringBefore("\n}\n")
        assertTrue(badge.contains("if (ChatColors.isDark) Color(0xFFFF9F0A) else Color(0xFFFF9500)"))
        assertTrue(badge.contains(".offset(x = 2.dp, y = 2.dp)") && badge.contains(".size(14.dp)"))
        assertTrue(badge.contains(".border(width = 1.5.dp, color = ringColor, shape = CircleShape)"))
        assertTrue(badge.contains("Icons.Filled.Schedule") && badge.contains("Modifier.size(9.dp)"))
        assertTrue(badge.contains("stringResource(R.string.notif_scheduled_waiting)"))
        assertTrue("no animation", !badge.contains("animate") && !badge.contains("Transition"))
    }
}
