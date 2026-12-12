package com.openminis.app.sandbox

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261030-12] The command-level safety property: the GH#186 signal retry
 * and the ENOSYS storm path share one re-run, so the user's command runs at
 * most twice, and a storm only switches modes when the probe confirms it.
 */
class ProotRetryFlowTest {

    /** [switchable]: whether a confirmation really switches (false = the mode is off on this device). */
    private class FakeCompat(override var useNoSeccomp: Boolean = false, val switchable: Boolean = true) : ProotRetryFlow.Compat {
        var confirmed = 0
        var ineffective = 0
        var falseAlarms = 0
        override val mayProbe: Boolean get() = falseAlarms < ProotCompatMode.MAX_FALSE_ALARMS_PER_PROCESS
        override fun recordConfirmed(why: String): Boolean { confirmed++; if (switchable) useNoSeccomp = true; return useNoSeccomp }
        override fun recordIneffective(why: String) { ineffective++; useNoSeccomp = false }
        override fun recordFalseAlarm() { falseAlarms++ }
    }

    private val cdFail = "sh: cd: can't cd to /root: Function not implemented"
    private val pythonEnosys = "OSError: [Errno 38] Function not implemented"
    private val probeOk = "/tmp\napk-tools 2.14.6, compiled for aarch64."
    private val probeEnosys = "sh: cd: can't cd to /tmp: Function not implemented"

    private fun run(out: String, exit: Int, ms: Long = 300) = ProotRetryFlow.Run(out, exit, out.length.toLong(), ms)

    /** Runs the flow with scripted results; returns the outcome and every call made. */
    private fun flow(
        command: String,
        compat: FakeCompat,
        attempts: List<ProotRetryFlow.Run>,
        fastProbe: ProotRetryFlow.Run = run(probeEnosys, 2),
        compatProbe: ProotRetryFlow.Run = run(probeOk, 0),
        hongMeng: Boolean = false,
    ): Triple<ProotRetryFlow.Outcome, List<Boolean>, List<Boolean>> = runBlocking {
        val attemptModes = mutableListOf<Boolean>()
        val probeModes = mutableListOf<Boolean>()
        val f = ProotRetryFlow(compat, SeccompFallbackPolicy.EnosysStormTracker(hongMeng), log = {})
        val o = f.run(
            command = command,
            why = "test",
            attempt = { mode -> attemptModes += mode; attempts[attemptModes.size - 1] },
            probe = { mode -> probeModes += mode; if (mode) compatProbe else fastProbe },
            switchNote = { rerun -> "switch rerun=$rerun" },
            ineffectiveNote = { "ineffective" },
        )
        Triple(o, attemptModes, probeModes)
    }

    @Test
    fun `a normal command runs once and probes nothing`() {
        val (o, a, p) = flow("ls", FakeCompat(), listOf(run("a\nb", 0)))
        assertEquals(1, o.runs); assertEquals(listOf(false), a); assertTrue(p.isEmpty()); assertNull(o.note)
    }

    @Test
    fun `GH186 signal death then ENOSYS on the retry - never a third run`() {
        // First run dies silently on SIGSEGV (signal path re-runs it), the
        // re-run then fails with proot's ENOSYS (storm path, confirmed).
        val c = FakeCompat()
        val (o, a, _) = flow("cd /root && pwd", c, listOf(run("", 139, ms = 40), run(cdFail, 2)))
        assertEquals(2, o.runs)
        assertEquals(listOf(false, true), a)
        assertEquals(1, c.confirmed)
        assertEquals("switch rerun=false", o.note)
    }

    @Test
    fun `a confirmed storm re-runs a read-only command once in compatibility mode`() {
        val c = FakeCompat()
        val (o, a, p) = flow("cd /root && pwd", c, listOf(run(cdFail, 2), run("/root", 0)))
        assertEquals(2, o.runs)
        assertEquals(listOf(false, true), a)
        assertEquals(listOf(false, true), p)
        assertEquals("/root", o.run.output)
        assertEquals("switch rerun=true", o.note)
        assertEquals(1, c.confirmed)
    }

    @Test
    fun `a confirmed storm does not re-run a command with side effects`() {
        val c = FakeCompat()
        val (o, a, _) = flow("mkdir x && cd x", c, listOf(run(cdFail, 2)))
        assertEquals(1, o.runs)
        assertEquals(listOf(false), a)
        assertEquals(1, c.confirmed)
        assertEquals("switch rerun=false", o.note)
    }

