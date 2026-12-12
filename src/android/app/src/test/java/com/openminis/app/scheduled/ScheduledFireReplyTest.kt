package com.openminis.app.scheduled

import com.openminis.app.debug.HeadlessChatRunner
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * [FIX-261111-07] The reply reported for a scheduled fire is its conclusion,
 * not the opener before its tool calls (ref OpenMinis/OpenMinis#514).
 */
class ScheduledFireReplyTest {

    private fun text(t: String) = """[{"type":"text","value":${org.json.JSONObject.quote(t)}}]"""
    private val toolUse = """[{"type":"toolUse","value":{"toolUseId":"c1","name":"shell_execute"}}]"""
    private val toolResult = """[{"type":"toolResult","value":{"toolUseId":"c1","content":"ok"}}]"""
    private val sent = ScheduledTaskMarker("T1", "L", null, "p").xml

    private fun reply(vararg rows: Pair<String, String>) =
        HeadlessChatRunner.responseTextFor(sent, rows.toList(), fromIndex = 0)

    @Test fun `speak, call a tool, conclude - the conclusion`() {
        assertEquals(
            "Disk is 40% full.",
            reply(
                "user" to text(sent),
                "assistant" to """[{"type":"text","value":"Let me check."},${toolUse.removePrefix("[")}""",
                "user" to toolResult,
                "assistant" to text("Disk is 40% full."),
            ),
        )
    }

    @Test fun `a single segment is reported as before`() {
        assertEquals("Hello.", reply("user" to text(sent), "assistant" to text("Hello.")))
    }

    @Test fun `no text at all is null`() {
        assertNull(reply("user" to text(sent), "assistant" to toolUse, "user" to toolResult))
        assertNull(reply("user" to text(sent)))
    }

    @Test fun `a blank last segment does not hide the conclusion`() {
        assertEquals(
            "Done.",
            reply("user" to text(sent), "assistant" to text("Done."), "assistant" to text("  ")),
        )
    }

    @Test fun `the next user turn ends the fire`() {
        assertEquals(
            "Fire answer.",
            reply(
                "user" to text(sent),
                "assistant" to text("Fire answer."),
                "user" to text("an unrelated question"),
                "assistant" to text("Unrelated answer."),
            ),
        )
    }

    @Test fun `an inserted fire keeps its first text`() {
        val inserted = ScheduledTaskMarker("T1", "L", null, "p", insertedMidTask = true).xml
        assertEquals(
            "Disk is 40% full.",
            reply(
                "user" to text(inserted),
                "assistant" to text("Disk is 40% full."),
                "assistant" to text("Long thing finished."),
            ),
        )
    }
}
