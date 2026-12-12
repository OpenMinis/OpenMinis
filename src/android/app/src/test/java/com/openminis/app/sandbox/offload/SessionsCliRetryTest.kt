package com.openminis.app.sandbox.offload

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.debug.HeadlessChatRunner
import com.openminis.app.sandbox.NativeOffloadRequest
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * [FIX-261130-02] `minis-sessions-cli retry --session <id> [--message <id>]`
 * through the real handler on an in-memory Room DB. The message id is the
 * database row id `messages` prints - the id the retry path is handed - so
 * the iOS mismatch (stored id vs in-memory UUID) cannot happen here.
 * `--session` is never defaulted, as on iOS.
 */
@RunWith(RobolectricTestRunner::class)
class SessionsCliRetryTest {

    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository
    private val retried = mutableListOf<Pair<String, String>>()
    private var retryStatus = "Retrying"
    private val running = mutableSetOf<String>()
    private val childWork = mutableSetOf<String>()
    private var retryReason: String? = null
    private lateinit var sid: String
    private lateinit var callerSid: String

    private fun cli(withRetry: Boolean = true) = SessionsOffloadHandler(
        repo, isRunning = { it in running }, hasLiveJob = { false }, hasChildWork = { it in childWork },
        sendPort = SessionsSendPort(
            models = { null },
            createSession = { null },
            prompt = { _, _ -> HeadlessChatRunner.PromptResult("Running", null, false) },
            retry = if (!withRetry) null else { s, m ->
                retried += s to m
                HeadlessChatRunner.PromptResult(retryStatus, if (retryStatus == "Error") (retryReason ?: "no_provider_resolved_in_5s") else null, false, deletedMessageCount = 1)
            },
        ),
    )

    private fun msg(session: String, id: String, role: String, text: String, order: Int) = MessageEntity(
        id = id, sessionId = session, role = role,
        partsJson = """[{"type":"text","value":"$text"}]""",
        createdAt = 1_000L + order, sortOrder = order,
    )

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(org.robolectric.RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
        runBlocking {
            sid = repo.createSession(modelId = "opus", title = "t").id
            callerSid = repo.createSession(modelId = "opus", title = "caller").id
            repo.dao.insertMessage(msg(sid, "u1", "user", "first question", 0))
            repo.dao.insertMessage(msg(sid, "a1", "assistant", "answer", 1))
            repo.dao.insertMessage(msg(sid, "u2", "user", "second question", 2))
            repo.dao.insertMessage(msg(sid, "a2", "assistant", "answer 2", 3))
            repo.dao.insertMessage(
                MessageEntity(
                    id = "img", sessionId = sid, role = "user",
                    partsJson = """[{"type":"image","value":"/var/minis/attachments/a.png"}]""",
                    createdAt = 1_010L, sortOrder = 4,
                ),
            )
        }
    }

    @After
    fun tearDown() = db.close()

    private fun run(vararg argv: String, caller: String = "terminal", h: SessionsOffloadHandler = cli()): Pair<Int, JSONObject> {
        val r = h.handle(NativeOffloadRequest(pid = 1, argv = listOf("minis-sessions-cli") + argv.toList(), env = emptyMap(), cwd = "/", sessionId = caller))
        return r.exitCode to JSONObject(r.output.trim())
    }

    @Test
    fun `retry from an explicit user message hands that database id to the retry path`() {
        val (exit, out) = run("retry", "--session", sid, "--message", "u1")
        assertEquals(out.toString(), 0, exit)
        assertTrue(out.getBoolean("ok"))
        assertEquals("retry", out.getString("action"))
        val data = out.getJSONObject("data")
        assertEquals(sid, data.getString("session_id"))
        assertEquals("u1", data.getString("message_id"))
        assertEquals("Retrying", data.getString("status"))
        assertEquals("first question", data.getString("prompt"))
        assertEquals("opus", data.getString("model_name"))
        assertEquals(1, data.getInt("deleted_message_count"))
        assertEquals(listOf(sid to "u1"), retried)
    }

    @Test
    fun `without --message the last user message is retried`() {
        runBlocking { repo.dao.deleteMessagesAfter(sid, 4) } // drop the attachments-only row (sort order 4)
        val (exit, out) = run("retry", "--session", sid)
        assertEquals(out.toString(), 0, exit)
        assertEquals("u2", out.getJSONObject("data").getString("message_id"))
        assertEquals(listOf(sid to "u2"), retried)
    }

    @Test
    fun `an attachments-only user message is refused, explicitly or as the default`() {
        // [FIX-261130-04] retryFromMessage re-runs text only and returned
        // without doing anything for such a message, while the CLI said Retrying.
        for (argv in listOf(listOf("retry", "--session", sid, "--message", "img"), listOf("retry", "--session", sid))) {
            val (exit, out) = run(*argv.toTypedArray())
            assertEquals("$argv: $out", 1, exit)
            assertEquals("$argv", "message_has_no_text", out.getString("error"))
        }
        assertTrue(retried.isEmpty())
    }

    @Test
    fun `a parent whose sub agent is still working is busy`() {
        childWork += sid
        val (exit, out) = run("retry", "--session", sid, "--message", "u1")
        assertEquals(1, exit)
        assertEquals("busy", out.getString("error"))
        assertTrue(retried.isEmpty())
    }

