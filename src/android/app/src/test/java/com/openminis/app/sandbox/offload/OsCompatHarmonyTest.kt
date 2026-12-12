package com.openminis.app.sandbox.offload

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261030-09] HarmonyOS detection. The old check accepted only "5" and
 * "6" as version prefixes and read a boolean flag as the version, so the
 * reporter's HarmonyOS 7.0.0 tablet was never recognised.
 */
class OsCompatHarmonyTest {

    private val hongMeng = "Linux version 6.6.0 (HongMeng Kernel 1.13.0)"
    private val linux = "Linux version 5.10.198-android13-4 (build-user@build-host)"

    @Test
    fun `the reporter's HarmonyOS 7 tablet is NEXT`() {
        val h = OsCompat.classifyHarmony(hasHarmonyFeature = true, versionProp = "7.0.0", kernelVersion = hongMeng)
        assertTrue(h.harmony)
        assertTrue(h.next)
        assertEquals(7, h.major)
        assertEquals("HarmonyOS 7.0.0 (HongMeng kernel)", h.label())
    }

    @Test
    fun `5, 6, 7 and later majors are NEXT without a version list`() {
        for (v in listOf("5.0.0", "5", "6.0.1", "7.0.0.109", "8.0", "12.1.0")) {
            assertTrue(v, OsCompat.classifyHarmony(true, v, null).next)
        }
    }

    @Test
    fun `HarmonyOS 2 to 4 still run on Linux and are not NEXT`() {
        for (v in listOf("2.0.0", "3.0.0", "4.2.0")) {
            val h = OsCompat.classifyHarmony(true, v, linux)
            assertTrue(v, h.harmony)
            assertFalse(v, h.next)
        }
    }

    @Test
    fun `a HongMeng kernel is NEXT even without any version property`() {
        val h = OsCompat.classifyHarmony(hasHarmonyFeature = false, versionProp = null, kernelVersion = hongMeng)
        assertTrue(h.harmony)
        assertTrue(h.next)
        assertEquals("HarmonyOS (version unknown) (HongMeng kernel)", h.label())
    }

    @Test
    fun `a plain Android device is not HarmonyOS`() {
        val h = OsCompat.classifyHarmony(false, null, linux)
        assertFalse(h.harmony)
        assertFalse(h.next)
        assertEquals("not HarmonyOS", h.label())
    }

    @Test
    fun `the old boolean flag value is not mistaken for a version`() {
        // hw_sc.build.os.enable is "true"; it must not parse as a version.
        val h = OsCompat.classifyHarmony(true, "true", linux)
        assertNull(h.version)
        assertFalse(h.next)
    }

    @Test
    fun `parseMajor handles the forms seen in the field`() {
        assertEquals(7, OsCompat.parseMajor("7.0.0"))
        assertEquals(7, OsCompat.parseMajor("7.0.0.109"))
        assertEquals(5, OsCompat.parseMajor("HarmonyOS 5.0.1"))
        assertNull(OsCompat.parseMajor(""))
        assertNull(OsCompat.parseMajor(null))
        assertNull(OsCompat.parseMajor("true"))
    }

    // [FIX-261031-12] The reporter's MatePad Air: HarmonyOS 7.0.0, but the
    // version property says 4.0.0 and /proc/version says Linux 6.6.98 with no
    // HongMeng in it. The Android API level of the compatibility layer gives
    // it away (AOSP-based HarmonyOS 2-4 is Android 10-12, API 29-31).
    private val compatKernel = "Linux version 6.6.98 (builder@huawei) (clang version 15.0.4) #1 SMP PREEMPT"

    @Test
    fun `the reporter's tablet - 4_0_0 property, Linux 6_6 kernel, API 36 - is NEXT`() {
        val h = OsCompat.classifyHarmony(hasHarmonyFeature = true, versionProp = "4.0.0", kernelVersion = compatKernel, sdkInt = 36)
        assertTrue(h.harmony)
        assertFalse(h.hongMengKernel)
        assertTrue(h.compatLayer)
        assertTrue(h.next)
        assertEquals("HarmonyOS 4.0.0 (Android compatibility layer, SDK 36)", h.label())
        // The property alone (no system feature) is enough too.
        assertTrue(OsCompat.classifyHarmony(false, "4.0.0", compatKernel, sdkInt = 35).next)
        assertTrue(OsCompat.classifyHarmony(true, null, compatKernel, sdkInt = 33).next)
    }

    @Test
    fun `HarmonyOS 2 to 4 on their own API levels are unchanged - not NEXT`() {
        for ((v, sdk) in listOf("2.0.0" to 29, "3.0.0" to 30, "4.0.0" to 31, "4.2.0" to 31, "4.2.0" to 32)) {
            val h = OsCompat.classifyHarmony(true, v, linux, sdkInt = sdk)
            assertTrue("$v/$sdk", h.harmony)
            assertFalse("$v/$sdk", h.next)
            assertFalse("$v/$sdk", h.compatLayer)
            assertEquals("HarmonyOS $v", h.label())
        }
    }

    @Test
    fun `5 and later are NEXT on any API level, with the label they had`() {
        for (sdk in listOf(0, 29, 31, 33, 36)) {
            val h = OsCompat.classifyHarmony(true, "5.0.1", null, sdkInt = sdk)
            assertTrue("$sdk", h.next)
            assertEquals("HarmonyOS 5.0.1", h.label())
        }
        assertEquals("HarmonyOS 7.0.0 (HongMeng kernel)", OsCompat.classifyHarmony(true, "7.0.0", hongMeng, sdkInt = 36).label())
    }

    @Test
    fun `a non-Huawei device on a new API level is still not HarmonyOS`() {
        for (sdk in listOf(33, 34, 35, 36)) {
            val h = OsCompat.classifyHarmony(false, null, compatKernel, sdkInt = sdk)
            assertFalse(h.harmony); assertFalse(h.next); assertFalse(h.compatLayer)
            assertEquals("not HarmonyOS", h.label())
        }
    }

    @Test
    fun `the old three-argument form gives the old result`() {
        val h = OsCompat.classifyHarmony(true, "4.0.0", compatKernel)
        assertEquals(0, h.sdkInt)
        assertFalse(h.next)
        assertEquals("HarmonyOS 4.0.0", h.label())
    }
}
