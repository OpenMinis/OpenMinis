package com.openminis.app.sandbox.offload

import com.openminis.app.ProductionSources
import com.openminis.app.scheduled.ScheduledTargetMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * [FIX-261130-02] `minis-scheduled create --target rerun`: the session
 * defaults to the chat running the command (iOS parity), and the session and
 * message are checked at create time - the message must be a USER message of
 * that session, by the message_id `minis-sessions-cli messages` prints. A
 * wrong id used to be stored and only failed at every fire.
 */
class ScheduledRerunTargetTest {

    private fun r(id: String, role: String, hasText: Boolean = true) =
        ScheduledTaskOffloadHandler.RerunRow(id, role, hasText)

    private val db = mapOf(
        "s1" to listOf(r("u1", "user"), r("a1", "assistant"), r("u2", "user"), r("img", "user", hasText = false)),
        "caller" to listOf(r("cu1", "user"), r("ca1", "assistant")),
    )
    private val lookup: (String) -> List<ScheduledTaskOffloadHandler.RerunRow>? = { db[it] }

    private fun target(session: String?, message: String?, caller: String? = null) =
        ScheduledTaskOffloadHandler.rerunTarget(session, message, caller, lookup)

    private fun assertRejected(session: String?, message: String?, caller: String?, vararg contains: String) {
        try {
            target(session, message, caller)
            fail("expected rejection for session=$session message=$message")
        } catch (e: IllegalArgumentException) {
            for (c in contains) assertTrue("message was: ${e.message}", e.message!!.contains(c))
        }
    }

    @Test
    fun `explicit session and a user message are accepted`() {
        assertEquals(ScheduledTargetMode.RerunMessage("s1", "u2"), target("s1", "u2"))
        assertEquals(ScheduledTargetMode.RerunMessage("s1", "u1"), target("s1", " u1 ", caller = "caller"))
    }

    @Test
    fun `session defaults to the chat running the command`() {
        assertEquals(ScheduledTargetMode.RerunMessage("caller", "cu1"), target(null, "cu1", caller = "caller"))
        assertEquals(ScheduledTargetMode.RerunMessage("caller", "cu1"), target("  ", "cu1", caller = "caller"))
    }

    @Test
    fun `no session and no caller chat is refused`() {
        assertRejected(null, "u1", null, "--session required for rerun target", "minis-sessions-cli list")
    }

    @Test
    fun `missing message names where to find one`() {
        assertRejected("s1", null, null, "--message required", "minis-sessions-cli messages --id s1")
    }

    @Test
    fun `unknown session is refused at create time`() {
        assertRejected("gone", "u1", null, "no chat session with id=gone", "minis-sessions-cli list")
    }

    @Test
    fun `a message that is not in the session is refused`() {
        // cu1 belongs to another session.
        assertRejected("s1", "cu1", "caller", "is not a message in session s1", "minis-sessions-cli messages --id s1")
        // An in-memory UI id style value that is not a stored row.
        assertRejected("s1", "6F9619FF-8B86-D011-B42D-00C04FC964FF", null, "is not a message in session s1")
    }

    @Test
    fun `an assistant message is refused`() {
        assertRejected("s1", "a1", null, "is a assistant message", "USER message", "minis-sessions-cli messages --id s1")
    }

    @Test
    fun `an attachments-only user message is refused at create time`() {
        // [FIX-261130-04] The retry path re-runs text only; it would fail on every fire.
        assertRejected("s1", "img", null, "has no text (attachments only)", "minis-sessions-cli messages --id s1")
    }

    @Test
    fun `repository not ready skips only the database checks`() {
        assertEquals(
            ScheduledTargetMode.RerunMessage("anything", "x"),
            ScheduledTaskOffloadHandler.rerunTarget("anything", "x", null, null),
        )
        try {
            ScheduledTaskOffloadHandler.rerunTarget(null, "x", null, null)
            fail("session is still required")
        } catch (_: IllegalArgumentException) {
        }
    }

    @Test
    fun `create routes the rerun branch through the check with the caller and a bare --message is refused`() {
        val src = ProductionSources.read("sandbox/offload/ScheduledTaskOffloadHandler.kt")
        assertTrue(src.contains("rerunTarget(session, args.get(\"message\"), callerSessionId, rerunLookup()) to defaulted"))
        assertTrue(src.contains("if (args.hasFlag(\"message\")) throw IllegalArgumentException(\"--message needs a value\")"))
        assertTrue(src.contains("hasText = !com.openminis.app.debug.HeadlessChatRunner.extractText(m.partsJson).isNullOrBlank(),"))
    }

    @Test
    fun `system prompt says where the rerun message id comes from and about the badge`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("(--session, default THIS chat) from a chosen user message (--message: the message_id of a role=user message, taken from `minis-sessions-cli messages --id <session_id>`"))
        assertTrue(vm.contains("When --session points at another chat, that chat shows no badge for the task in the chat list."))
        assertTrue(vm.contains("`retry --session <id> [--message <message_id>]`"))
    }
}
