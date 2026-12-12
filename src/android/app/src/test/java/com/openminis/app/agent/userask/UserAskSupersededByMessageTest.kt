package com.openminis.app.agent.userask

import com.openminis.app.ProductionSources
import com.openminis.app.ui.chat.ToolBlockStatus
import com.openminis.app.ui.chat.UserAskCardPhase
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261114-07] A new message from the user passes over every question card
 * still waiting - in particular one with NO time limit, which nothing else
 * ever closes. Android's counterpart of iOS UserAskSupersededByMessageTests
 * (FIX-261113-06): the behaviour was already in place here, these cases pin it
 * for the no-limit ask on each path a card can wait on.
 */
class UserAskSupersededByMessageTest {

    private val t0 = 1_000_000_000L
    private val day = 24 * 3600_000L
    private val opt = UserAskQuestion(UserAskQuestionType.OPTIONS, "Which DB?", header = "DB",
        options = listOf(UserAskOption("SQLite"), UserAskOption("Postgres")))
    private val conf = UserAskQuestion(UserAskQuestionType.CONFIRM, "rm -rf build/", impact = "deletes output", risk = UserAskRisk.HIGH)

    private val snapshot = JSONArray()
        .put(JSONObject().put("type", "toolUse").put("value", JSONObject().put("toolUseId", "tc1").put("name", "user_ask").put("input", "{}")))
        .toString()

    /** timeoutMinutes 0 = "no time limit". */
    private fun noLimitAsk() = PendingAsk.create("req1", "s1", "tc1", listOf(opt, conf), t0, 0)

    private class MemRecords : UserAskRecords {
        val map = LinkedHashMap<String, UserAskRecord>()
        override fun all(): Map<String, UserAskRecord> = synchronized(map) { map.toMap() }
        override fun save(r: UserAskRecord) { synchronized(map) { map[r.ask.requestId] = r } }
        override fun remove(requestId: String) { synchronized(map) { map.remove(requestId) } }
    }

    private class MemTranscript : UserAskTranscript {
        val rows = mutableListOf<Pair<String, String>>()
        override suspend fun sessionExists(sessionId: String) = true
        override suspend fun partsJsonRows(sessionId: String) = synchronized(rows) { rows.map { it.second } }
        override suspend fun append(sessionId: String, role: String, partsJson: String) { synchronized(rows) { rows += role to partsJson } }
    }

    private lateinit var records: MemRecords
    private lateinit var transcript: MemTranscript
    private val reloads = mutableListOf<Pair<String, Boolean>>()

    @Before fun setUp() {
        UserAskCenter.resetForTest()
        UserAskRecoveryCoordinator.resetForTest()
        records = MemRecords()
        transcript = MemTranscript()
        reloads.clear()
        UserAskRecoveryCoordinator.install(records, transcript, { sid, resume -> synchronized(reloads) { reloads += sid to resume } }, scanOthers = false)
        UserAskCenter.onChanged = { records.onAskChanged(it) }
        UserAskCenter.onResolvedWithoutWaiter = null
    }

    @After fun tearDown() {
        UserAskCenter.resetForTest()
        UserAskRecoveryCoordinator.resetForTest()
    }

    /** The app was killed while the no-limit card waited; it is opened again [afterMs] later. */
    private suspend fun killedThenRestored(afterMs: Long) {
        records.save(UserAskRecord(noLimitAsk(), snapshot, emptyList()))
        transcript.rows += "user" to """[{"type":"text","value":"set up the db"}]"""
        UserAskRecoveryCoordinator.restoreForSession("s1", nowMs = t0 + afterMs)
    }

    @Test fun `an ask with no time limit never expires on its own`() {
        val a = noLimitAsk()
        assertNull(a.expiresAtMs)
        assertFalse(a.isExpired(t0 + 6 * day))
        assertEquals(
            UserAskRecoveryAction.AWAIT_USER,
            UserAskRecovery.action(UserAskRecord(a, snapshot, emptyList()), t0 + 6 * day, toolResultInStore = false),
        )
    }

    @Test fun `restored after a kill it still waits - the question can be answered`() = runBlocking {
        killedThenRestored(3 * day)
        assertEquals(UserAskState.PENDING, UserAskCenter.ask("tc1")!!.state)
        assertTrue(UserAskCenter.hasPendingAsk("s1"))
        assertEquals(setOf("tc1"), UserAskRecoveryCoordinator.pendingToolCallIds("s1"))
    }

