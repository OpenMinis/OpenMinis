package com.openminis.app.sandbox.offload

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.sandbox.NativeOffloadRequest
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
 * [T-sessions-cli-update] `minis-sessions-cli update / groups` and the new
 * `list` / `status` fields, end to end through the real handler on an
 * in-memory Room DB. The cases are the cross-platform list from the task
 * (each field alone and combined, a missing group is created, "" leaves the
 * group, a bad icon, missing arguments, a child session, an unknown id,
 * `list --group`, `groups`, --compact / -q).
 */
@RunWith(RobolectricTestRunner::class)
class SessionsCliUpdateTest {

    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository
    private lateinit var cli: SessionsOffloadHandler
    private var regenWorks = true
    private var regenCalls = 0
    private var modelCalls = 0
    private var modelAnswer: () -> String? = { "bug" }

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(org.robolectric.RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
        cli = SessionsOffloadHandler(
            repo, isRunning = { false }, hasLiveJob = { false },
            titleRegenerator = { id ->
                regenCalls++
                if (regenWorks) repo.updateSessionTitleAndCategory(id, "Auto title", "chat")
                regenWorks
            },
            // [FEAT-261113-06] --icon-auto: the real gate and write, a canned model answer.
            iconReclassifier = { id ->
                com.openminis.app.ui.sessions.SessionIconReclassifier(repo) {
                    modelCalls++
                    modelAnswer()
                }.run(id)
            },
        )
    }

    @After
    fun tearDown() = db.close()

    private fun run(vararg argv: String): Pair<Int, String> = runIn(null, *argv)

    /** Run as the agent shell of chat [sid] does (MINIS_CHAT_SESSION_ID); null = no chat (terminal). */
    private fun runIn(sid: String?, vararg argv: String): Pair<Int, String> {
        val r = cli.handle(NativeOffloadRequest(pid = 1, argv = listOf("minis-sessions-cli") + argv, env = emptyMap(), cwd = "/", sessionId = sid))
        return r.exitCode to r.output
    }

    /** The error code of a list / status / messages failure: {ok:false, data:{error, message}}. */
    private fun readErr(out: String) = json(out).also { assertFalse(it.getBoolean("ok")) }.getJSONObject("data")

    /** The JSON envelope at the start of the output (help text may follow on errors). */
    private fun json(out: String): JSONObject {
        var depth = 0
        for ((i, c) in out.withIndex()) {
            if (c == '{') depth++
            if (c == '}' && --depth == 0) return JSONObject(out.substring(0, i + 1))
        }
        error("no JSON in: $out")
    }

    private fun session(title: String? = "Old title", parent: String? = null) =
        runBlocking { repo.createSession(modelId = "m", title = title, parentSessionId = parent).id }

    private fun data(out: String) = json(out).getJSONObject("data")

    /** iOS's error envelope: {ok:false, tool, action, error:{code, message}}. */
    private fun errCode(out: String) = json(out).also { assertFalse(it.getBoolean("ok")) }.getJSONObject("error").getString("code")

    private fun changed(d: JSONObject) = d.getJSONArray("changed").let { a -> List(a.length()) { a.getString(it) } }

    @Test
    fun `1 title alone`() {
        val id = session()
        val (code, out) = run("update", "--id", id, "--title", "新标题")
        assertEquals(0, code)
        val d = data(out)
        assertEquals("新标题", d.getString("title"))
        assertEquals(listOf("title"), changed(d))
        assertEquals("", d.getString("group"))
        assertEquals("", d.getString("icon"))
        assertEquals("新标题", runBlocking { repo.getSession(id) }!!.title)
    }

    @Test
    fun `2 icon alone, then back to the default`() {
        val id = session()
        assertEquals("code", data(run("update", "--id", id, "--icon", "code").second).getString("icon"))
        assertEquals("code", runBlocking { repo.getSession(id) }!!.category)
        assertEquals("Old title", runBlocking { repo.getSession(id) }!!.title)
        val d = data(run("update", "--id", id, "--icon", "").second)
        assertEquals("", d.getString("icon"))
        assertEquals("icon", d.getJSONArray("changed").getString(0))
        assertNull(runBlocking { repo.getSession(id) }!!.category)
    }

