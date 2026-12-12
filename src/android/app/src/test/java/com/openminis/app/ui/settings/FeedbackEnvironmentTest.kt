package com.openminis.app.ui.settings

import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261030-14] The bug report and the feedback mail carry PRoot's seccomp state. */
class FeedbackEnvironmentTest {

    private val env = FeedbackEnvironment(
        osVersion = "16", sdkInt = 36, versionName = "1.16", versionCode = 38,
        manufacturer = "HUAWEI", model = "LRT-W30",
        harmony = "HarmonyOS 7.0.0 (HongMeng kernel), NEXT",
        sandboxMode = "seccomp fast path (default)",
        prootSeccomp = "unavailable (1 Operation not permitted), syscall -1 trap seen",
        accessibility = "ON, keepOnline=false",
    )

    @Test
    fun `the issue table has a PRoot seccomp row next to HarmonyOS and Sandbox Mode`() {
        val body = env.issueBody()
        assertTrue(body.contains("| HarmonyOS | HarmonyOS 7.0.0 (HongMeng kernel), NEXT |"))
        assertTrue(body.contains("| Sandbox Mode | seccomp fast path (default) |"))
        assertTrue(body.contains("| PRoot seccomp | unavailable (1 Operation not permitted), syscall -1 trap seen |"))
    }

    @Test
    fun `the mail body has a PRoot seccomp line`() {
        val body = env.mailBody()
        assertTrue(body.contains("PRoot seccomp: unavailable (1 Operation not permitted), syscall -1 trap seen"))
        assertTrue(body.contains("HarmonyOS: HarmonyOS 7.0.0 (HongMeng kernel), NEXT"))
        assertTrue(body.contains("App Version: 1.16 (38)"))
    }

    @Test
    fun `both bodies carry the accessibility line`() {
        assertTrue(env.issueBody().contains("| Accessibility | ON, keepOnline=false |"))
        assertTrue(env.mailBody().contains("Accessibility: ON, keepOnline=false"))
    }
}
