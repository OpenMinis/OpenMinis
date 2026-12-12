package com.openminis.app.sandbox

import com.openminis.app.sandbox.SeccompFallbackPolicy.EnosysEvidence
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261030-09] The ENOSYS storm path of SeccompFallbackPolicy. The outputs
 * below are the HarmonyOS 7 report's own error lines.
 */
class SeccompEnosysStormTest {

    private val cdFail = "sh: cd: can't cd to /root: Function not implemented"
    private val pwdFail = "pwd: getcwd: Function not implemented"
    private val apkFail = "Error loading shared library libssl.so.3: Function not implemented (needed by /sbin/apk)"
    private val weakFail = "inotifywait: Function not implemented"
    private val pythonEnosys = "OSError: [Errno 38] Function not implemented"

    // ---- evidence ------------------------------------------------------

    @Test
    fun `the reported cd, pwd and apk failures are strong evidence`() {
        assertEquals(EnosysEvidence.STRONG, SeccompFallbackPolicy.enosysEvidence(2, cdFail))
        assertEquals(EnosysEvidence.STRONG, SeccompFallbackPolicy.enosysEvidence(1, pwdFail))
        assertEquals(EnosysEvidence.STRONG, SeccompFallbackPolicy.enosysEvidence(127, apkFail))
    }

    @Test
    fun `execve ENOSYS is strong evidence`() {
        assertEquals(
            EnosysEvidence.STRONG,
            SeccompFallbackPolicy.enosysEvidence(126, "sh: android-device: execve: Function not implemented"),
        )
    }

    @Test
    fun `ENOSYS spelled as the errno name counts`() {
        assertEquals(EnosysEvidence.WEAK, SeccompFallbackPolicy.enosysEvidence(1, "io_uring_setup failed: ENOSYS"))
    }

    @Test
    fun `an unrelated ENOSYS is only weak`() {
        assertEquals(EnosysEvidence.WEAK, SeccompFallbackPolicy.enosysEvidence(1, weakFail))
        assertEquals(EnosysEvidence.WEAK, SeccompFallbackPolicy.enosysEvidence(1, pythonEnosys))
    }

    @Test
    fun `FIX-261030-12 - a proot word on another line does not make ENOSYS strong`() {
        // Python's traceback names os.getcwd() on its own line, the errno on the next.
        val tb = "  File \"x.py\", line 1, in <module>\n    os.getcwd()\n$pythonEnosys"
        assertEquals(EnosysEvidence.WEAK, SeccompFallbackPolicy.enosysEvidence(1, tb))
        // "chdir" inside another word is not chdir.
        assertEquals(EnosysEvidence.WEAK, SeccompFallbackPolicy.enosysEvidence(1, "mychdirtool: Function not implemented"))
    }

    @Test
    fun `FIX-261030-12 - proot reporting a tracee killed by a signal makes ENOSYS strong`() {
        val out = "$weakFail\nproot info: vpid 1: terminated with signal 11"
        assertEquals(EnosysEvidence.STRONG, SeccompFallbackPolicy.enosysEvidence(1, out))
    }

    @Test
    fun `ENOSYS followed by a crash is strong`() {
        assertEquals(EnosysEvidence.STRONG, SeccompFallbackPolicy.enosysEvidence(139, weakFail))
        assertEquals(EnosysEvidence.STRONG, SeccompFallbackPolicy.enosysEvidence(135, weakFail))
    }

    @Test
    fun `a crash without ENOSYS text is not evidence - that is the signal path's job`() {
        assertEquals(EnosysEvidence.NONE, SeccompFallbackPolicy.enosysEvidence(139, "Segmentation fault"))
    }

    @Test
    fun `a successful command is never evidence even if it printed ENOSYS`() {
        assertEquals(EnosysEvidence.NONE, SeccompFallbackPolicy.enosysEvidence(0, cdFail))
    }

    @Test
    fun `timeouts, stops and kills are never evidence`() {
        for (code in listOf(124, 130, 137, 143)) {
            assertEquals("exit=$code", EnosysEvidence.NONE, SeccompFallbackPolicy.enosysEvidence(code, cdFail))
        }
    }

    @Test
    fun `an unknown exit code is not evidence`() {
        assertEquals(EnosysEvidence.NONE, SeccompFallbackPolicy.enosysEvidence(null, cdFail))
    }

