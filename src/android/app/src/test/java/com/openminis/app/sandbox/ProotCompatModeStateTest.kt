package com.openminis.app.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261030-09, FIX-261030-12] Transitions of the device-wide PRoot compatibility mode. */
class ProotCompatModeStateTest {

    private val fresh = ProotCompatMode.State()

    @Test
    fun `the default is the seccomp fast path`() {
        assertFalse(fresh.useNoSeccomp)
        assertFalse(fresh.isNonDefault)
        assertEquals("seccomp fast path (default)", fresh.describe())
    }

    @Test
    fun `a confirmed storm switches to compatibility mode`() {
        val s = fresh.onConfirmed(1_000L, "ENOSYS storm")
        assertTrue(s.useNoSeccomp)
        assertTrue(s.isNonDefault)
        assertTrue(s.describe().contains("PROOT_NO_SECCOMP=1"))
        assertTrue(s.describe().contains("ENOSYS storm"))
    }

    @Test
    fun `a second confirmation keeps the first switch's time and reason`() {
        val s = fresh.onConfirmed(1_000L, "first").onConfirmed(2_000L, "second")
        assertEquals(1_000L, s.sinceMs)
        assertEquals("first", s.reason)
    }

    // [FIX-261031-12] One ineffective probe is counted (the process that saw
    // it turns the mode off for itself, see ProotCompatModeProcessTest); the
    // MAX_INEFFECTIVE-th makes it permanent, as one used to.

    @Test
    fun `the first ineffective after a switch is counted, the second turns it off for good`() {
        val once = fresh.onConfirmed(1_000L, "x").onIneffective(2_000L, "y")
        assertEquals(1, once.ineffectiveCount)
        assertFalse(once.ineffective)
        assertTrue("the next process tries the mode again", once.useNoSeccomp)
        assertTrue(once.describe().contains("probe failed in compatibility mode 1 of 2"))
        val twice = once.onIneffective(3_000L, "z")
        assertEquals(ProotCompatMode.MAX_INEFFECTIVE, twice.ineffectiveCount)
        assertFalse(twice.useNoSeccomp)
        assertTrue(twice.ineffective)
        assertTrue(twice.isNonDefault)
        assertEquals("x", twice.reason)
        // No flip-flop: a later confirmation does not switch it back on.
        assertFalse(twice.onConfirmed(4_000L, "w").useNoSeccomp)
        assertTrue(twice.describe().contains("did not fix"))
        // Further ineffective probes change nothing.
        assertEquals(twice, twice.onIneffective(5_000L, "v"))
    }

    @Test
    fun `ineffective before any switch - counted first, remembered on the second`() {
        val once = fresh.onIneffective(5_000L, "probe failed both ways")
        assertFalse(once.useNoSeccomp)
        assertFalse(once.ineffective)
        assertEquals(1, once.ineffectiveCount)
        assertTrue("Settings can reset it", once.isNonDefault)
        val twice = once.onIneffective(6_000L, "again")
        assertTrue(twice.ineffective)
        assertEquals("again", twice.reason)
        assertFalse(twice.onConfirmed(7_000L, "later").useNoSeccomp)
    }

    @Test
    fun `the switch note says what happened, names HarmonyOS and the way back`() {
        val h = com.openminis.app.sandbox.offload.OsCompat.classifyHarmony(true, "7.0.0", "Linux version 5.10 HongMeng Kernel 1.13.0")
        val rerun = ProotCompatMode.switchNote(rerun = true, harmony = h)
        assertTrue(rerun.contains("compatibility mode (PROOT_NO_SECCOMP=1)"))
        assertTrue(rerun.contains("HarmonyOS 7.0.0"))
        assertTrue(rerun.contains("re-run once"))
        assertTrue(rerun.contains("Settings > Agent Runtime"))
        assertTrue(ProotCompatMode.switchNote(rerun = false, harmony = null).contains("run it again"))
    }
}