    @Test
    fun `3 a missing group is created, 4 an existing one is reused by exact name`() {
        val id = session()
        val d = data(run("update", "--id", id, "--group", "项目A").second)
        assertEquals("项目A", d.getString("group"))
        assertEquals(listOf("group"), changed(d))
        val folders = runBlocking { repo.listFolders() }
        assertEquals(1, folders.size)
        val id2 = session()
        run("update", "--id", id2, "--group", "项目A")
        assertEquals(1, runBlocking { repo.listFolders() }.size)
        // Case-sensitive: a different case is a different group.
        run("update", "--id", id2, "--group", "项目a")
        assertEquals(2, runBlocking { repo.listFolders() }.size)
    }

    @Test
    fun `5 empty group leaves the group, 6 combined change`() {
        val id = session()
        run("update", "--id", id, "--group", "Work")
        val d = data(run("update", "--id", id, "--group", "").second)
        assertEquals("", d.getString("group"))
        assertNull(runBlocking { repo.getSession(id) }!!.folderId)
        // The group itself stays (leaving it is not dissolving it).
        assertEquals(1, runBlocking { repo.listFolders() }.size)

        val all = data(run("update", "--id", id, "--title", "T", "--group", "Work", "--icon", "research").second)
        assertEquals("T", all.getString("title"))
        assertEquals("Work", all.getString("group"))
        assertEquals("research", all.getString("icon"))
        // Fixed order, as iOS: title, group, icon.
        assertEquals(listOf("title", "group", "icon"), changed(all))
    }

    @Test
    fun `7 an unchanged value is not reported as changed`() {
        val id = session(title = "Same")
        val d = data(run("update", "--id", id, "--title", "Same").second)
        assertEquals(0, d.getJSONArray("changed").length())
    }

    @Test
    fun `8 bad icon - invalid_icon with the valid names, nothing written`() {
        val id = session()
        for (bad in listOf("rocket", "🚀", "terminal.fill")) {
            val (code, out) = run("update", "--id", id, "--title", "New", "--icon", bad)
            assertEquals(bad, 2, code)
            assertEquals(bad, "invalid_icon", errCode(out))
            assertTrue(json(out).getJSONObject("error").getString("message").contains("productivity"))
            assertEquals(21, json(out).getJSONObject("error").getJSONArray("valid_icons").length())
        }
        // Argument errors come before the lookup (shared case 22).
        assertEquals("invalid_icon", errCode(run("update", "--id", "no-such-id", "--icon", "rocket").second))
        assertEquals("Old title", runBlocking { repo.getSession(id) }!!.title)
    }

    @Test
    fun `9 missing arguments - invalid_arguments`() {
        val id = session()
        for (argv in listOf(
            arrayOf("update", "--title", "x"),          // no --id
            arrayOf("update", "--id", id),              // no field
            arrayOf("update", "--id", id, "--title", ""), // empty title
            arrayOf("update", "--id", id, "--title", "   "), // blank title
            arrayOf("update", "--id", id, "--title"),   // value missing
            arrayOf("update", "--id", id, "--title", "x", "--title-auto"), // both
        )) {
            val (code, out) = run(*argv)
            assertEquals(argv.joinToString(" "), 2, code)
            assertEquals(argv.joinToString(" "), "invalid_arguments", errCode(out))
        }
        assertEquals("Old title", runBlocking { repo.getSession(id) }!!.title)
    }

    @Test
    fun `10 child session - not_allowed, 11 unknown id - session_not_found`() {
        val parent = session()
        val child = session(parent = parent)
        val (c1, o1) = run("update", "--id", child, "--title", "x")
        assertEquals(1, c1)
        assertEquals("not_allowed", errCode(o1))
        assertEquals("Old title", runBlocking { repo.getSession(child) }!!.title)
        val (c2, o2) = run("update", "--id", "no-such-id", "--title", "x")
        assertEquals(1, c2)
        assertEquals("session_not_found", errCode(o2))
    }