    @Test
    fun `ordinary failures are not evidence`() {
        assertEquals(EnosysEvidence.NONE, SeccompFallbackPolicy.enosysEvidence(1, "grep: x: No such file or directory"))
        assertEquals(EnosysEvidence.NONE, SeccompFallbackPolicy.enosysEvidence(1, ""))
    }

    // ---- the storm tracker -----------------------------------------------

    @Test
    fun `one strong failure is a storm on its own`() {
        val t = SeccompFallbackPolicy.EnosysStormTracker()
        assertTrue(t.record(2, cdFail))
    }

    @Test
    fun `FIX-261030-12 - weak failures never start a storm off HongMeng, however many`() {
        // A user's own program genuinely lacking a syscall, e.g. Python's
        // "OSError: [Errno 38] Function not implemented" in a loop.
        val t = SeccompFallbackPolicy.EnosysStormTracker()
        repeat(50) { assertFalse(t.record(1, pythonEnosys)) }
        repeat(50) { assertFalse(t.record(1, weakFail)) }
    }

    @Test
    fun `on a HongMeng kernel two weak failures in a row are a storm`() {
        val t = SeccompFallbackPolicy.EnosysStormTracker(hongMengKernel = true)
        assertFalse(t.record(1, weakFail))
        assertTrue(t.record(1, weakFail))
    }

    @Test
    fun `on a HongMeng kernel a clean or ordinary command between weak failures resets the count`() {
        val t = SeccompFallbackPolicy.EnosysStormTracker(hongMengKernel = true)
        assertFalse(t.record(1, weakFail))
        assertFalse(t.record(0, "ok"))
        assertFalse(t.record(1, weakFail))
        assertFalse(t.record(1, "make: *** [all] Error 1"))
        assertFalse(t.record(1, weakFail))
    }

    @Test
    fun `the tracker resets after firing`() {
        val t = SeccompFallbackPolicy.EnosysStormTracker()
        assertTrue(t.record(2, cdFail))
        assertFalse(t.record(1, weakFail))
    }

    // ---- what may be re-run ----------------------------------------------

    @Test
    fun `read-only commands may be re-run`() {
        for (c in listOf("cd /root && pwd", "pwd", "apk --version", "ls -la /usr/lib | head", "readlink /proc/self/cwd", "apk info -e curl")) {
            assertTrue(c, SeccompFallbackPolicy.isSafeToRerun(c, cdFail))
        }
    }

    @Test
    fun `commands that change things are not re-run`() {
        for (c in listOf("mkdir x && cd x", "apk add curl", "apk update", "rm -rf build", "make", "pip install foo", "gradle build")) {
            assertFalse(c, SeccompFallbackPolicy.isSafeToRerun(c, cdFail))
        }
    }

    @Test
    fun `redirection, substitution and background jobs are not re-run`() {
        for (c in listOf("ls > out.txt", "echo hi >> log", "cat $(ls)", "echo `id`", "ls &", "(cd /x; ls)")) {
            assertFalse(c, SeccompFallbackPolicy.isSafeToRerun(c, cdFail))
        }
    }

    @Test
    fun `a command that never started may be re-run whatever it is`() {
        // musl's loader refused to start the program: main() never ran.
        assertTrue(SeccompFallbackPolicy.isSafeToRerun("apk add curl", apkFail))
    }

    @Test
    fun `a loader failure next to other output is not proof that nothing ran`() {
        assertFalse(SeccompFallbackPolicy.isSafeToRerun("apk add curl", "fetch https://...\n$apkFail"))
    }

    @Test
    fun `env assignments in front of a read-only command are fine`() {
        assertTrue(SeccompFallbackPolicy.isSafeToRerun("LANG=C ls /", cdFail))
    }

    @Test
    fun `a blank command is not re-run`() {
        assertFalse(SeccompFallbackPolicy.isSafeToRerun("  ", "x: Function not implemented"))
    }

    @Test
    fun `the storm log line is greppable`() {
        assertTrue(SeccompFallbackPolicy.enosysRetryLogLine("fresh shell command", true).startsWith("[proot-retry]"))
        assertTrue(SeccompFallbackPolicy.enosysRetryLogLine("fresh shell command", false).contains("not re-run"))
    }
}
