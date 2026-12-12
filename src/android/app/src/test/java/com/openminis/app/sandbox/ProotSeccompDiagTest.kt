package com.openminis.app.sandbox

import com.openminis.app.sandbox.ProotSeccompDiag.Event
import com.openminis.app.sandbox.ProotSeccompDiag.Status
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261030-14] Parsing proot's seccomp evidence lines (deps/proot 5e59871 tracee/event.c). */
class ProotSeccompDiagTest {

    private val enabled = "proot: seccomp acceleration enabled (mode 2)"
    private val disabled = "proot: seccomp acceleration disabled by PROOT_NO_SECCOMP"
    private val eperm = "proot: seccomp acceleration unavailable (1 Operation not permitted)"
    private val notBuilt = "proot: seccomp acceleration unavailable (built without seccomp filter support)"
    private val trap = "proot: trapped syscall -1 (SYSCALL_AVOIDER) with seccomp acceleration off — syscall would have been translated on the fast path"

    @Test
    fun `each of proot's lines parses to its state`() {
        assertEquals(Event.StatusLine(Status.Enabled), ProotSeccompDiag.parseLine(enabled))
        assertEquals(Event.StatusLine(Status.DisabledByEnv), ProotSeccompDiag.parseLine(disabled))
        assertEquals(Event.StatusLine(Status.Unavailable(1, "Operation not permitted")), ProotSeccompDiag.parseLine(eperm))
        assertEquals(Event.StatusLine(Status.Unavailable(null, "built without seccomp filter support")), ProotSeccompDiag.parseLine(notBuilt))
        assertEquals(Event.AvoiderTrap, ProotSeccompDiag.parseLine(trap))
    }

    @Test
    fun `errno and text are extracted from unavailable`() {
        val s = (ProotSeccompDiag.parseLine("proot: seccomp acceleration unavailable (22 Invalid argument)") as Event.StatusLine).status
        assertEquals(Status.Unavailable(22, "Invalid argument"), s)
        assertEquals("unavailable (22 Invalid argument)", s.text)
        assertEquals("unavailable (built without seccomp filter support)", Status.Unavailable(null, "built without seccomp filter support").text)
    }

    @Test
    fun `the stderr mirror prefix and surrounding whitespace are accepted`() {
        assertEquals(Event.StatusLine(Status.Enabled), ProotSeccompDiag.parseLine("[proot_diag] $enabled\n"))
    }

    @Test
    fun `unknown lines are ignored`() {
        assertNull(ProotSeccompDiag.parseLine(""))
        assertNull(ProotSeccompDiag.parseLine("proot info: vpid 1: terminated with signal 11"))
        assertNull(ProotSeccompDiag.parseLine("proot: seccomp acceleration maybe"))
        assertEquals(ProotSeccompDiag.Summary(), ProotSeccompDiag.summarize(sequenceOf("garbage", "[xnet] x")))
    }

    // [FIX-261031-12] The state is the LAST status line, not a ranking: once
    // compatibility mode restarts proot with PROOT_NO_SECCOMP, that is what
    // runs now, whatever earlier starts reported.

    @Test
    fun `the last status line wins, in line order`() {
        assertEquals(Status.Unknown, ProotSeccompDiag.summarize(emptySequence()).primary)
        assertEquals(Status.DisabledByEnv, ProotSeccompDiag.summarize(sequenceOf(disabled)).primary)
        assertEquals(Status.Enabled, ProotSeccompDiag.summarize(sequenceOf(disabled, enabled)).primary)
        // Previously unavailable outranked everything; now the later disabled wins.
        assertEquals(Status.DisabledByEnv, ProotSeccompDiag.summarize(sequenceOf(enabled, eperm, disabled)).primary)
        assertEquals(Status.Unavailable(1, "Operation not permitted"), ProotSeccompDiag.summarize(sequenceOf(disabled, enabled, eperm)).primary)
    }