    @Test
    fun `12 list carries title group icon and filters by group`() {
        val a = session(title = "A")
        val b = session(title = null)
        run("update", "--id", a, "--group", "Work", "--icon", "code")
        val all = data(run("list").second).getJSONArray("sessions")
        val byId = List(all.length()) { all.getJSONObject(it) }.associateBy { it.getString("session_id") }
        assertEquals("Work", byId[a]!!.getString("group"))
        assertEquals("code", byId[a]!!.getString("icon"))
        assertEquals("", byId[b]!!.getString("group"))
        assertEquals("", byId[b]!!.getString("icon"))
        assertEquals("", byId[b]!!.getString("title"))

        val work = data(run("list", "--group", "Work").second)
        assertEquals(1, work.getInt("count"))
        assertEquals(a, work.getJSONArray("sessions").getJSONObject(0).getString("session_id"))
        val ungrouped = data(run("list", "--group", "").second)
        assertEquals(listOf(b), List(ungrouped.getInt("count")) { ungrouped.getJSONArray("sessions").getJSONObject(it).getString("session_id") })
        assertEquals(0, data(run("list", "--group", "Nope").second).getInt("count"))
    }

    @Test
    fun `13 groups lists every group with its session count`() {
        val a = session()
        val b = session()
        run("update", "--id", a, "--group", "Work")
        run("update", "--id", b, "--group", "Work")
        run("update", "--id", b, "--group", "Home")
        val g = data(run("groups").second)
        assertEquals(2, g.getInt("count"))
        val counts = List(g.getInt("count")) { g.getJSONArray("groups").getJSONObject(it) }
            .associate { it.getString("name") to it.getInt("session_count") }
        assertEquals(mapOf("Work" to 1, "Home" to 1), counts)
    }

    @Test
    fun `14 status carries group and icon`() {
        val id = session()
        run("update", "--id", id, "--group", "Work", "--icon", "math")
        val d = data(run("status", "--id", id).second)
        assertEquals("Work", d.getString("group"))
        assertEquals("math", d.getString("icon"))
    }

    @Test
    fun `15 compact and quiet shape the update output like every other command`() {
        val id = session()
        val compact = run("update", "--id", id, "--title", "C", "--compact").second.trim()
        assertFalse(compact.contains("\n"))
        assertTrue(JSONObject(compact).getBoolean("ok"))
        val quiet = JSONObject(run("update", "--id", id, "--title", "Q", "-q").second.trim())
        assertEquals("Q", quiet.getString("title"))
        assertFalse(quiet.has("ok"))
    }

    @Test
    fun `icon names are the session list's categories`() {
        // [FEAT-261113-06] One catalog behind the CLI list and the edit sheet's tiles.
        assertEquals(com.openminis.app.data.SessionCategoryCatalog.keys, SessionsUpdateRules.ICON_NAMES)
        val ui = java.io.File("src/main/java/com/openminis/app/ui/sessions/SessionListScreen.kt").readText()
        assertTrue(ui.contains("SessionCategoryCatalog.entries"))
    }

    @Test
    fun `16 title-auto runs Regenerate Title first, its failure writes nothing`() {
        val id = session(title = null)
        val d = data(run("update", "--id", id, "--title-auto", "--group", "Work").second)
        assertEquals("Auto title", d.getString("title"))
        assertEquals("chat", d.getString("icon"))
        assertEquals(listOf("title", "group", "icon"), changed(d))
        assertEquals(1, regenCalls)

        regenWorks = false
        val other = session(title = null)
        val (code, out) = run("update", "--id", other, "--title-auto", "--group", "Home", "--icon", "math")
        assertEquals(1, code)
        assertEquals("title_auto_failed", errCode(out))
        val s = runBlocking { repo.getSession(other) }!!
        assertNull(s.folderId)
        assertNull(s.category)
    }

