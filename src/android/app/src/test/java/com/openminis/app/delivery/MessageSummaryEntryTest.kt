package com.openminis.app.delivery

import com.openminis.app.data.db.MessageEntity
import com.openminis.app.ui.chat.summary.MessageSummaryViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * [T-message-summary] The inbox parses a stored envelope into its visible
 * body and, for packages written before the tool existed, still shows a plain
 * row rather than dropping it.
 */
class MessageSummaryEntryTest {

    private fun entity(partsJson: String, role: String = "user") = MessageEntity(
        id = "m1",
        sessionId = MessageSummarySession.ID,
        role = role,
        partsJson = partsJson,
        createdAt = 42L,
        sortOrder = 0,
    )

    @Test
    fun `envelope becomes body plus provenance`() {
        val envelope = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.SUMMARY,
            senderId = "sender-1",
            senderTitle = "Login fix",
            atMs = 7L,
            body = "Summary body",
        )
        val entry = MessageSummaryViewModel.parseEntry(
            entity("""[{"type":"text","value":${org.json.JSONObject.quote(envelope)}}]"""),
        )!!
        assertEquals("Summary body", entry.body)
        assertEquals("Login fix", entry.senderTitle)
        assertEquals("sender-1", entry.senderId)
        assertEquals(42L, entry.createdAt)
    }

    @Test
    fun `plain text still renders with an empty sender`() {
        val entry = MessageSummaryViewModel.parseEntry(
            entity("""[{"type":"text","value":"legacy note"}]"""),
        )!!
        assertEquals("legacy note", entry.body)
        assertEquals("", entry.senderTitle)
        assertEquals("", entry.senderId)
    }

    @Test
    fun `blank and assistant rows are skipped`() {
        assertNull(MessageSummaryViewModel.parseEntry(entity("""[{"type":"text","value":""}]""")))
        assertNull(
            MessageSummaryViewModel.parseEntry(
                entity("""[{"type":"text","value":"x"}]""", role = "assistant"),
            ),
        )
    }
}