    @Test
    fun `several proot processes appending to one log - the newest start is the state`() {
        // Normal starts, then compatibility mode takes over.
        val toCompat = sequenceOf(enabled, enabled, trap, enabled, disabled, disabled)
        assertEquals(Status.DisabledByEnv, ProotSeccompDiag.summarize(toCompat).primary)
        // The filter cannot be installed, then compatibility mode.
        assertEquals(Status.DisabledByEnv, ProotSeccompDiag.summarize(sequenceOf(eperm, eperm, disabled)).primary)
        // Compatibility mode, then a start where the install fails.
        assertEquals(Status.Unavailable(1, "Operation not permitted"), ProotSeccompDiag.summarize(sequenceOf(disabled, eperm)).primary)
        // Folding in two reads (collect() called after each command) gives the same as one read.
        val first = ProotSeccompDiag.summarize(sequenceOf(enabled, trap))
        assertEquals(ProotSeccompDiag.summarize(sequenceOf(enabled, trap, disabled)), ProotSeccompDiag.summarize(sequenceOf(disabled), first))
    }

    @Test
    fun `out of order kinds - position decides, not kind`() {
        assertEquals(Status.Enabled, ProotSeccompDiag.summarize(sequenceOf(eperm, disabled, enabled)).primary)
        assertEquals(Status.Unavailable(null, "built without seccomp filter support"), ProotSeccompDiag.summarize(sequenceOf(enabled, notBuilt)).primary)
        // The same lines in another order give another state.
        val a = ProotSeccompDiag.summarize(sequenceOf(enabled, disabled))
        val b = ProotSeccompDiag.summarize(sequenceOf(disabled, enabled))
        assertEquals(Status.DisabledByEnv, a.primary)
        assertEquals(Status.Enabled, b.primary)
    }

    @Test
    fun `unknown lines and the trap line never replace the state, the trap stays sticky`() {
        val s = ProotSeccompDiag.summarize(sequenceOf(disabled, "garbage", "proot: seccomp acceleration maybe", "", trap, "[xnet] x"))
        assertEquals(Status.DisabledByEnv, s.primary)
        assertTrue(s.avoiderTrapSeen)
        assertTrue(ProotSeccompDiag.summarize(sequenceOf(trap, enabled)).avoiderTrapSeen)
        assertEquals(ProotSeccompDiag.Summary(), ProotSeccompDiag.summarize(sequenceOf("garbage")))
    }

    @Test
    fun `an empty file leaves the stored state as it was`() {
        val stored = ProotSeccompDiag.summarize(sequenceOf(disabled, trap))
        assertEquals(stored, ProotSeccompDiag.summarize(emptySequence(), stored))
    }

    @Test
    fun `the banner line names state and trap`() {
        assertEquals(
            "proot seccomp: unavailable (1 Operation not permitted) | syscall -1 trap: seen",
            ProotSeccompDiag.summarize(sequenceOf(eperm, trap)).bannerLine(),
        )
        assertEquals("proot seccomp: enabled | syscall -1 trap: not seen", ProotSeccompDiag.summarize(sequenceOf(enabled)).bannerLine())
        assertEquals("proot seccomp: disabled by PROOT_NO_SECCOMP | syscall -1 trap: seen", ProotSeccompDiag.summarize(sequenceOf(disabled, trap)).bannerLine())
        assertEquals("proot seccomp: unknown | syscall -1 trap: not seen", ProotSeccompDiag.Summary().bannerLine())
    }

    @Test
    fun `the report value`() {
        assertEquals("enabled", ProotSeccompDiag.summarize(sequenceOf(enabled)).reportValue())
        assertEquals("disabled by PROOT_NO_SECCOMP, syscall -1 trap seen", ProotSeccompDiag.summarize(sequenceOf(disabled, trap)).reportValue())
    }

    @Test
    fun `a stored status line parses back the same way`() {
        // persist() stores "proot: seccomp acceleration " + text for unavailable.
        val stored = "proot: seccomp acceleration " + Status.Unavailable(1, "Operation not permitted").text
        assertEquals(Status.Unavailable(1, "Operation not permitted"), ProotSeccompDiag.summarize(sequenceOf(stored)).primary)
    }

    @Test
    fun `proot_diag lines go to the log, never into the command output`() {
        val line = "[proot_diag] $enabled"
        assertTrue(StderrDrain.isProotDebugLine(line))
        assertTrue(StderrDrain.isProotDebugLine("[proot_diag] $trap"))
        val logged = mutableListOf<String>()
        val input = "real error\n$line\n[proot_diag] $trap\nanother error\n"
        val kept = StderrDrain(input.byteInputStream(), logged::add).start().finish(2_000)
        assertEquals("real error\nanother error\n", kept)
        assertFalse(kept.contains("proot_diag"))
        assertFalse(kept.contains("seccomp acceleration"))
        assertEquals(listOf(line, "[proot_diag] $trap"), logged)
    }
}