    @Test
    fun `17 group names are trimmed and duplicate names pick the most recently active group`() {
        val id = session()
        val d = data(run("update", "--id", id, "--group", "  Work  ").second)
        assertEquals("Work", d.getString("group"))
        assertEquals("", data(run("update", "--id", id, "--group", "   ").second).getString("group"))

        val rules = SessionsUpdateRules
        val refs = listOf(
            SessionsUpdateRules.FolderRef("old-empty", "W", createdAt = 1),
            SessionsUpdateRules.FolderRef("busy", "W", createdAt = 5),
            SessionsUpdateRules.FolderRef("quiet", "W", createdAt = 2),
            SessionsUpdateRules.FolderRef("other", "X", createdAt = 0),
        )
        assertEquals("busy", rules.pickFolder("W", refs, mapOf("busy" to 100L, "quiet" to 50L)))
        assertEquals("quiet", rules.pickFolder("W", refs, mapOf("quiet" to 50L)))
        assertEquals("old-empty", rules.pickFolder("W", refs, emptyMap()))
        assertEquals("other", rules.pickFolder("X", refs, emptyMap()))
        assertNull(rules.pickFolder("w", refs, emptyMap()))
    }

    @Test
    fun `18 a no-op update writes nothing and keeps the list order`() {
        val id = session(title = "Same")
        val before = runBlocking { repo.getSession(id) }!!.updatedAt
        Thread.sleep(5)
        assertEquals(0, data(run("update", "--id", id, "--title", "Same", "--icon", "").second).getJSONArray("changed").length())
        assertEquals(before, runBlocking { repo.getSession(id) }!!.updatedAt)
    }

    @Test
    fun `19 quiet prints just the error object on failure`() {
        val out = run("update", "--id", "nope", "--title", "x", "-q", "--compact").second.trim()
        val e = JSONObject(out)
        assertEquals("session_not_found", e.getString("code"))
        assertTrue(e.has("message"))
    }

    @Test
    fun `20 icon keys are trimmed and case-insensitive (shared case 29)`() {
        val id = session()
        val d = data(run("update", "--id", id, "--icon", " Code ").second)
        assertEquals("code", d.getString("icon"))
        assertEquals("code", runBlocking { repo.getSession(id) }!!.category)
        assertEquals("", data(run("update", "--id", id, "--icon", "  ").second).getString("icon"))
    }

    @Test
    fun `21 groups - home list order, empty groups last, child sessions not counted, timestamp`() {
        val a = session()
        val b = session()
        run("update", "--id", a, "--group", "Older")
        run("update", "--id", b, "--group", "Newer")
        runBlocking {
            repo.createFolder("Empty")
            repo.createSession(modelId = "m", title = "child", parentSessionId = a).let { repo.setFolderForSessions(repo.listFolders().first { it.name == "Older" }.id, listOf(it.id)) }
            db.chatDao().updateSessionTitle(b, "touch", System.currentTimeMillis() + 10_000)
        }
        val out = run("groups").second
        val g = data(out).getJSONArray("groups")
        assertEquals(listOf("Newer", "Older", "Empty"), List(g.length()) { g.getJSONObject(it).getString("name") })
        assertEquals(1, g.getJSONObject(1).getInt("session_count"))
        assertEquals(0, g.getJSONObject(2).getInt("session_count"))
        assertTrue(json(out).getString("timestamp").matches(Regex("""\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d([+-]\d\d:\d\d|Z)""")))
    }

    @Test
    fun `22 an option is not a value (shared case 20)`() {
        val id = session()
        val (code, out) = run("update", "--id", id, "--title", "--group", "GA")
        assertEquals(2, code)
        assertEquals("invalid_arguments", errCode(out))
        assertTrue(runBlocking { repo.listFolders() }.isEmpty())
    }

    @Test
    fun `23 unknown command names update and groups (shared case 28)`() {
        val (code, out) = run("frobnicate")
        assertEquals(2, code)
        assertTrue(out.contains("update") && out.contains("groups"))
    }

    // [PAR-261111-04] shared spec sessions-update.md §5 (default session), cases D1-D12.

