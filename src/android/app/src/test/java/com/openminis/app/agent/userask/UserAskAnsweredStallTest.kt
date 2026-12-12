package com.openminis.app.agent.userask

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261125-UA] After a question card was answered the model replied "the
 * card is sent, pick and I'll go on" and the run ended (iOS session
 * 2F90102C). A: a deferred card's late result is marked as such, so history
 * no longer holds a synchronous-looking answer followed by a stop. B: one
 * hidden reminder when an answered card is followed by a short reply with no
 * tool call.
 */
class UserAskAnsweredStallTest {

    private val answered = """{"results":[{"answer":"Only tag fixed","i":0,"status":"answered"},{"i":1,"status":"dismissed"}]}"""
    private val allClosed = """{"results":[{"i":0,"status":"dismissed"},{"i":1,"status":"timeout"}]}"""

    // ── A: the filled-in deferred result ─────────────────────────────────

    @Test fun `a filled answered result carries deferred and the note and keeps results byte for byte`() {
        val out = UserAskDeferred.filledResult(answered, sendsAnswer = true)
        val o = JSONObject(out)
        assertTrue(o.getBoolean("deferred"))
        assertEquals(UserAskDeferred.FILLED_ANSWERED_NOTE, o.getString("note"))
        assertTrue(out, out.endsWith(answered.removePrefix("{")))
        assertEquals(UserAskResolver.parseResults(answered), UserAskResolver.parseResults(out))
        assertEquals(UserAskResolver.statuses(answered), UserAskResolver.statuses(out))
    }

    @Test fun `a card closed without an answer gets the closed note`() {
        val o = JSONObject(UserAskDeferred.filledResult(allClosed, sendsAnswer = false))
        assertTrue(o.getBoolean("deferred"))
        assertEquals(UserAskDeferred.FILLED_CLOSED_NOTE, o.getString("note"))
        assertEquals(UserAskDeferred.FILLED_CLOSED_NOTE, UserAskDeferred.filledNote(false))
        assertEquals(UserAskDeferred.FILLED_ANSWERED_NOTE, UserAskDeferred.filledNote(true))
    }

    @Test fun `filling is idempotent and leaves odd input alone`() {
        val once = UserAskDeferred.filledResult(answered, true)
        assertEquals(once, UserAskDeferred.filledResult(once, true))
        assertEquals("not json", UserAskDeferred.filledResult("not json", true))
        assertEquals("""{"deferred":true,"note":${JSONObject.quote(UserAskDeferred.FILLED_ANSWERED_NOTE)}}""", UserAskDeferred.filledResult("{}", true))
    }

    @Test fun `the note does not tell the model to end its turn`() {
        for (n in listOf(UserAskDeferred.FILLED_ANSWERED_NOTE, UserAskDeferred.FILLED_CLOSED_NOTE)) {
            assertFalse(n, n.contains("End your turn"))
            assertTrue(n.startsWith("Deferred card:"))
        }
    }

    @Test fun `the deferred delivery writes the filled result to the store, the fallback and memory`() {
        val co = ProductionSources.read("agent/userask/UserAskRecoveryCoordinator.kt")
        val body = co.substringAfter("private suspend fun deliverDeferredLocked(").substringBefore("\n    }\n")
        assertTrue(body.contains("val json = UserAskDeferred.filledResult(ask.resultJson ?: return null, UserAskDeferred.sendsAnswer(ask))"))
        assertTrue(body.contains("r.replaceToolResult(sid, ask.toolCallId, json)"))
        assertTrue(body.contains("ask.copy(consumed = false, resultJson = json)"))
        assertTrue(body.contains("return UserAskDeferredDelivery(sid, ask.toolCallId, json, message)"))
    }

    // ── B: the answered-card reminder ────────────────────────────────────

    private fun nudge(
        results: List<String> = listOf(answered),
        reply: String = "The card is sent; pick and I'll go on.",
        hasToolCalls: Boolean = false,
        exposed: Boolean = true,
        deferredRun: Boolean = false,
        isHelper: Boolean = false,
        endTurn: Boolean = true,
        cancelled: Boolean = false,
        userPromptWaiting: Boolean = false,
        alreadyNudged: Boolean = false,
    ) = UserAskAnsweredStall.shouldNudge(results, reply, hasToolCalls, exposed, deferredRun, isHelper, endTurn, cancelled, userPromptWaiting, alreadyNudged)

    @Test fun `an answered card followed by a short reply with no tool call is nudged`() {
        assertTrue(nudge())
        assertTrue("reply of 199 chars", nudge(reply = "x".repeat(199)))
        assertTrue("one of several results answered", nudge(results = listOf(allClosed, answered)))
        for (s in listOf("other", "delegated", "approved")) {
            assertTrue(s, nudge(results = listOf("""{"results":[{"i":0,"status":"$s"}]}""")))
        }
    }

