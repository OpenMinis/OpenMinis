package com.openminis.app.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261030-12] Compatibility mode must carry PROOT_ASSUME_NEW_SECCOMP=1 on
 * new-order kernels: without it, voided syscalls hit the app's seccomp filter
 * as -1 and come back ENOSYS (reproduced under a trap-unknown filter).
 */
class SeccompNoSeccompEnvTest {

    @Test
    fun `new-order kernels get both variables`() {
        val env = SeccompFallbackPolicy.noSeccompEnv(newSeccompOrder = true)
        assertEquals("1", env["PROOT_NO_SECCOMP"])
        assertEquals("1", env["PROOT_ASSUME_NEW_SECCOMP"])
    }

    @Test
    fun `old-order kernels get only PROOT_NO_SECCOMP`() {
        val env = SeccompFallbackPolicy.noSeccompEnv(newSeccompOrder = false)
        assertEquals(mapOf("PROOT_NO_SECCOMP" to "1"), env)
    }

    @Test
    fun `kernel order from the release string`() {
        assertTrue(SeccompFallbackPolicy.kernelHasNewSeccompOrder("5.10.198-android13-4", false))
        assertTrue(SeccompFallbackPolicy.kernelHasNewSeccompOrder("4.9.337-perf", false))
        assertTrue(SeccompFallbackPolicy.kernelHasNewSeccompOrder("4.8.0", false))
        assertTrue(SeccompFallbackPolicy.kernelHasNewSeccompOrder("6.1.75", false))
        assertFalse(SeccompFallbackPolicy.kernelHasNewSeccompOrder("4.4.302-g1234", false))
        assertFalse(SeccompFallbackPolicy.kernelHasNewSeccompOrder("3.18.140", false))
    }

    @Test
    fun `HongMeng and unparsable releases count as new`() {
        assertTrue(SeccompFallbackPolicy.kernelHasNewSeccompOrder("1.13.0", hongMengKernel = true))
        assertTrue(SeccompFallbackPolicy.kernelHasNewSeccompOrder(null, false))
        assertTrue(SeccompFallbackPolicy.kernelHasNewSeccompOrder("unknown", false))
    }

    @Test
    fun `applyNoSeccomp always sets PROOT_NO_SECCOMP`() {
        val env = mutableMapOf("PATH" to "/bin")
        SeccompFallbackPolicy.applyNoSeccomp(env)
        assertEquals("1", env["PROOT_NO_SECCOMP"])
        assertEquals("/bin", env["PATH"])
    }

    @Test
    fun `probe passes only on a clean run that printed tmp`() {
        assertTrue(SeccompFallbackPolicy.probePasses(0, "/tmp\napk-tools 2.14.6, compiled for aarch64."))
        assertTrue(SeccompFallbackPolicy.probePasses(0, "/tmp"))
        assertFalse(SeccompFallbackPolicy.probePasses(2, "sh: cd: can't cd to /tmp: Function not implemented"))
        assertFalse(SeccompFallbackPolicy.probePasses(0, "/tmp\nError loading shared library libssl.so.3: Function not implemented"))
        assertFalse(SeccompFallbackPolicy.probePasses(0, "/"))
    }

    @Test
    fun `probe verdict table`() {
        val ok = "/tmp"
        val enosys = "pwd: getcwd: Function not implemented"
        assertEquals(SeccompFallbackPolicy.ProbeVerdict.FALSE_ALARM, SeccompFallbackPolicy.probeVerdict(0, ok, null, null))
        assertEquals(SeccompFallbackPolicy.ProbeVerdict.CONFIRMED, SeccompFallbackPolicy.probeVerdict(1, enosys, 0, ok))
        assertEquals(SeccompFallbackPolicy.ProbeVerdict.INEFFECTIVE, SeccompFallbackPolicy.probeVerdict(1, enosys, 1, enosys))
        assertEquals(SeccompFallbackPolicy.ProbeVerdict.INEFFECTIVE, SeccompFallbackPolicy.probeVerdict(1, enosys, null, null))
        assertEquals(SeccompFallbackPolicy.ProbeVerdict.INCONCLUSIVE, SeccompFallbackPolicy.probeVerdict(127, "not found", 0, ok))
    }
}
