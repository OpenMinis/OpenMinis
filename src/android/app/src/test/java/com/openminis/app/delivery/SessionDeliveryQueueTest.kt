package com.openminis.app.delivery

import com.openminis.app.ui.chat.QueuedPrompt
import com.openminis.app.ui.chat.QueuedPromptBatching
import com.openminis.app.ui.chat.QueuedPromptOrigin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-message-summary] A delivery that lands while its target is streaming
 * must be persisted as a row that still begins with the envelope. Merging it
 * with a user prompt would break the body/provenance rendering after reload.
 */
class SessionDeliveryQueueTest {

    private fun user(id: String) =
        QueuedPrompt(id = id, text = "u$id", origin = QueuedPromptOrigin.USER)

    private fun delivery(id: String) = QueuedPrompt(
        id = id,
        text = SessionDeliveryMarker.buildEnvelope(
            kind = SessionDeliveryMarker.Kind.DIRECT,
            senderId = "sender",
            senderTitle = "Sender",
            atMs = 0L,
            body = "body",
        ),
        origin = QueuedPromptOrigin.PROGRAMMATIC,
        isDeliveryEnvelope = true,
    )

    @Test
    fun `a delivery drains alone`() {
        val batch = QueuedPromptBatching.nextDrainBatch(listOf(delivery("d1")))
        assertEquals(listOf("d1"), batch.map { it.id })
    }

    @Test
    fun `two deliveries drain one at a time`() {
        val queue = listOf(delivery("d1"), delivery("d2"))
        assertEquals(listOf("d1"), QueuedPromptBatching.nextDrainBatch(queue).map { it.id })
        assertEquals(
            listOf("d2"),
            QueuedPromptBatching.nextDrainBatch(queue.drop(1)).map { it.id },
        )
    }

    @Test
    fun `a user prompt does not merge with a later delivery`() {
        val queue = listOf(user("u1"), delivery("d1"))
        assertEquals(listOf("u1"), QueuedPromptBatching.nextDrainBatch(queue).map { it.id })
    }

    @Test
    fun `a delivery waits at the tool boundary even before a user prompt`() {
        val queue = listOf(delivery("d1"), user("u1"))
        assertEquals(listOf("u1"), QueuedPromptBatching.nextInsertBatch(queue).map { it.id })
        assertTrue(QueuedPromptBatching.nextInsertBatch(listOf(delivery("d1"))).isEmpty())
    }
}