    @Test fun `no nudge when nothing was answered`() {
        assertFalse(nudge(results = listOf(allClosed)))
        assertFalse(nudge(results = listOf("""{"results":[{"i":0,"status":"denied"}]}""")))
        assertFalse(nudge(results = listOf("""{"results":[{"i":0,"status":"unavailable"}]}""")))
        assertFalse(nudge(results = emptyList()))
        assertFalse("a still-deferred result", nudge(results = listOf(UserAskDeferred.toolResult(2))))
        assertFalse("a deferred card's late result", nudge(results = listOf(UserAskDeferred.filledResult(answered, true))))
    }

    @Test fun `no nudge outside the narrow case`() {
        assertFalse("long reply", nudge(reply = "x".repeat(200)))
        assertFalse("long reply after trim", nudge(reply = "  " + "x".repeat(200) + "  "))
        assertFalse(nudge(hasToolCalls = true))
        assertFalse(nudge(exposed = false))
        assertFalse(nudge(deferredRun = true))
        assertFalse(nudge(isHelper = true))
        assertFalse(nudge(endTurn = false))
        assertFalse(nudge(cancelled = true))
        assertFalse(nudge(userPromptWaiting = true))
        assertFalse("once per run", nudge(alreadyNudged = true))
    }

    private fun user(vararg parts: AgentContentPart) = LLMMessage(LLMMessage.Role.USER, "", contentParts = parts.toList())
    private fun assistant(text: String) = LLMMessage(LLMMessage.Role.ASSISTANT, text, contentParts = listOf(AgentContentPart.Text(text)))

    @Test fun `only the user_ask results right before the reply count`() {
        val ua = AgentContentPart.ToolResult("c1", "user_ask", answered)
        val shell = AgentContentPart.ToolResult("c2", "shell_execute", answered)
        assertEquals(listOf(answered), UserAskAnsweredStall.userAskResultsBeforeReply(listOf(user(shell, ua), assistant("ok"))))
        assertEquals(emptyList<String>(), UserAskAnsweredStall.userAskResultsBeforeReply(listOf(user(shell), assistant("ok"))))
        assertEquals("error results are not answers", emptyList<String>(),
            UserAskAnsweredStall.userAskResultsBeforeReply(listOf(user(ua.copy(isError = true)), assistant("ok"))))
        assertEquals("the reply must be last", emptyList<String>(),
            UserAskAnsweredStall.userAskResultsBeforeReply(listOf(user(ua), assistant("ok"), user(AgentContentPart.Text("next")))))
        assertEquals("an older card does not count", emptyList<String>(),
            UserAskAnsweredStall.userAskResultsBeforeReply(listOf(user(ua), assistant("ran"), user(shell), assistant("ok"))))
        assertEquals(emptyList<String>(), UserAskAnsweredStall.userAskResultsBeforeReply(listOf(assistant("ok"))))
    }

    @Test fun `only the turn right after the reminder may end empty`() {
        assertFalse(UserAskAnsweredStall.exemptsEmptyReply(-1, 0))
        assertTrue(UserAskAnsweredStall.exemptsEmptyReply(3, 4))
        assertFalse(UserAskAnsweredStall.exemptsEmptyReply(3, 5))
        assertFalse(UserAskAnsweredStall.exemptsEmptyReply(3, 3))
    }

    @Test fun `the reminder text is the agreed one`() {
        assertEquals(
            "<system-reminder>The user has already answered your question card — the answers are in the user_ask result above. " +
                "Carry on with what they chose. If their choice means nothing more to do, end your turn without replying.</system-reminder>",
            UserAskAnsweredStall.REMINDER,
        )
    }

    @Test fun `the agent loop sends the reminder once, exempts the silent end and logs ansNudged`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("var answeredAskNudgeTurn = -1"))
        assertTrue(vm.contains("hasText = turnHasText || deferredAskShown || silentAfterAnsweredNudge,"))
        assertTrue(vm.contains("UserAskAnsweredStall.exemptsEmptyReply(answeredAskNudgeTurn, turn)"))
        val branch = vm.substringAfter("if (com.openminis.app.agent.userask.UserAskAnsweredStall.shouldNudge(").substringBefore("\n                    continue\n")
        assertTrue(branch.contains("userAskResults = com.openminis.app.agent.userask.UserAskAnsweredStall.userAskResultsBeforeReply(agentHistory),"))
        assertTrue(branch.contains("deferredRun = userAskDeferredThisRun,"))
        assertTrue(branch.contains("isHelper = helperConfig != null,"))
        assertTrue(branch.contains("endTurn = cleanStop && !isEmptyTurn,"))
        assertTrue(branch.contains("alreadyNudged = answeredAskNudgeTurn >= 0,"))
        assertTrue(branch.contains("answeredAskNudgeTurn = turn"))
        assertTrue(branch.contains("val nudge = com.openminis.app.agent.userask.UserAskAnsweredStall.REMINDER"))
        assertTrue("persisted so a reload keeps alternation", branch.contains("chatRepository.appendMessage(nudgeSid, \"user\""))
        assertTrue(vm.contains("ansNudged=\${answeredAskNudgeTurn >= 0}"))
    }
}
