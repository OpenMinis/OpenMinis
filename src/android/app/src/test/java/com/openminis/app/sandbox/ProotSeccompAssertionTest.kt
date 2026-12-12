package com.openminis.app.sandbox

import com.openminis.app.ProductionSources
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261031-11, GH #424 #425 #427] proot aborting on its own seccomp-path
 * assertion (reading a mounted folder on a 6.6 kernel) switches the sandbox
 * to compatibility mode, where that branch cannot run. No probe: the crash is
 * intermittent and the line is proot's own.
 */
class ProotSeccompAssertionTest {

    /** The output reported in GH #424, verbatim. */
    private val assertion = "./tracee/event.c:568: int handle_tracee_event(Tracee *, int):\n" +
        "    assertion \"tracee->restart_how != PTRACE_CONT\" failed\n" +
        "proot warning: signal 6 received from process 7352\n(exit code: 1)"
    private val oneLine = "./tracee/event.c:601: int handle_tracee_event(Tracee *, int): " +
        "assertion \"tracee->restart_how != PTRACE_CONT\" failed"

    private class FakeCompat(override var useNoSeccomp: Boolean = false, val switchable: Boolean = true) : ProotRetryFlow.Compat {
        var confirmed = 0
        var probes = 0
        override val mayProbe = true
        override fun recordConfirmed(why: String): Boolean { confirmed++; if (switchable) useNoSeccomp = true; return useNoSeccomp }
        override fun recordIneffective(why: String) {}
        override fun recordFalseAlarm() {}
    }

    private fun run(out: String, exit: Int) = ProotRetryFlow.Run(out, exit, out.length.toLong(), 300)

    private fun flow(command: String, compat: FakeCompat, vararg attempts: ProotRetryFlow.Run) = runBlocking {
        val modes = mutableListOf<Boolean>()
        val o = ProotRetryFlow(compat, SeccompFallbackPolicy.EnosysStormTracker(), log = {}).run(
            command = command,
            why = "test",
            attempt = { m -> modes += m; attempts[modes.size - 1] },
            probe = { compat.probes++; run("/tmp", 0) },
            switchNote = { "enosys" },
            ineffectiveNote = { "ineffective" },
            assertionNote = { rerun -> "assertion rerun=$rerun" },
        )
        o to modes
    }

    @Test
    fun `the reported line is recognised on one line or wrapped`() {
        assertTrue(SeccompFallbackPolicy.isSeccompPathAssertion(1, oneLine))
        assertTrue(SeccompFallbackPolicy.isSeccompPathAssertion(1, assertion))
    }

    @Test
    fun `a successful command quoting the line changes nothing`() {
        assertFalse(SeccompFallbackPolicy.isSeccompPathAssertion(0, oneLine))
        assertFalse(SeccompFallbackPolicy.isSeccompPathAssertion(null, oneLine))
        assertFalse(SeccompFallbackPolicy.isSeccompPathAssertion(1, "Segmentation fault (core dumped)"))
    }

    @Test
    fun `the assertion switches the mode without a probe and re-runs a read-only command`() {
        val c = FakeCompat()
        val (o, modes) = flow("ls /var/minis/mounts/", c, run(oneLine, 1), run("notes", 0))
        assertEquals(1, c.confirmed)
        assertEquals(0, c.probes)
        assertEquals(listOf(false, true), modes)
        assertEquals("assertion rerun=true", o.note)
        assertEquals("notes", o.run.output)
    }

    @Test
    fun `a command with side effects is not re-run`() {
        val c = FakeCompat()
        val (o, modes) = flow("cp -r /var/minis/mounts/a /var/minis/workspace/", c, run(oneLine, 1))
        assertEquals(1, c.confirmed)
        assertEquals(listOf(false), modes)
        assertEquals("assertion rerun=false", o.note)
    }

    // [FIX-261031-12] Compatibility mode turned off on this device: the
    // assertion can switch nothing, so no "Switched" note and no re-run.
    @Test
    fun `the assertion on a device where the mode is off neither claims a switch nor re-runs`() {
        val c = FakeCompat(switchable = false)
        val (o, modes) = flow("ls /var/minis/mounts/", c, run(oneLine, 1), run("notes", 0))
        assertEquals(1, c.confirmed)
        assertEquals(listOf(false), modes)
        assertEquals(null, o.note)
    }

    @Test
    fun `already in compatibility mode the line is left to the normal flow`() {
        val c = FakeCompat(useNoSeccomp = true)
        val (o, _) = flow("ls", c, run(oneLine, 1))
        assertEquals(0, c.confirmed)
        assertEquals(null, o.note)
    }

    @Test
    fun `the pooled shell path switches too and stops that shell`() {
        val src = ProductionSources.read("sandbox/ExecutionCoordinator.kt")
        val at = src.indexOf("SeccompFallbackPolicy.isSeccompPathAssertion(exitCode, rawOutput)")
        assertTrue(at > 0)
        val block = src.substring(at, at + 700)
        assertTrue(block.contains("ProotCompatMode.recordConfirmed("))
        // [FIX-261031-12] The note and the stop only when the switch happened.
        assertTrue(block.contains("&&\n                ProotCompatMode.recordConfirmed(\"persistent shell: proot seccomp-path assertion\")\n            ) {"))
        assertTrue(block.contains("shell.stop()"))
        assertTrue(block.contains("ProotCompatMode.assertionSwitchNote(rerun = false)"))
    }
}