    @Test
    fun `D1 update without --id renames the calling chat only`() {
        val a = session(title = "A")
        val b = session(title = "B")
        val (code, out) = runIn(a, "update", "--title", "A x")
        assertEquals(0, code)
        val d = data(out)
        assertEquals(a, d.getString("id"))
        assertEquals("current_session", d.getString("id_source"))
        assertEquals("A x", runBlocking { repo.getSession(a) }!!.title)
        assertEquals("B", runBlocking { repo.getSession(b) }!!.title)
    }

    @Test
    fun `D2 status and D3 messages default to the calling chat, D4 an explicit id wins`() {
        val a = session(title = "A")
        val b = session(title = "B")
        val st = data(runIn(a, "status").second)
        assertEquals(a, st.getString("session_id"))
        assertEquals("current_session", st.getString("id_source"))
        val msgs = data(runIn(a, "messages", "--limit", "2").second)
        assertEquals(a, msgs.getString("session_id"))
        assertEquals("current_session", msgs.getString("id_source"))
        val other = data(runIn(a, "status", "--id", b).second)
        assertEquals(b, other.getString("session_id"))
        assertEquals("explicit", other.getString("id_source"))
        assertEquals("explicit", data(runIn(a, "status", b).second).getString("id_source"))
        assertEquals("explicit", data(run("update", "--id", b, "--title", "B2").second).getString("id_source"))
    }

    @Test
    fun `D7 D8 D9 no calling chat - the old error code, exit 2, No current session`() {
        val id = session()
        for (sid in listOf(null, "", "not-a-chat")) {
            val (code, out) = runIn(sid, "update", "--title", "x")
            assertEquals(2, code)
            assertEquals("invalid_arguments", errCode(out))
            assertTrue(out, json(out).getJSONObject("error").getString("message").startsWith("No current session"))
            for (sub in listOf("status", "messages")) {
                val (c2, o2) = runIn(sid, sub)
                assertEquals("$sub from $sid", 2, c2)
                assertEquals("INVALID_ARGS", readErr(o2).getString("error"))
                assertTrue(o2, readErr(o2).getString("message").startsWith("No current session"))
            }
        }
        assertEquals("Old title", runBlocking { repo.getSession(id) }!!.title)
    }

    @Test
    fun `D12 an id option without a value is the old error, never a default`() {
        val a = session(title = "A")
        for (argv in listOf(arrayOf("update", "--id", "--title", "x"), arrayOf("update", "--id", "", "--title", "x"))) {
            val (code, out) = runIn(a, *argv)
            assertEquals(argv.joinToString(" "), 2, code)
            assertEquals("invalid_arguments", errCode(out))
            assertFalse(out, json(out).getJSONObject("error").getString("message").startsWith("No current session"))
        }
        for (sub in listOf("status", "messages")) {
            val (code, out) = runIn(a, sub, "--id", "")
            assertEquals(2, code)
            assertFalse(out, readErr(out).getString("message").startsWith("No current session"))
        }
        assertEquals("A", runBlocking { repo.getSession(a) }!!.title)
    }

    @Test
    fun `a sub agent chat defaulting to itself gets not_allowed`() {
        val parent = session(title = "P")
        val child = session(title = "C", parent = parent)
        val (code, out) = runIn(child, "update", "--title", "x")
        assertEquals("not_allowed", errCode(out))
        assertEquals(1, code)
        assertEquals("C", runBlocking { repo.getSession(child) }!!.title)
    }

    // ── [FEAT-261113-06] --icon-auto ────────────────────────────────────

    @Test
    fun `I1 icon-auto changes the icon alone - the title and the group stay`() {
        val id = session(title = "Keep")
        val (code, out) = run("update", "--id", id, "--icon-auto")
        assertEquals(0, code)
        val d = data(out)
        assertEquals("changed", d.getString("icon_auto"))
        assertEquals("bug", d.getString("icon"))
        assertEquals("Keep", d.getString("title"))
        assertEquals(listOf("icon"), changed(d))
        assertEquals(0, regenCalls)
        val s = runBlocking { repo.getSession(id) }!!
        assertEquals("auto", s.categorySource)
        // The same answer again: nothing changes.
        val again = data(run("update", "--id", id, "--icon-auto").second)
        assertEquals("unchanged", again.getString("icon_auto"))
        assertEquals(emptyList<String>(), changed(again))
    }

