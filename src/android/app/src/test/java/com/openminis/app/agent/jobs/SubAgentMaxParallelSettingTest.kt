package com.openminis.app.agent.jobs

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-subagent-parallel-setting] The Settings › Sub Agents "parallel"
 * edit field (1..999, default 3) wired onto
 * [AgentJobRegistry.maxConcurrentChildJobsPerParent].
 *
 * AgentSettings needs an Android Context (SharedPreferences) and
 * applyMaxParallelChildJobs mutates global registry state, so this test pins
 * the two pieces that are testable as pure JVM units — the clamping constants
 * and the source-level wiring — and leaves the live preference round-trip to
 * the instrumented/manual paths.
 */
class SubAgentMaxParallelSettingTest {

    @Test
    fun `bounds and default match the agreed setting`() {
        assertEquals(1, AgentSettings.MIN_MAX_PARALLEL)
        assertEquals(999, AgentSettings.MAX_MAX_PARALLEL)
        assertEquals(3, AgentSettings.DEFAULT_MAX_PARALLEL)
    }

    @Test
    fun `registry clamp mirrors the settings bounds`() {
        val src = ProductionSources.read("agent/jobs/AgentJobRegistry.kt")
        // applyMaxParallelChildJobs clamps with the SAME constants the pref
        // store clamps with, so the two entry points cannot drift apart.
        assertTrue(
            "applyMaxParallelChildJobs must clamp to AgentSettings bounds",
            src.contains("applyMaxParallelChildJobs") &&
                src.contains("AgentSettings.MIN_MAX_PARALLEL") &&
                src.contains("AgentSettings.MAX_MAX_PARALLEL"),
        )
    }

    @Test
    fun `registry seeds its cap from the stored preference at app start`() {
        val app = ProductionSources.read("MinisApp.kt")
        assertTrue(
            "MinisApp.onCreate must call loadMaxParallelFromPrefs",
            app.contains("AgentJobRegistry.loadMaxParallelFromPrefs"),
        )
    }

    @Test
    fun `settings screen persists through setMaxParallel and applies live`() {
        val screen = ProductionSources.read("ui/settings/SubAgentsScreen.kt")
        assertTrue(
            "SubAgentsScreen must persist via AgentSettings.setMaxParallel",
            screen.contains("AgentSettings.setMaxParallel(context, parsed)"),
        )
        assertTrue(
            "SubAgentsScreen must apply the cap to the live registry",
            screen.contains("AgentJobRegistry.applyMaxParallelChildJobs(maxParallel)"),
        )
    }
}