    @Test
    fun `a false alarm - probe passes on the fast path - changes nothing`() {
        val c = FakeCompat()
        val (o, a, p) = flow("cd /root && pwd", c, listOf(run(cdFail, 2)), fastProbe = run(probeOk, 0))
        assertEquals(1, o.runs)
        assertEquals(listOf(false), a)
        assertEquals(listOf(false), p) // compat probe not needed
        assertEquals(0, c.confirmed); assertFalse(c.useNoSeccomp); assertEquals(1, c.falseAlarms)
        assertNull(o.note)
    }

    @Test
    fun `probe fails both ways - ineffective, no switch, no re-run`() {
        val c = FakeCompat()
        val (o, _, _) = flow("cd /root && pwd", c, listOf(run(cdFail, 2)), compatProbe = run(probeEnosys, 2))
        assertEquals(1, o.runs)
        assertEquals(1, c.ineffective); assertFalse(c.useNoSeccomp)
        assertEquals("ineffective", o.note)
    }

    @Test
    fun `a probe that fails without ENOSYS decides nothing`() {
        val c = FakeCompat()
        val (o, _, p) = flow("cd /root && pwd", c, listOf(run(cdFail, 2)), fastProbe = run("sh: /bin/pwd: not found", 127))
        assertEquals(1, o.runs); assertEquals(listOf(false), p)
        assertEquals(0, c.confirmed); assertEquals(0, c.ineffective)
        assertNull(o.note)
    }

    @Test
    fun `in compatibility mode a storm only probes, never re-runs, and turns it off if the probe fails`() {
        val c = FakeCompat(useNoSeccomp = true)
        val (o, a, p) = flow("cd /root && pwd", c, listOf(run(cdFail, 2)), compatProbe = run(probeEnosys, 2))
        assertEquals(1, o.runs); assertEquals(listOf(true), a); assertEquals(listOf(true), p)
        assertEquals(1, c.ineffective); assertEquals("ineffective", o.note)
    }

    @Test
    fun `in compatibility mode a passing probe means the program's own ENOSYS - mode kept`() {
        val c = FakeCompat(useNoSeccomp = true)
        val (o, _, _) = flow("cd /root && pwd", c, listOf(run(cdFail, 2)))
        assertEquals(1, o.runs); assertTrue(c.useNoSeccomp); assertEquals(1, c.falseAlarms); assertNull(o.note)
    }

    @Test
    fun `in compatibility mode the signal path does not re-run either`() {
        val c = FakeCompat(useNoSeccomp = true)
        val (o, a, _) = flow("apk --version", c, listOf(run("", 139, ms = 40)))
        assertEquals(1, o.runs); assertEquals(listOf(true), a)
    }

    @Test
    fun `a user program's ENOSYS never probes or switches`() {
        val c = FakeCompat()
        val (o, _, p) = flow("python3 app.py", c, List(1) { run(pythonEnosys, 1) })
        assertEquals(1, o.runs); assertTrue(p.isEmpty()); assertEquals(0, c.confirmed)
    }

    @Test
    fun `false alarms use up the per-process probe budget`() {
        val c = FakeCompat()
        repeat(ProotCompatMode.MAX_FALSE_ALARMS_PER_PROCESS) {
            flow("cd /root && pwd", c, listOf(run(cdFail, 2)), fastProbe = run(probeOk, 0))
        }
        val (_, _, p) = flow("cd /root && pwd", c, listOf(run(cdFail, 2)), fastProbe = run(probeOk, 0))
        assertTrue(p.isEmpty())
    }

    // [FIX-261031-12] A confirmation that could not switch (the mode is off on
    // this device) must not claim it did, and must not re-run in a mode that
    // is not in effect.
    @Test
    fun `a confirmed storm that cannot switch says nothing and does not re-run`() {
        val c = FakeCompat(switchable = false)
        val (o, a, p) = flow("cd /root && pwd", c, listOf(run(cdFail, 2), run("/root", 0)))
        assertEquals(1, o.runs)
        assertEquals(listOf(false), a)
        assertEquals(listOf(false, true), p)
        assertEquals(1, c.confirmed); assertFalse(c.useNoSeccomp)
        assertNull("no 'Switched to compatibility mode' note", o.note)
    }

    @Test
    fun `across every scripted case the command runs at most twice`() {
        val firsts = listOf(run("", 139, ms = 40), run("", 135, ms = 10), run(cdFail, 2), run(cdFail, 139, ms = 40), run("ok", 0))
        val seconds = listOf(run(cdFail, 2), run("", 139, ms = 40), run("/root", 0))
        for (compatStart in listOf(false, true)) for (f in firsts) for (s in seconds) {
            val (o, a, _) = flow("cd /root && pwd", FakeCompat(compatStart), listOf(f, s, run("third", 0)))
            assertTrue("runs=${o.runs} for $f / $s", o.runs <= 2)
            assertEquals(o.runs, a.size)
        }
    }
}
