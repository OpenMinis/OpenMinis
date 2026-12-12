package com.openminis.app.sandbox.offload

import androidx.room.Room
import com.openminis.app.ProductionSources
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.debug.HeadlessChatRunner
import com.openminis.app.sandbox.NativeOffloadRequest
import com.openminis.app.scheduled.ScheduledModelSource
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * [FEAT-261125-42] `minis-sessions-cli send "<prompt>" [--session id] [--model spec]`
 * through the real handler on an in-memory Room DB: a new chat is bound to
 * the model group or entry --model names (group name in any letter case,
 * `group:<id>`, `entry:<id>`), a name that matches nothing is
 * `model_not_found` and starts no chat, and the answer names the model.
 */
@RunWith(RobolectricTestRunner::class)
class SessionsCliSendTest {

    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository
    private lateinit var cli: SessionsOffloadHandler

    private val entries = listOf(
        ScheduledModelSource.EntryRef("inst-a/opus", "opus", visible = true),
        ScheduledModelSource.EntryRef("inst-a/flash", "flash", visible = true),
    )
    private val groups = listOf(
        ScheduledModelSource.GroupRef("g-light", "Light Models"),
        ScheduledModelSource.GroupRef("g-heavy", "Heavy"),
    )
    private val created = mutableListOf<ScheduledModelSource.Resolved?>()
    private val prompts = mutableListOf<Pair<String, String>>()
    private var promptStatus = "Running"

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(org.robolectric.RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
        cli = SessionsOffloadHandler(
            repo, isRunning = { false }, hasLiveJob = { false },
            sendPort = SessionsSendPort(
                models = { entries to groups },
                // As the app does it: a row, its source, and the binding --model resolved to.
                createSession = { model ->
                    created += model
                    val seed = model?.modelId ?: "seed"
                    val s = repo.createSession(modelId = seed, title = null)
                    repo.dao.updateSource(s.id, SessionsSendPort.SOURCE)
                    model?.let { repo.updateSessionBinding(s.id, it.bindingJson, seed) }
                    SessionsSendPort.NewSession(s.id, model?.groupName ?: model?.modelId ?: "Default Group")
                },
                prompt = { sid, text ->
                    prompts += sid to text
                    HeadlessChatRunner.PromptResult(status = promptStatus, responseText = if (promptStatus == "Rejected") "busy compacting" else null, timedOut = false)
                },
            ),
        )
    }

    @After
    fun tearDown() = db.close()

    private fun run(vararg argv: String): Pair<Int, JSONObject> {
        val r = cli.handle(NativeOffloadRequest(pid = 1, argv = listOf("minis-sessions-cli") + argv.toList(), env = emptyMap(), cwd = "/", sessionId = "terminal"))
        return r.exitCode to JSONObject(r.output.trim())
    }

    private fun binding(sid: String) = JSONObject(runBlocking { repo.getSession(sid) }!!.modelBinding!!)
    private fun sessionCount() = runBlocking { repo.allSessionIds() }.size

    @Test
    fun `a group name in any letter case starts a new chat bound to that group`() {
        for (spec in listOf("Light Models", "light models", "LIGHT MODELS")) {
            val (exit, out) = run("send", "summarise today", "--model", spec)
            assertEquals(out.toString(), 0, exit)
            assertTrue(out.getBoolean("ok"))
            assertEquals("send", out.getString("action"))
            val data = out.getJSONObject("data")
            val sid = data.getString("session_id")
            assertTrue(data.getBoolean("is_new_session"))
            assertEquals("Light Models", data.getString("model_name"))
            assertEquals("Running", data.getString("status"))
            assertFalse(data.getBoolean("queued"))
            assertEquals("summarise today", data.getString("prompt"))
            assertEquals("group", binding(sid).getString("type"))
            assertEquals("g-light", binding(sid).getString("groupId"))
            assertEquals(sid to "summarise today", prompts.last())
            assertEquals("cli", runBlocking { repo.getSession(sid) }!!.source)
        }
        assertEquals(3, sessionCount())
    }

    @Test
    fun `group prefix with an id or a name, and the -m alias, bind the group`() {
        for (argv in listOf(
            listOf("send", "hi", "--model", "group:g-heavy"),
            listOf("send", "hi", "--model=group:heavy"),
            listOf("send", "hi", "-m", "Heavy"),
            listOf("send", "-m", "g-heavy", "hi"),
        )) {
            val (exit, out) = run(*argv.toTypedArray())
            assertEquals("$argv: $out", 0, exit)
            val data = out.getJSONObject("data")
            assertEquals("$argv", "Heavy", data.getString("model_name"))
            assertEquals("$argv", "g-heavy", binding(data.getString("session_id")).getString("groupId"))
            assertEquals("$argv", "hi", data.getString("prompt"))
        }
    }