    @Test
    fun `a reason the chat gives for not starting is passed through with the iOS code`() {
        retryStatus = "Error"
        for ((reason, code) in listOf(
            "message_compacted" to "message_compacted",
            "busy" to "busy",
            "message_has_no_text" to "message_has_no_text",
            "retry_not_started" to "retry_not_started",
            "no_provider_resolved_in_5s" to "retry_not_started",
        )) {
            retryReason = reason
            val (exit, out) = run("retry", "--session", sid, "--message", "u1")
            assertEquals(reason, 1, exit)
            assertEquals(reason, code, out.getString("error"))
        }
    }

    @Test
    fun `--session is required and never defaults to the calling chat`() {
        val (exit, out) = run("retry", caller = callerSid)
        assertEquals(2, exit)
        assertEquals("invalid_arguments", out.getString("error"))
        assertTrue(out.getString("message").contains("retry needs --session"))
        assertTrue(retried.isEmpty())
    }

    @Test
    fun `the chat running the command cannot retry itself`() {
        val (exit, out) = run("retry", "--session", callerSid, caller = callerSid)
        assertEquals(2, exit)
        assertTrue(out.getString("message"), out.getString("message").contains("--target rerun"))
        assertTrue(retried.isEmpty())
    }

    @Test
    fun `unknown session, unknown message and assistant message are refused before any retry`() {
        val cases = listOf(
            listOf("retry", "--session", "nope") to "session_not_found",
            listOf("retry", "--session", sid, "--message", "zzz") to "message_not_found",
            listOf("retry", "--session", sid, "--message", "a1") to "not_a_user_message",
            listOf("retry", "--session", callerSid) to "message_not_found",
            listOf("retry", "--session") to "invalid_arguments",
            listOf("retry", "--session", sid, "--message") to "invalid_arguments",
        )
        for ((argv, code) in cases) {
            val (exit, out) = run(*argv.toTypedArray())
            assertFalse("$argv: $out", out.getBoolean("ok"))
            assertEquals("$argv: $out", code, out.getString("error"))
            assertEquals("$argv", if (code == "invalid_arguments") 2 else 1, exit)
        }
        assertTrue(retried.isEmpty())
        val (_, notUser) = run("retry", "--session", sid, "--message", "a1")
        assertTrue(notUser.getString("message").contains("messages --id $sid"))
    }

    @Test
    fun `a session still running a turn is refused as busy`() {
        running += sid
        val (exit, out) = run("retry", "--session", sid, "--message", "u1")
        assertEquals(1, exit)
        assertEquals("busy", out.getString("error"))
        assertTrue(retried.isEmpty())
    }

    @Test
    fun `a retry the chat could not start is retry_not_started with its reason`() {
        retryStatus = "Error"
        val (exit, out) = run("retry", "--session", sid, "--message", "u2")
        assertEquals(1, exit)
        assertEquals("retry_not_started", out.getString("error"))
        assertTrue(out.getString("message"), out.getString("message").contains("no_provider_resolved_in_5s"))
    }

    @Test
    fun `no retry port is unavailable`() {
        val (exit, out) = run("retry", "--session", sid, "--message", "u1", h = cli(withRetry = false))
        assertEquals(1, exit)
        assertEquals("unavailable", out.getString("error"))
    }

    @Test
    fun `help and the unknown-command list name retry`() {
        val r = cli().handle(NativeOffloadRequest(pid = 1, argv = listOf("minis-sessions-cli", "--help"), env = emptyMap(), cwd = "/", sessionId = "terminal"))
        assertTrue(r.output.contains("retry --session <session_id> [--message <message_id>]"))
        val bad = cli().handle(NativeOffloadRequest(pid = 1, argv = listOf("minis-sessions-cli", "frob"), env = emptyMap(), cwd = "/", sessionId = "terminal"))
        assertTrue(bad.output.contains("send, retry, status"))
    }

    @Test
    fun `the app wires retry to HeadlessChatRunner retry`() {
        val src = com.openminis.app.ProductionSources.read("sandbox/offload/SessionsSend.kt")
        assertTrue(src.contains("HeadlessChatRunner.retry(\n                    context = app, sessionId = sid, messageId = mid, wait = false, timeoutMs = 0L,"))
    }

    @Test
    fun `headless retry waits for the chat to load and reports a retry that did not start`() {
        // [FIX-261130-04] The order matters: load first (ids are looked up in
        // the loaded messages), then the compacted check, then the start.
        val runner = com.openminis.app.ProductionSources.read("debug/HeadlessChatRunner.kt")
        val body = runner.substringAfter("    suspend fun retry(").substringBefore("    suspend fun rerunFromToolBlock(")
        val load = body.indexOf("if (!vm.awaitSessionLoaded(SESSION_LOAD_TIMEOUT_MS)) {")
        val compacted = body.indexOf("?.isCompactedHistory == true) {")
        val start = body.indexOf("val refused = vm.startRetryFromMessage(targetMsgId)")
        assertTrue("load=$load compacted=$compacted start=$start", load in 0 until compacted && compacted < start)
        assertFalse("no fire-and-forget retry left", body.contains("vm.retryFromMessage(targetMsgId)"))
        // The bubble's own Retry still goes through the same checks, unchanged.
        val vm = com.openminis.app.ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("    fun retryFromMessage(messageId: String) {\n        startRetryFromMessage(messageId)\n    }"))
        assertTrue(vm.contains("if (message.content.isBlank()) return RETRY_NO_TEXT"))
        assertFalse("the compacted refusal is for outside callers only", vm.contains("isCompactedHistory) return RETRY_COMPACTED"))
    }
}