    @Test
    fun `I2 an icon the user picked is kept - kept_manual, no model call, exit 0`() {
        val id = session(title = "Keep")
        run("update", "--id", id, "--icon", "review")
        assertEquals("manual", runBlocking { repo.getSession(id) }!!.categorySource)
        val (code, out) = run("update", "--id", id, "--icon-auto")
        assertEquals(0, code)
        val d = data(out)
        assertEquals("kept_manual", d.getString("icon_auto"))
        assertEquals("review", d.getString("icon"))
        assertEquals("Keep", d.getString("title"))
        assertEquals(emptyList<String>(), changed(d))
        assertEquals(0, modelCalls)
        // Back to the default icon hands the session back to automatic.
        run("update", "--id", id, "--icon", "")
        assertNull(runBlocking { repo.getSession(id) }!!.categorySource)
        assertEquals("changed", data(run("update", "--id", id, "--icon-auto").second).getString("icon_auto"))
        assertEquals(1, modelCalls)
    }

    @Test
    fun `I3 a title change alone does not make the icon manual`() {
        val id = session()
        run("update", "--id", id, "--icon-auto")
        run("update", "--id", id, "--title", "Renamed")
        assertEquals("auto", runBlocking { repo.getSession(id) }!!.categorySource)
        // Title and the same icon in one call: still not a choice of icon.
        run("update", "--id", id, "--title", "Again", "--icon", "bug")
        assertEquals("auto", runBlocking { repo.getSession(id) }!!.categorySource)
    }

    @Test
    fun `I4 icon with icon-auto is refused, and icon-auto alone is enough`() {
        val id = session()
        val (code, out) = run("update", "--id", id, "--icon", "code", "--icon-auto")
        assertEquals(2, code)
        assertEquals("invalid_arguments", errCode(out))
        assertEquals("--icon and --icon-auto cannot be used together.", json(out).getJSONObject("error").getString("message"))
        assertNull(runBlocking { repo.getSession(id) }!!.category)
        assertEquals(0, modelCalls)
        val none = json(run("update", "--id", id).second).getJSONObject("error").getString("message")
        assertEquals("update needs at least one of --title, --title-auto, --group, --icon, --icon-auto.", none)
    }

    @Test
    fun `I5 no usable answer is no_answer, a failing model is icon_auto_failed`() {
        val id = session()
        modelAnswer = { "coding" }
        val d = data(run("update", "--id", id, "--icon-auto").second)
        assertEquals("no_answer", d.getString("icon_auto"))
        assertEquals("", d.getString("icon"))
        modelAnswer = { error("provider down") }
        val (code, out) = run("update", "--id", id, "--icon-auto", "--group", "Work")
        assertEquals(1, code)
        assertEquals("icon_auto_failed", errCode(out))
        assertTrue(json(out).getJSONObject("error").getString("message").contains("provider down"))
    }

    @Test
    fun `I6 icon-auto runs after the group move, and the help names it`() {
        val id = session()
        var groupSeen: String? = null
        modelAnswer = {
            groupSeen = runBlocking { repo.getSession(id)?.folderId?.let { repo.getFolder(it)?.name } }
            "devops"
        }
        val d = data(run("update", "--id", id, "--group", "Servers", "--icon-auto").second)
        assertEquals("Servers", groupSeen)
        assertEquals(listOf("group", "icon"), changed(d))
        val help = run("--help").second
        assertTrue(help.contains("--icon-auto"))
        assertTrue(help.contains("kept_manual"))
        assertTrue(help.contains("icon_auto_failed"))
    }

    @Test
    fun `I7 a sub agent session is not re-classified through the CLI`() {
        val parent = session()
        val child = session(parent = parent)
        val (code, out) = run("update", "--id", child, "--icon-auto")
        assertEquals(1, code)
        assertEquals("not_allowed", errCode(out))
        assertEquals(0, modelCalls)
        assertEquals("agent", runBlocking { repo.getSession(child) }!!.category)
    }
}