    @Test
    fun `an entry, by prefix, bare id or unique model id, pins that one model`() {
        for (spec in listOf("entry:inst-a/opus", "inst-a/opus", "opus")) {
            val (exit, out) = run("send", "hi", "--model", spec)
            assertEquals("$spec: $out", 0, exit)
            val data = out.getJSONObject("data")
            val b = binding(data.getString("session_id"))
            assertEquals(spec, "entry", b.getString("type"))
            assertEquals(spec, "inst-a/opus", b.getString("entryId"))
            assertEquals(spec, "opus", data.getString("model_name"))
            assertNull(spec, created.last()!!.groupId)
        }
    }

    @Test
    fun `a model that matches nothing is model_not_found and starts no chat`() {
        for (spec in listOf("No Such Group", "group:nope", "entry:inst-a/gone", "Light")) {
            val (exit, out) = run("send", "hi", "--model", spec)
            assertEquals(spec, 1, exit)
            assertFalse(spec, out.getBoolean("ok"))
            assertEquals(spec, "model_not_found", out.getString("error"))
            assertTrue(spec, out.getString("message").isNotBlank())
            assertEquals(spec, "send", out.getString("action"))
        }
        assertEquals("no chat was created", 0, sessionCount())
        assertTrue("nothing was sent", prompts.isEmpty() && created.isEmpty())
    }

    @Test
    fun `without --model the new chat takes the default, and --session follows up an existing chat`() {
        val (exit, out) = run("send", "first")
        assertEquals(out.toString(), 0, exit)
        val sid = out.getJSONObject("data").getString("session_id")
        assertNull("the default: nothing was resolved", created.single())
        assertEquals("Default Group", out.getJSONObject("data").getString("model_name"))

        promptStatus = "Queued"
        val (exit2, out2) = run("send", "second", "--session", sid)
        assertEquals(out2.toString(), 0, exit2)
        val data = out2.getJSONObject("data")
        assertEquals(sid, data.getString("session_id"))
        assertFalse(data.getBoolean("is_new_session"))
        assertEquals("Queued", data.getString("status"))
        assertTrue(data.getBoolean("queued"))
        assertEquals("no second chat", 1, sessionCount())
        assertEquals(listOf(sid to "first", sid to "second"), prompts)
    }

    @Test
    fun `bad arguments, an unknown session and a refused prompt are errors`() {
        fun code(vararg argv: String) = run(*argv).let { (exit, out) -> Triple(exit, out.getBoolean("ok"), out.getString("error")) }
        assertEquals(Triple(2, false, "invalid_arguments"), code("send"))
        assertEquals(Triple(2, false, "invalid_arguments"), code("send", "   "))
        assertEquals(Triple(2, false, "invalid_arguments"), code("send", "hi", "--model"))
        assertEquals(Triple(1, false, "session_not_found"), code("send", "hi", "--session", "nope"))
        assertTrue(prompts.isEmpty() && sessionCount() == 0)

        val sid = run("send", "first").second.getJSONObject("data").getString("session_id")
        // A follow-up keeps its chat's model: --model is refused, nothing is sent.
        assertEquals(Triple(2, false, "invalid_arguments"), code("send", "hi", "--session", sid, "--model", "Heavy"))
        assertEquals(1, prompts.size)

        promptStatus = "Rejected"
        val (exit, out) = run("send", "again", "--session", sid)
        assertEquals(1, exit)
        assertEquals("send_rejected", out.getString("error"))
        assertEquals("busy compacting", out.getString("message"))
        assertEquals(sid, out.getJSONObject("data").getString("session_id"))
    }

    @Test
    fun `a build with no send port says so, and the option table knows the new options`() {
        val bare = SessionsOffloadHandler(repo, isRunning = { false }, hasLiveJob = { false })
        val r = bare.handle(NativeOffloadRequest(pid = 1, argv = listOf("minis-sessions-cli", "send", "hi"), env = emptyMap(), cwd = "/", sessionId = "terminal"))
        assertEquals("unavailable", JSONObject(r.output.trim()).getString("error"))
        val known = OffloadKnownOptions.TABLE.getValue("minis-sessions-cli").values
        assertTrue(known.containsAll(listOf("model", "m", "session", "prompt")))
    }

    /** The app's port is wired in, and its new chat is bound the way the handler resolved it. */
    @Test
    fun `the app registers the command with its send port`() {
        val app = ProductionSources.read("MinisApp.kt")
        assertTrue(app.contains("sendPort = com.openminis.app.sandbox.offload.SessionsSendPort.forApp(this)"))
        val port = ProductionSources.read("sandbox/offload/SessionsSend.kt")
        assertTrue(port.contains("ScheduledModelSource.groupRefs(cfg.modelGroups)"))
        assertTrue(port.contains("updateSessionBinding(session.id, binding, seed)"))
        assertTrue(port.contains("wait = false"))
    }
}
