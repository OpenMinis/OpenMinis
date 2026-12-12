package com.openminis.app.scheduled

import com.openminis.app.ProductionSources
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261208-01, OpenMinis/OpenMinis#647] An unattended new chat - a
 * scheduled task's "new chat" fire or `minis-sessions-cli send` without a
 * session - never guesses a model. With no model named and no usable default
 * group both used to seed the first visible entry, so a task on "app default"
 * billed a model the user never chose, all night.
 */
class NoImplicitModelSeedTest {

    private val firstVisible = "allVisibleEntries().firstOrNull()"

    @Test fun `a scheduled new chat aborts instead of seeding the first visible entry`() {
        val src = ProductionSources.read("scheduled/ScheduledAgentRunner.kt")
        val newSession = src.substringAfter("ScheduledTargetMode.NewSession -> {")
            .substringBefore("private suspend fun resolveChildOfCurrent(")
        assertFalse(newSession.contains(firstVisible))
        assertTrue(newSession.contains("abort, no model is guessed"))
        // A cold-start fire reads the loaded config, not the empty placeholder.
        assertTrue(newSession.indexOf("awaitConfigLoaded()") in 0 until newSession.indexOf("defaultPrimaryGroupId"))
    }

    @Test fun `sessions-cli send refuses a new chat with no model and no default group`() {
        val src = ProductionSources.read("sandbox/offload/SessionsSend.kt")
        val create = src.substringAfter("private suspend fun createSession(")
        assertFalse(create.contains(firstVisible))
    }
}
