package com.openminis.app.scheduled

import com.openminis.app.ProductionSources
import com.openminis.app.sandbox.offload.ScheduledTaskOffloadHandler
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261111-06] `create` names the chat its fires land in when that is
 * known at creation (ref OpenMinis/OpenMinis#514).
 */
class ScheduledCreateSessionIdTest {

    @Test fun `follow-up and rerun report their session, new does not`() {
        assertEquals("S1", ScheduledTaskOffloadHandler.createdSessionId(ScheduledTargetMode.AppendToSession("S1")))
        assertEquals("S2", ScheduledTaskOffloadHandler.createdSessionId(ScheduledTargetMode.RerunMessage("S2", "M")))
        assertNull(ScheduledTaskOffloadHandler.createdSessionId(ScheduledTargetMode.NewSession))
    }

    @Test fun `create appends it after the existing fields`() {
        val h = ProductionSources.read("sandbox/offload/ScheduledTaskOffloadHandler.kt")
        val create = h.substringAfter("private fun handleCreate(").substringBefore("\n    private fun ")
        assertTrue(create.indexOf(".put(\"deliveryTarget\"") in 0 until create.indexOf("createdSessionId(target)?.let { out.put(\"sessionId\", it) }"))
    }
}