    @Test fun `a new message closes the restored no-limit card as replaced and tells the model dismissed`() = runBlocking {
        killedThenRestored(3 * day)
        val parts = UserAskRecoveryCoordinator.supersedeRecovered("s1")
        assertNotNull(parts)
        // The card: closed, not answerable, with the "replaced by your new message" reason.
        val a = UserAskCenter.ask("tc1")!!
        assertEquals(UserAskState.DISMISSED, a.state)
        assertEquals(UserAskDismissReason.SUPERSEDED_BY_USER_MESSAGE, a.dismissReason)
        UserAskCenter.submitQuestion(a.requestId, 0)
        assertEquals("a late tap changes nothing", UserAskState.DISMISSED, UserAskCenter.ask("tc1")!!.state)
        // Not counted as waiting any more.
        assertFalse(UserAskCenter.hasPendingAsk("s1"))
        assertTrue(UserAskRecoveryCoordinator.pendingToolCallIds("s1").isEmpty())
        // The model: one dismissed entry per question, in memory and in the stored row.
        assertEquals(
            listOf(UserAskResultStatus.DISMISSED, UserAskResultStatus.DISMISSED),
            UserAskResolver.statuses(parts!!.single { it.id == "tc1" }.content),
        )
        assertEquals("user", transcript.rows.last().first)
        assertTrue(transcript.rows.last().second.contains("dismissed"))
        assertTrue("the send's own path neither reloads nor resumes the old run", reloads.isEmpty())
    }

    @Test fun `after the message the card does not come back on the next launch`() = runBlocking {
        killedThenRestored(3 * day)
        UserAskRecoveryCoordinator.supersedeRecovered("s1")
        assertTrue("the record is gone", records.all().isEmpty())
        val rowsBefore = transcript.rows.size
        // Next launch: a fresh process has an empty center.
        UserAskCenter.resetForTest()
        UserAskCenter.onChanged = { records.onAskChanged(it) }
        assertFalse(UserAskRecoveryCoordinator.restoreForSession("s1", nowMs = t0 + 4 * day))
        assertNull(UserAskCenter.ask("tc1"))
        assertFalse(UserAskCenter.hasPendingAsk("s1"))
        assertEquals("nothing is written twice", rowsBefore, transcript.rows.size)
    }

    @Test fun `a no-limit card waiting on a live tool call is dismissed by a queued message`() {
        UserAskCenter.begin(noLimitAsk())
        UserAskCenter.tick(t0 + 3 * day)
        assertEquals(UserAskState.PENDING, UserAskCenter.ask("tc1")!!.state)
        UserAskCenter.dismissPending("s1", UserAskDismissReason.SUPERSEDED_BY_USER_MESSAGE)
        val a = UserAskCenter.ask("tc1")!!
        assertEquals(UserAskState.DISMISSED, a.state)
        assertEquals(listOf(UserAskResultStatus.DISMISSED, UserAskResultStatus.DISMISSED), UserAskResolver.statuses(a.resultJson!!))
        assertFalse(UserAskCenter.hasPendingAsk("s1"))
    }

    @Test fun `another chat's cards are left alone`() {
        UserAskCenter.begin(noLimitAsk())
        UserAskCenter.dismissPending("other", UserAskDismissReason.SUPERSEDED_BY_USER_MESSAGE)
        assertEquals(UserAskState.PENDING, UserAskCenter.ask("tc1")!!.state)
    }

    @Test fun `the card never reads waiting once it is closed or its record is gone`() {
        fun phase(livePending: Boolean, liveTerminal: Boolean, hasResults: Boolean, status: ToolBlockStatus?) =
            UserAskCardPhase.resolve(livePending, liveTerminal, hasResults, requestParses = true, status = status)
        // Dismissed in this process.
        assertEquals(UserAskCardPhase.RESOLVED_LIVE, phase(false, true, false, ToolBlockStatus.RUNNING))
        // Reloaded with its stored dismissed result.
        assertEquals(UserAskCardPhase.RESOLVED_STORED, phase(false, false, true, ToolBlockStatus.SUCCESS))
        // Reloaded with neither a record nor a result (a stored call loads as ended): the plain pill.
        assertEquals(UserAskCardPhase.NOT_ASKED, phase(false, false, false, ToolBlockStatus.SUCCESS))
    }

    @Test fun `every way the user sends a message supersedes, a programmatic prompt does not`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        // Queue path: a reply is running.
        val enqueue = vm.substringAfter("if ((trimmed.isBlank() && pendingAttachments.isEmpty()) || !(_isStreaming.value || _isCompacting.value)) return").take(700)
        assertTrue(enqueue.contains("if (ownsComposer) {"))
        assertTrue(enqueue.contains("UserAskCenter.dismissPending("))
        assertTrue(enqueue.contains("UserAskDismissReason.SUPERSEDED_BY_USER_MESSAGE"))
        // Direct path: nothing is running (restored card, deferred card).
        val send = vm.substringAfter("    private fun sendMessage(").substringBefore("val persistedUser = chatRepository.appendMessage(")
        val guarded = send.substringAfter("if (!headless) {\n                com.openminis.app.agent.userask.UserAskRecoveryCoordinator.supersedeRecovered(activeSessionId)").take(400)
        assertTrue("restored cards, before the user row", guarded.isNotEmpty())
        assertTrue("deferred cards too", guarded.contains("supersedeDeferredAsks(activeSessionId)"))
        // A stored call with no result loads as ended, so its card cannot sit in WAITING.
        assertTrue(vm.contains("result == null -> ToolBlockStatus.SUCCESS"))
    }
}
