package com.openminis.app.sandbox

import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261031-12] The REAL [ProotCompatMode] behind [ProotRetryFlow], across
 * commands of one process and across processes ([ProotCompatMode.newProcessForTest]
 * keeps the persisted state and clears the per-process flags).
 *
 * The properties: an ineffective probe turns the mode off for its own process
 * only and the next process may try again, at most [ProotCompatMode.MAX_INEFFECTIVE]
 * times in all; no process probes again after an ineffective probe (no
 * probing on every command); and no note claims a switch that did not happen.
 * Without an app context nothing is written to SharedPreferences.
 */
class ProotCompatModeProcessTest {

    private object Real : ProotRetryFlow.Compat {
        override val useNoSeccomp: Boolean get() = ProotCompatMode.useNoSeccomp
        override val mayProbe: Boolean get() = ProotCompatMode.mayProbe
        override fun recordConfirmed(why: String): Boolean = ProotCompatMode.recordConfirmed(why)
        override fun recordIneffective(why: String) { ProotCompatMode.recordIneffective(why) }
        override fun recordFalseAlarm() = ProotCompatMode.recordFalseAlarm()
    }

    private val cdFail = "sh: cd: can't cd to /root: Function not implemented"
    private val probeOk = "/tmp\napk-tools 2.14.6, compiled for aarch64."
    private val probeEnosys = "sh: cd: can't cd to /tmp: Function not implemented"
    private val assertion = "./tracee/event.c:601: int handle_tracee_event(Tracee *, int): " +
        "assertion \"tracee->restart_how != PTRACE_CONT\" failed"

    private fun run(out: String, exit: Int) = ProotRetryFlow.Run(out, exit, out.length.toLong(), 300)

    /** Probe modes and user-command modes of every command run so far. */
    private val probes = mutableListOf<Boolean>()
    private val attempts = mutableListOf<Boolean>()

    /**
     * One command in the current "process". [compatWorks]: whether the probe
     * passes in compatibility mode on this simulated device. The command's
     * own output is [output] in both modes.
     */
    private fun command(
        tracker: SeccompFallbackPolicy.EnosysStormTracker,
        compatWorks: Boolean,
        output: String = cdFail,
        command: String = "cd /root && pwd",
    ): ProotRetryFlow.Outcome = runBlocking {
        ProotRetryFlow(Real, tracker, log = {}).run(
            command = command,
            why = "test",
            attempt = { mode -> attempts += mode; run(output, 2) },
            probe = { mode ->
                probes += mode
                if (!mode) run(probeEnosys, 2) else if (compatWorks) run(probeOk, 0) else run(probeEnosys, 2)
            },
            switchNote = { rerun -> "Switched (rerun=$rerun)" },
            ineffectiveNote = { "ineffective" },
            assertionNote = { rerun -> "Switched by assertion (rerun=$rerun)" },
        )
    }

    /** A storm tracker that fires on every ENOSYS command (HongMeng-strength evidence). */
    private fun tracker() = SeccompFallbackPolicy.EnosysStormTracker(hongMengKernel = true)

    @Before fun fresh() { ProotCompatMode.reset() }
    @After fun clean() { ProotCompatMode.reset() }

    @Test
    fun `an ineffective probe stops all probing in that process - many commands, one probe pair`() {
        val t = tracker()
        val first = command(t, compatWorks = false)
        assertEquals("ineffective", first.note)
        assertEquals(listOf(false, true), probes)
        assertFalse(ProotCompatMode.useNoSeccomp)
        assertFalse(ProotCompatMode.mayProbe)
        repeat(10) {
            val o = command(t, compatWorks = false)
            assertNull(o.note)
        }
        assertEquals("still only the first command's two probes", 2, probes.size)
        assertEquals("every command ran once, on the fast path", List(11) { false }, attempts)
    }

    @Test
    fun `the next process tries again, the second ineffective probe is permanent, later processes never probe`() {
        // Process 1: ineffective once.
        command(tracker(), compatWorks = false)
        assertEquals(1, ProotCompatMode.current.ineffectiveCount)
        assertFalse(ProotCompatMode.current.ineffective)

        // Process 2: may probe again; ineffective again -> permanent.
        ProotCompatMode.newProcessForTest()
        assertTrue(ProotCompatMode.mayProbe)
        command(tracker(), compatWorks = false)
        assertTrue(ProotCompatMode.current.ineffective)
        assertEquals(ProotCompatMode.MAX_INEFFECTIVE, ProotCompatMode.current.ineffectiveCount)
        assertEquals(4, probes.size)

        // Processes 3..5: no probe at all, however many storms.
        repeat(3) {
            ProotCompatMode.newProcessForTest()
            assertFalse(ProotCompatMode.mayProbe)
            repeat(5) { assertNull(command(tracker(), compatWorks = true).note) }
        }
        assertEquals("bounded across processes", 4, probes.size)
    }

    @Test
    fun `compatibility mode that stops working - this process falls back, the next one retries it`() {
        // Process 1: confirmed, switched, later the mode fails its probe.
        val t = tracker()
        assertEquals("Switched (rerun=true)", command(t, compatWorks = true).note)
        assertTrue(ProotCompatMode.useNoSeccomp)
        assertEquals("ineffective", command(t, compatWorks = false).note)
        assertFalse("this process: fast path", ProotCompatMode.useNoSeccomp)
        assertTrue("persisted choice kept", ProotCompatMode.current.forced)

        // Process 2: starts in compatibility mode again (one more chance).
        ProotCompatMode.newProcessForTest()
        assertTrue(ProotCompatMode.useNoSeccomp)
        // It works this time: a false alarm, mode kept.
        assertNull(command(tracker(), compatWorks = true).note)
        assertTrue(ProotCompatMode.useNoSeccomp)
    }

    @Test
    fun `no note claims a switch while the mode is off - neither the probe nor the assertion path`() {
        // Permanently ineffective.
        command(tracker(), compatWorks = false)
        ProotCompatMode.newProcessForTest()
        command(tracker(), compatWorks = false)
        assertTrue(ProotCompatMode.current.ineffective)
        ProotCompatMode.newProcessForTest()
        attempts.clear()

        val a = command(tracker(), compatWorks = true, output = assertion, command = "ls /var/minis/mounts/")
        assertNull(a.note)
        assertEquals("not re-run in a mode that is not in effect", listOf(false), attempts)
        assertFalse(ProotCompatMode.recordConfirmed("direct"))
    }

    @Test
    fun `reset forgets the count and the per-process fallback`() {
        command(tracker(), compatWorks = false)
        assertFalse(ProotCompatMode.mayProbe)
        ProotCompatMode.reset()
        assertEquals(ProotCompatMode.State(), ProotCompatMode.current)
        assertTrue(ProotCompatMode.mayProbe)
    }
}
