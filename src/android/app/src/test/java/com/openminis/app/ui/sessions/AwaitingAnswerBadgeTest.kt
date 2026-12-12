package com.openminis.app.ui.sessions

import com.openminis.app.ProductionSources
import com.openminis.app.agent.userask.PendingAsk
import com.openminis.app.agent.userask.UserAskCenter
import com.openminis.app.agent.userask.UserAskState
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.FolderEntity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261028-04] A chat with a user_ask card waiting for an answer shows the
 * card's glyph on its row corner and on its collapsed group's tile.
 */
class AwaitingAnswerBadgeTest {

    private val now = 1_000_000L

    private fun ask(id: String, sid: String, state: UserAskState = UserAskState.PENDING, expires: Long? = null) =
        PendingAsk(
            requestId = id, sessionId = sid, toolCallId = "tc-$id", questions = emptyList(), answers = emptyList(),
            state = state, createdAtMs = 0, expiresAtMs = expires, timeoutMinutes = 0,
        )

    @Test
    fun `pending asks within their deadline count, others do not`() {
        val asks = listOf(
            ask("1", "open"),
            ask("2", "timed", expires = now + 60_000),
            ask("3", "expired", expires = now - 1),
            ask("4", "answered", state = UserAskState.ANSWERED),
        ).associateBy { it.requestId }
        assertEquals(setOf("open", "timed"), UserAskCenter.awaitingIds(asks, now))
    }

    @Test
    fun `a group with a waiting member reports it`() {
        val blocks = partitionByFolder(
            sessions = listOf(
                ChatSessionEntity(id = "s1", modelId = "m", createdAt = 0, updatedAt = 0, folderId = "a"),
                ChatSessionEntity(id = "s2", modelId = "m", createdAt = 0, updatedAt = 0, folderId = "b"),
            ),
            folders = listOf(
                FolderEntity(id = "a", name = "A", createdAt = 0, updatedAt = 0),
                FolderEntity(id = "b", name = "B", createdAt = 0, updatedAt = 0),
            ),
            expandedFolderId = null,
            awaitingIds = setOf("s1"),
        ).first
        assertTrue(blocks.first { it.folder.id == "a" }.anyAwaitingAnswer)
        assertFalse(blocks.first { it.folder.id == "b" }.anyAwaitingAnswer)
    }

    /** Drift guard: the row and the collapsed tile draw it ahead of the paused badge. */
    @Test
    fun `row and tile show the waiting badge before the paused one`() {
        val src = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertTrue(src.contains("if (session.id in awaitingIds) {\n                AwaitingAnswerBadge("))
        assertTrue(src.contains("if (block.isCollapsed && block.anyAwaitingAnswer) {"))
        assertTrue(src.contains("} else if (block.isCollapsed && block.anyPaused) {"))
    }
}
