package com.openminis.app.sandbox.offload

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.ChatRepository
import com.openminis.app.sandbox.NativeOffloadRequest
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File
import java.nio.file.Files
import java.security.MessageDigest

/**
 * [FEAT-261124-05] `minis-sessions-cli files`, end to end through the real
 * handler: an in-memory Room DB for the sessions, a temporary directory laid
 * out as the app's files dir (`minis-sessions/<id>/<root>`, `minis-global/`),
 * and real files, folders and symbolic links. The cases follow the iOS suite
 * (SessionsCliFilesTests.swift, FEAT-261124-01).
 *
 * Every output produced here goes through [run], which checks that it never
 * contains the host location of the files.
 */
@RunWith(RobolectricTestRunner::class)
class SessionsCliFilesTest {

    @get:Rule val tmp = TemporaryFolder()

    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository
    private lateinit var cli: SessionsOffloadHandler
    private lateinit var filesDir: File
    private lateinit var mountHost: File
    private lateinit var target: String
    private lateinit var caller: String
    private val outputs = ArrayList<String>()

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(org.robolectric.RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
        filesDir = tmp.newFolder("files")
        mountHost = tmp.newFolder("external", "Documents")
        cli = SessionsOffloadHandler(
            repo, isRunning = { false }, hasLiveJob = { false },
            filesDir = filesDir,
            writableMounts = { listOf("/var/minis/mounts/docs" to mountHost.path) },
            mountedSessionFor = { it },
        )
        target = runBlocking { repo.createSession(modelId = "m", title = "Target").id }
        caller = runBlocking { repo.createSession(modelId = "m", title = "Caller").id }
        // The target session's tree.
        write(target, "workspace/notes.md", "# Notes\nline two\n")
        write(target, "workspace/src/app.py", "print('hi')\n")
        write(target, "workspace/src/util/helper.py", "def f():\n    return 1\n")
        write(target, "workspace/report final.txt", "spaces in the name\n")
        write(target, "workspace/long.txt", "0123456789".repeat(12_000)) // 120000 characters
        write(target, "workspace/unicode.txt", "héllo 😀 wörld 你好")
        File(sessionDir(target), "workspace/empty").mkdirs()
        File(sessionDir(target), "attachments/uploads").mkdirs()
        File(sessionDir(target), "attachments/uploads/photo.png")
            .writeBytes(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1))
        File(sessionDir(target), "workspace/data.bin").writeBytes(byteArrayOf(1, 2, 0, 3, 4))
        File(sessionDir(target), "workspace/latin1.txt").writeBytes(byteArrayOf(0x66, 0xC3.toByte(), 0x28, 0x41))
        write(target, "offloads/tool_output.txt", "offloaded\n")
        // Things a link must not reach.
        File(filesDir, "secret.txt").writeText("app private\n")
        write(caller, "workspace/mine.txt", "caller's own\n")
        for (sub in listOf("workspace", "attachments", "offloads", "browser")) File(sessionDir(caller), sub).mkdirs()
        for (sub in listOf("memory", "skills", "shared", "mcp-servers", "docs")) File(filesDir, "minis-global/$sub").mkdirs()
        // Links inside the target session.
        link(target, "workspace/link_in.md", File(sessionDir(target), "workspace/notes.md"))
        link(target, "workspace/link_dir", File(sessionDir(target), "workspace/src"))
        link(target, "workspace/link_out", File(filesDir, "secret.txt"))
        link(target, "workspace/link_out_dir", filesDir)
        link(target, "workspace/link_sibling", File(sessionDir(target), "offloads/tool_output.txt"))
        link(target, "workspace/link_other_session", File(sessionDir(caller), "workspace/mine.txt"))
        link(target, "workspace/link_broken", File(sessionDir(target), "workspace/gone.txt"))
        link(target, "workspace/src/link_inside_tree", File(filesDir, "secret.txt"))
    }

    @After
    fun tearDown() {
        db.close()
        // No output of any test carries where the files really are.
        val hostMarkers = listOf(filesDir.path, filesDir.canonicalPath, tmp.root.path, tmp.root.canonicalPath, "minis-sessions/", "minis-global")
        for (out in outputs) for (m in hostMarkers) assertFalse("host path '$m' leaked in: $out", out.contains(m))
    }

    // ── helpers ───────────────────────────────────────────────────────────

    private fun sessionDir(sid: String) = File(filesDir, "minis-sessions/$sid")

    private fun write(sid: String, logical: String, text: String) =
        File(sessionDir(sid), logical).apply { parentFile!!.mkdirs(); writeText(text) }

    private fun link(sid: String, logical: String, to: File) {
        val l = File(sessionDir(sid), logical)
        l.parentFile!!.mkdirs()
        Files.createSymbolicLink(l.toPath(), to.toPath())
    }

    private class Res(val exit: Int, val out: String, val json: JSONObject) {
        val ok get() = json.getBoolean("ok")
        val data: JSONObject get() = json.getJSONObject("data")
        val error: JSONObject get() = json.getJSONObject("error")
        val code: String get() = error.getString("code")
        val hint: String get() = error.getString("hint")
        val message: String get() = error.getString("message")
        fun next(): List<String> = data.getJSONArray("next").strings()
    }

    private fun run(vararg argv: String, cwd: String = "/var/minis/workspace", sid: String? = caller): Res {
        val r = cli.handle(NativeOffloadRequest(pid = 1, argv = listOf("minis-sessions-cli", "files") + argv, env = emptyMap(), cwd = cwd, sessionId = sid))
        outputs += r.output
        // Paths and commands are printed with plain slashes, ready to copy.
        assertFalse(r.output, r.output.contains("\\/"))
        return Res(r.exitCode, r.output, JSONObject(r.output))
    }

    private fun files(vararg argv: String, cwd: String = "/var/minis/workspace", sid: String? = caller) =
        run("--id", target, *argv, cwd = cwd, sid = sid)

    /** An error: its code, a non-empty hint, code == error_code, the usage exit code. */
    private fun fails(r: Res, code: String, exit: Int = 1): Res {
        assertFalse(r.out, r.ok)
        assertEquals(r.out, code, r.code)
        assertEquals(code, r.error.getString("error_code"))
        assertTrue("empty hint: ${r.out}", r.hint.isNotBlank())
        assertTrue("empty message: ${r.out}", r.message.isNotBlank())
        assertEquals(r.out, exit, r.exit)
        assertEquals("minis-sessions-cli", r.json.getString("tool"))
        assertEquals("files", r.json.getString("action"))
        return r
    }

    private fun succeeds(r: Res): Res {
        assertTrue(r.out, r.ok)
        assertEquals(r.out, 0, r.exit)
        assertTrue("no data.next: ${r.out}", r.data.getJSONArray("next").length() > 0)
        assertEquals("files", r.json.getString("action"))
        assertTrue(r.json.has("timestamp"))
        return r
    }

    private fun entries(r: Res): Map<String, JSONObject> =
        r.data.getJSONArray("entries").let { a -> (0 until a.length()).associate { a.getJSONObject(it).let { e -> e.getString("path") to e } } }

    private fun callerFile(guest: String) = File(sessionDir(caller), guest.removePrefix("/var/minis/"))

    /** path -> kind + content hash + mtime of everything under the target session, links not followed. */
    private fun snapshot(): Map<String, String> {
        val out = sortedMapOf<String, String>()
        fun walk(dir: File) {
            for (f in dir.listFiles().orEmpty()) {
                val rel = f.path.removePrefix(sessionDir(target).path)
                val p = f.toPath()
                out[rel] = when {
                    Files.isSymbolicLink(p) -> "link:" + Files.readSymbolicLink(p)
                    f.isDirectory -> "dir"
                    else -> "file:" + MessageDigest.getInstance("SHA-256").digest(f.readBytes()).joinToString("") { "%02x".format(it) } + ":" + f.lastModified()
                }
                if (f.isDirectory && !Files.isSymbolicLink(p)) walk(f)
            }
        }
        walk(sessionDir(target))
        return out
    }

    // ── arguments ─────────────────────────────────────────────────────────

    @Test fun `no id, no action, unknown action, missing path, extra argument`() {
        fails(run("ls"), "MISSING_ARGUMENT", 2).let { assertTrue(it.hint.contains("minis-sessions-cli list")) }
        fails(run("--id", "", "ls"), "MISSING_ARGUMENT", 2)
        fails(files(), "MISSING_ARGUMENT", 2).let {
            assertTrue(it.message.contains(target))
            assertTrue(it.hint.contains("minis-sessions-cli files --id $target ls"))
            assertEquals(listOf("ls", "cat", "cp", "stat"), it.error.getJSONArray("actions").strings())
        }
        fails(files("rm", "workspace/notes.md"), "UNKNOWN_ACTION", 2).let {
            assertTrue(it.message.contains("'rm'"))
            assertTrue(it.hint.contains("--id $target ls workspace"))
        }
        for (action in listOf("cat", "cp", "stat")) {
            fails(files(action), "MISSING_ARGUMENT", 2).let { assertTrue(it.message.contains("files $action needs a path")) }
        }
        fails(files("cat", "workspace/report", "final.txt"), "MISSING_ARGUMENT", 2).let {
            assertTrue(it.message.contains("'final.txt'"))
            assertTrue(it.hint.contains("cat 'workspace/report final.txt'"))
        }
        fails(files("cat", "workspace/notes.md", "--limit", "many"), "MISSING_ARGUMENT", 2).let {
            assertTrue(it.message.contains("'many'"))
            assertTrue(it.hint.contains("cat workspace/notes.md --limit 50000"))
        }
    }

    @Test fun `an option before the subcommand, key=value and output flags`() {
        val r = cli.handle(NativeOffloadRequest(1, listOf("minis-sessions-cli", "--compact", "--id=$target", "files", "ls", "workspace/src"), emptyMap(), "/", caller))
        outputs += r.output
        assertEquals(0, r.exitCode)
        assertEquals(1, r.output.trim().lines().size)
        assertEquals("workspace/src", JSONObject(r.output).getJSONObject("data").getString("path"))
        val q = cli.handle(NativeOffloadRequest(1, listOf("minis-sessions-cli", "files", "--id", target, "stat", "nope/x", "-q"), emptyMap(), "/", caller))
        outputs += q.output
        assertEquals("ROOT_NOT_ALLOWED", JSONObject(q.output).getString("error_code"))
        // `files` is a session id or a keyword elsewhere, not the subcommand.
        assertFalse(SessionsOffloadHandler.filesSubcommand(listOf("messages", "--id", "files")))
        assertFalse(SessionsOffloadHandler.filesSubcommand(listOf("--id", "files", "status")))
        assertTrue(SessionsOffloadHandler.filesSubcommand(listOf("-q", "--id", "x", "files", "ls")))
        // A path after --recursive stays the path; a lone "-" is a name.
        val p = SessionsOffloadHandler.parseFilesArgs(listOf("files", "--id", "s", "ls", "--recursive", "workspace/a"))
        assertEquals("workspace/a", p.path); assertTrue(p.recursive)
        assertEquals("-", SessionsOffloadHandler.parseFilesArgs(listOf("files", "--id", "s", "cp", "workspace/a", "-")).dest)
        assertEquals("-5", SessionsOffloadHandler.parseFilesArgs(listOf("files", "--id", "s", "cat", "workspace/a", "--offset", "-5")).offsetRaw)
        assertEquals(null, OffloadKnownOptions.rejection("minis-sessions-cli", listOf("files", "--id", "s", "cp", "workspace/a", "--recursive", "--force")))
    }

    @Test fun `unknown session, with ids that start the same way`() {
        fails(run("--id", "no-such-session", "ls"), "SESSION_NOT_FOUND").let {
            assertTrue(it.message.contains("'no-such-session'"))
            assertEquals(0, it.error.getJSONArray("matching_ids").length())
            assertTrue(it.hint.contains("minis-sessions-cli list"))
        }
        val prefix = target.take(6)
        fails(run("--id", prefix, "ls"), "SESSION_NOT_FOUND").let {
            assertTrue(it.error.getJSONArray("matching_ids").strings().contains(target))
            assertTrue(it.hint.contains("minis-sessions-cli files --id ${it.error.getJSONArray("matching_ids").getString(0)} ls"))
        }
        // An id is one path component: nothing else can name a session folder.
        for (bad in listOf("..", "../$target", "$target/..", "/etc")) fails(run("--id", bad, "ls", "workspace"), "SESSION_NOT_FOUND")
        // A folder on disk with no session row is not a session.
        File(filesDir, "minis-sessions/ghost/workspace").mkdirs()
        fails(run("--id", "ghost", "ls"), "SESSION_NOT_FOUND")
    }

    // ── logical paths ─────────────────────────────────────────────────────

    @Test fun `only the four roots, with a suggestion`() {
        for (action in listOf("ls", "cat", "cp", "stat")) {
            fails(files(action, "notes.md"), "ROOT_NOT_ALLOWED", 2).let {
                assertTrue(it.message.contains("'notes.md'"))
                assertEquals("workspace/notes.md", it.error.getString("suggested_path"))
                assertTrue(it.hint.contains("--id $target $action workspace/notes.md"))
                assertEquals(listOf("workspace", "attachments", "offloads", "browser"), it.error.getJSONArray("allowed_roots").strings())
            }
        }
        for (other in listOf("memory/MEMORY.md", "skills/x", "docs/README.md", "shared/a", "mounts/docs/a", "Workspace/notes.md")) {
            fails(files("cat", other), "ROOT_NOT_ALLOWED", 2)
        }
    }

    @Test fun `dot-dot, dot, empty segments and absolute paths are refused`() {
        val escapes = listOf(
            "../$caller/workspace/mine.txt", "workspace/../../secret.txt", "workspace/..", "workspace/src/../../offloads/tool_output.txt",
            "..", ".", "./workspace/notes.md", "workspace/./notes.md", "workspace//notes.md", "workspace/src/..",
        )
        for (p in escapes) for (action in listOf("ls", "cat", "cp", "stat")) {
            fails(files(action, p), "PATH_ESCAPES_ROOT", 2).let { assertTrue(it.message.contains("'$p'")) }
        }
        fails(files("cat", "workspace/src/../notes.md"), "PATH_ESCAPES_ROOT", 2).let {
            assertEquals("workspace/notes.md", it.error.getString("suggested_path"))
            assertTrue(it.hint.contains("--id $target cat workspace/notes.md"))
        }
        fails(files("cat", "/var/minis/workspace/notes.md"), "PATH_ESCAPES_ROOT", 2).let {
            assertEquals("workspace/notes.md", it.error.getString("suggested_path"))
            assertTrue(it.hint.contains("--id $target cat workspace/notes.md"))
        }
        fails(files("stat", "/workspace/src"), "PATH_ESCAPES_ROOT", 2).let { assertEquals("workspace/src", it.error.getString("suggested_path")) }
        for (abs in listOf("/etc/passwd", "/proc/self/environ", "/data/data/com.openminis.app/files", "/")) {
            fails(files("cat", abs), "PATH_ESCAPES_ROOT", 2).let {
                assertFalse(it.error.has("suggested_path"))
                assertTrue(it.hint.contains("--id $target ls workspace"))
            }
        }
        // The host location of the target, typed by a caller who somehow knew it, is just another absolute path.
        val real = File(sessionDir(target), "workspace/notes.md").path
        val r = cli.handle(NativeOffloadRequest(1, listOf("minis-sessions-cli", "files", "--id", target, "cat", real), emptyMap(), "/", caller))
        assertEquals(2, r.exitCode)
        assertEquals("PATH_ESCAPES_ROOT", JSONObject(r.output).getJSONObject("error").getString("code"))
    }

    @Test fun `a link out of the root is refused - file, folder, sibling root, other session`() {
        for (action in listOf("ls", "cat", "cp", "stat")) {
            for (p in listOf("workspace/link_out", "workspace/link_out_dir", "workspace/link_sibling", "workspace/link_other_session", "workspace/link_out_dir/secret.txt")) {
                fails(files(action, p, "--recursive"), "PATH_ESCAPES_ROOT", 2).let {
                    assertTrue(it.message.contains("'$p'"))
                    assertTrue(it.message.contains("symbolic link"))
                    assertTrue(it.hint.contains("--id $target ls workspace"))
                }
            }
        }
        // Nothing was copied anywhere.
        assertEquals(emptyList<String>(), callerFile("/var/minis/workspace").list()!!.filter { it != "mine.txt" })
        fails(files("cat", "workspace/link_broken"), "PATH_NOT_FOUND").let { assertTrue(it.message.contains("target does not exist")) }
    }

    @Test fun `links inside the root work and are shown by logical target only`() {
        assertEquals("# Notes\nline two\n", succeeds(files("cat", "workspace/link_in.md")).data.getString("content"))
        assertTrue(succeeds(files("stat", "workspace/link_in.md")).data.getBoolean("is_symlink"))
        assertTrue(entries(succeeds(files("ls", "workspace/link_dir"))).containsKey("workspace/link_dir/app.py"))
        val e = entries(succeeds(files("ls", "workspace")))
        assertEquals("symlink", e.getValue("workspace/link_in.md").getString("type"))
        assertEquals("workspace/notes.md", e.getValue("workspace/link_in.md").getString("target"))
        assertEquals("file", e.getValue("workspace/link_in.md").getString("target_type"))
        assertEquals("workspace/src", e.getValue("workspace/link_dir").getString("target"))
        assertEquals("directory", e.getValue("workspace/link_dir").getString("target_type"))
        for (out in listOf("link_out", "link_out_dir", "link_sibling", "link_other_session")) {
            assertTrue(e.getValue("workspace/$out").getBoolean("escapes_root"))
            assertFalse(e.getValue("workspace/$out").has("target"))
        }
        assertTrue(e.getValue("workspace/link_broken").getBoolean("broken"))
    }

    // ── ls / stat ─────────────────────────────────────────────────────────

    @Test fun `ls - roots, a folder, a file, recursive, empty, missing`() {
        succeeds(files("ls")).let {
            val e = entries(it)
            assertEquals(listOf("workspace", "attachments", "offloads", "browser"), e.keys.toList())
            assertTrue(e.getValue("workspace").getBoolean("exists"))
            assertFalse(e.getValue("browser").getBoolean("exists"))
            assertEquals(listOf("workspace", "attachments", "offloads").map { r -> "minis-sessions-cli files --id $target ls $r" }, it.next())
        }
        succeeds(files("ls", "workspace")).let {
            val e = entries(it)
            assertEquals("file", e.getValue("workspace/notes.md").getString("type"))
            assertEquals(17L, e.getValue("workspace/notes.md").getLong("size"))
            assertTrue(e.getValue("workspace/notes.md").getString("modified").matches(Regex("""\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ""")))
            assertEquals("directory", e.getValue("workspace/src").getString("type"))
            assertFalse(e.containsKey("workspace/src/app.py"))
            assertFalse(it.data.getBoolean("truncated"))
            assertEquals(e.size, it.data.getInt("count"))
            assertTrue(it.next().any { n -> n.startsWith("minis-sessions-cli files --id $target cat ") })
        }
        succeeds(files("ls", "workspace/", "--recursive")).let {
            val e = entries(it)
            assertTrue(e.containsKey("workspace/src/util/helper.py"))
            // A linked folder is listed, never entered.
            assertFalse(e.keys.any { k -> k.startsWith("workspace/link_dir/") || k.startsWith("workspace/link_out_dir/") })
            assertEquals("symlink", e.getValue("workspace/src/link_inside_tree").getString("type"))
            assertTrue(it.data.getBoolean("recursive"))
        }
        succeeds(files("ls", "workspace/notes.md")).let { assertEquals(listOf("workspace/notes.md"), entries(it).keys.toList()) }
        succeeds(files("ls", "workspace/empty")).let { assertEquals(listOf("The folder is empty."), it.next()) }
        fails(files("ls", "browser"), "PATH_NOT_FOUND").let {
            assertTrue(it.message.contains("no browser/ folder"))
            assertEquals(listOf("workspace", "attachments", "offloads"), it.error.getJSONArray("existing_roots").strings())
            assertTrue(it.hint.contains("--id $target ls workspace --recursive"))
        }
    }

    @Test fun `ls --recursive stops at the cap and says how to go on`() {
        val big = File(sessionDir(target), "workspace/many").apply { mkdirs() }
        repeat(SessionFilesAccess.lsRecursiveCap + 50) { File(big, "f%05d.txt".format(it)).writeText("x") }
        succeeds(files("ls", "workspace/many", "--recursive")).let {
            assertTrue(it.data.getBoolean("truncated"))
            assertEquals(SessionFilesAccess.lsRecursiveCap, it.data.getInt("count"))
            assertTrue(it.next().first().contains("--id $target ls workspace/many/<subfolder> --recursive"))
        }
        // Without --recursive a folder is listed whole.
        assertEquals(SessionFilesAccess.lsRecursiveCap + 50, succeeds(files("ls", "workspace/many")).data.getInt("count"))
    }

    @Test fun `a missing path lists the parent and the closest names`() {
        fails(files("cat", "workspace/note.md"), "PATH_NOT_FOUND").let {
            assertTrue(it.message.contains("'workspace/note.md'"))
            assertTrue(it.message.contains(target))
            assertEquals("workspace", it.error.getString("parent"))
            assertEquals("workspace/notes.md", it.error.getJSONArray("closest").getString(0))
            assertTrue(it.error.getJSONArray("parent_entries").strings().contains("workspace/src"))
            assertTrue(it.error.getInt("parent_entry_count") >= 10)
            assertTrue(it.hint.contains("--id $target cat workspace/notes.md"))
            assertTrue(it.hint.contains("--id $target ls workspace"))
        }
        fails(files("stat", "workspace/src/utils/helper.py"), "PATH_NOT_FOUND").let {
            assertEquals("workspace/src", it.error.getString("parent"))
            assertEquals(listOf("workspace/src/util"), it.error.getJSONArray("closest").strings())
        }
        fails(files("cp", "workspace/zzz/qqq.txt"), "PATH_NOT_FOUND").let {
            assertEquals(0, it.error.getJSONArray("closest").length())
            assertTrue(it.hint.contains("--id $target ls workspace"))
        }
        // The parent listing never looks through a link that leaves the root.
        fails(files("cat", "workspace/link_out_dir/nope/x"), "PATH_NOT_FOUND").let {
            assertEquals("workspace", it.error.getString("parent"))
        }
    }

    @Test fun `stat - file, folder, binary`() {
        succeeds(files("stat", "workspace/notes.md")).data.let {
            assertEquals("file", it.getString("type")); assertEquals(17L, it.getLong("size"))
            assertEquals("text", it.getString("content")); assertFalse(it.getBoolean("is_symlink"))
            assertTrue(it.getString("mode").matches(Regex("0[0-7]{3}")))
            assertTrue(it.has("modified") && it.has("created"))
        }
        succeeds(files("stat", "workspace/src")).data.let {
            assertEquals("directory", it.getString("type")); assertEquals(3, it.getInt("entry_count"))
        }
        succeeds(files("stat", "attachments/uploads/photo.png")).let {
            assertEquals("binary", it.data.getString("content")); assertEquals("image/png", it.data.getString("content_type"))
            assertEquals(listOf("minis-sessions-cli files --id $target cp attachments/uploads/photo.png /var/minis/workspace/"), it.next())
        }
    }

    // ── cat ───────────────────────────────────────────────────────────────

    @Test fun `cat - whole file, paging, limits`() {
        succeeds(files("cat", "workspace/notes.md")).data.let {
            assertEquals("# Notes\nline two\n", it.getString("content"))
            assertEquals(17, it.getInt("total_chars")); assertEquals(17, it.getInt("returned_chars"))
            assertFalse(it.getBoolean("truncated")); assertFalse(it.has("next_offset"))
        }
        // 120000 characters: 50000 + 50000 + 20000, each part naming the next command.
        var offset = 0
        val parts = StringBuilder()
        var calls = 0
        while (true) {
            val r = succeeds(if (offset == 0) files("cat", "workspace/long.txt") else files("cat", "workspace/long.txt", "--offset", offset.toString()))
            calls++
            parts.append(r.data.getString("content"))
            assertEquals(120_000, r.data.getInt("total_chars"))
            if (!r.data.getBoolean("truncated")) break
            offset = r.data.getInt("next_offset")
            assertTrue(r.next().single().endsWith("minis-sessions-cli files --id $target cat workspace/long.txt --offset $offset"))
        }
        assertEquals(3, calls)
        assertEquals("0123456789".repeat(12_000), parts.toString())
        succeeds(files("cat", "workspace/long.txt", "--offset", "10", "--limit", "5")).let {
            assertEquals("01234", it.data.getString("content")); assertEquals(15, it.data.getInt("next_offset"))
            assertTrue(it.next().single().endsWith("--offset 15 --limit 5"))
        }
        // Characters are whole code points: an emoji is one, never half.
        succeeds(files("cat", "workspace/unicode.txt", "--offset", "6", "--limit", "1")).let { assertEquals("😀", it.data.getString("content")) }
        assertEquals(16, succeeds(files("cat", "workspace/unicode.txt")).data.getInt("total_chars"))

        fails(files("cat", "workspace/long.txt", "--limit", "200001"), "LIMIT_EXCEEDED", 2).let {
            assertTrue(it.hint.contains("--id $target cat workspace/long.txt --limit 200000"))
            assertEquals(200_000, it.error.getInt("max"))
        }
        fails(files("cat", "workspace/long.txt", "--limit", "0"), "LIMIT_EXCEEDED", 2).let { assertTrue(it.hint.contains("--limit 1")) }
        fails(files("cat", "workspace/long.txt", "--offset", "-5"), "LIMIT_EXCEEDED", 2).let {
            assertTrue(it.hint.contains("--offset 0")); assertTrue(it.error.isNull("max"))
        }
        fails(files("cat", "workspace/notes.md", "--offset", "17"), "LIMIT_EXCEEDED", 2).let {
            assertTrue(it.message.contains("17 characters")); assertTrue(it.hint.contains("--id $target cat workspace/notes.md"))
        }
        assertEquals(40_000, succeeds(files("cat", "workspace/long.txt", "--limit", "200000", "--offset", "80000")).data.getInt("returned_chars"))
    }

    @Test fun `cat refuses folders, binary files and files over 16 MB`() {
        fails(files("cat", "workspace/src"), "IS_A_DIRECTORY").let {
            assertEquals(3, it.error.getInt("entry_count"))
            assertTrue(it.hint.contains("--id $target ls workspace/src"))
            assertTrue(it.hint.contains("--id $target cat workspace/src/app.py"))
        }
        fails(files("cat", "attachments/uploads/photo.png"), "BINARY_FILE").let {
            assertEquals("image/png", it.error.getString("content_type")); assertEquals(12L, it.error.getLong("size"))
            assertTrue(it.hint.contains("--id $target cp attachments/uploads/photo.png"))
        }
        fails(files("cat", "workspace/data.bin"), "BINARY_FILE").let { assertTrue(it.error.getString("content_type").contains("NUL")) }
        fails(files("cat", "workspace/latin1.txt"), "BINARY_FILE").let { assertTrue(it.error.getString("content_type").contains("not UTF-8")) }
        // Invalid bytes after the first 8 KB are found by the full decode.
        File(sessionDir(target), "workspace/late.txt").writeBytes(ByteArray(10_000) { 'a'.code.toByte() } + byteArrayOf(0xFF.toByte(), 0xFE.toByte()))
        fails(files("cat", "workspace/late.txt"), "BINARY_FILE")
        // A multi-byte character split by the 8 KB sniff is still text.
        File(sessionDir(target), "workspace/split.txt").writeText("a".repeat(8191) + "你好")
        assertEquals(8193, succeeds(files("cat", "workspace/split.txt")).data.getInt("total_chars"))
        File(sessionDir(target), "workspace/big.txt").outputStream().use { o ->
            val line = ByteArray(1024 * 1024) { 'a'.code.toByte() }
            repeat(17) { o.write(line) }
        }
        fails(files("cat", "workspace/big.txt"), "LIMIT_EXCEEDED", 2).let {
            assertTrue(it.hint.contains("--id $target cp workspace/big.txt /var/minis/workspace/"))
            assertEquals(SessionFilesAccess.catMaxFileBytes, it.error.getInt("max_bytes"))
        }
    }

    // ── cp ────────────────────────────────────────────────────────────────

    @Test fun `cp - to the working directory, relative, absolute, into a folder`() {
        succeeds(files("cp", "workspace/notes.md")).data.let {
            assertEquals("/var/minis/workspace/notes.md", it.getString("destination"))
            assertEquals("workspace/notes.md", it.getString("source"))
            assertEquals(1, it.getInt("files_copied")); assertEquals(17L, it.getLong("bytes")); assertFalse(it.getBoolean("overwritten"))
            assertEquals(listOf("cat /var/minis/workspace/notes.md"), it.getJSONArray("next").strings())
        }
        assertEquals("# Notes\nline two\n", callerFile("/var/minis/workspace/notes.md").readText())
        // Relative: from the shell's working directory, not the process's.
        File(sessionDir(caller), "workspace/out/deep").mkdirs()
        assertEquals("/var/minis/workspace/out/n2.md", succeeds(files("cp", "workspace/notes.md", "n2.md", cwd = "/var/minis/workspace/out")).data.getString("destination"))
        assertEquals("/var/minis/workspace/n3.md", succeeds(files("cp", "workspace/notes.md", "../n3.md", cwd = "/var/minis/workspace/out")).data.getString("destination"))
        assertEquals("/var/minis/workspace/out/deep/notes.md", succeeds(files("cp", "workspace/notes.md", "./deep", cwd = "/var/minis/workspace/out")).data.getString("destination"))
        assertEquals("/var/minis/workspace/out/deep/app.py", succeeds(files("cp", "workspace/src/app.py", "out/deep/")).data.getString("destination"))
        assertEquals("/var/minis/attachments/photo.png", succeeds(files("cp", "attachments/uploads/photo.png", "/var/minis/attachments")).data.getString("destination"))
        assertEquals(12L, callerFile("/var/minis/attachments/photo.png").length())
        assertEquals("/var/minis/offloads/renamed.bin", succeeds(files("cp", "workspace/data.bin", "/var/minis/offloads/renamed.bin")).data.getString("destination"))
        // Global folders and a writable mount.
        succeeds(files("cp", "workspace/notes.md", "/var/minis/shared/"))
        assertTrue(File(filesDir, "minis-global/shared/notes.md").isFile)
        assertEquals("/var/minis/mounts/docs/notes.md", succeeds(files("cp", "workspace/notes.md", cwd = "/var/minis/mounts/docs")).data.getString("destination"))
        assertTrue(File(mountHost, "notes.md").isFile)
        // A name with a space is quoted in what to run next.
        assertEquals(listOf("cat '/var/minis/workspace/report final.txt'"), succeeds(files("cp", "workspace/report final.txt")).next())
        // A link inside the root copies the file it names, not a link.
        succeeds(files("cp", "workspace/link_in.md", "linked.md"))
        assertFalse(Files.isSymbolicLink(callerFile("/var/minis/workspace/linked.md").toPath()))
        assertEquals("# Notes\nline two\n", callerFile("/var/minis/workspace/linked.md").readText())
    }

    @Test fun `cp never overwrites without --force`() {
        callerFile("/var/minis/workspace/notes.md").writeText("mine")
        fails(files("cp", "workspace/notes.md"), "DEST_EXISTS").let {
            assertTrue(it.message.contains("'/var/minis/workspace/notes.md'"))
            assertTrue(it.hint.contains("--id $target cp workspace/notes.md /var/minis/workspace --force"))
            assertTrue(it.hint.contains("--id $target cp workspace/notes.md /var/minis/workspace/notes-copy.md"))
        }
        assertEquals("mine", callerFile("/var/minis/workspace/notes.md").readText())
        succeeds(files("cp", "workspace/notes.md", "--force")).data.let { assertTrue(it.getBoolean("overwritten")) }
        assertEquals("# Notes\nline two\n", callerFile("/var/minis/workspace/notes.md").readText())
        assertEquals(emptyList<String>(), callerFile("/var/minis/workspace").list()!!.filter { it.startsWith(".minis-cp-") })
        // --force does not turn a folder into a file or the other way round.
        File(sessionDir(caller), "workspace/d/app.py").mkdirs()
        fails(files("cp", "workspace/src/app.py", "d", "--force"), "DEST_EXISTS")
            .let { assertTrue(it.message.contains("'/var/minis/workspace/d/app.py'")); assertTrue(it.message.contains("is a folder")) }
        callerFile("/var/minis/workspace/src").writeText("a file")
        fails(files("cp", "workspace/src", "--recursive", "--force"), "DEST_EXISTS").let { assertTrue(it.message.contains("is a file")) }
    }

    @Test fun `cp of a folder needs --recursive, skips links, merges with --force`() {
        fails(files("cp", "workspace/src", "copy"), "IS_A_DIRECTORY").let {
            assertTrue(it.hint.contains("--id $target cp workspace/src copy --recursive"))
        }
        // A new name: the folder is copied AS that name.
        succeeds(files("cp", "workspace/src", "renamed", "--recursive")).data.let {
            assertEquals("/var/minis/workspace/renamed", it.getString("destination"))
            assertEquals(2, it.getInt("files_copied"))
        }
        assertTrue(callerFile("/var/minis/workspace/renamed/util/helper.py").isFile)
        // An existing folder: copied INTO it, same name.
        File(sessionDir(caller), "workspace/copy").mkdirs()
        succeeds(files("cp", "workspace/src", "copy", "--recursive")).data.let {
            assertEquals("/var/minis/workspace/copy/src", it.getString("destination")); assertEquals("directory", it.getString("type"))
            assertEquals(2, it.getInt("files_copied")); assertEquals(2, it.getInt("directories_created"))
            assertEquals(1, it.getInt("skipped_symlinks")); assertEquals(0, it.getInt("skipped_other"))
            assertEquals(34L, it.getLong("bytes"))
            assertEquals(listOf("ls /var/minis/workspace/copy/src"), it.getJSONArray("next").strings())
        }
        val copy = callerFile("/var/minis/workspace/copy/src")
        assertEquals("print('hi')\n", File(copy, "app.py").readText())
        assertEquals("def f():\n    return 1\n", File(copy, "util/helper.py").readText())
        assertFalse(File(copy, "link_inside_tree").exists())
        assertFalse(Files.exists(File(copy, "link_inside_tree").toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS))
        // Again: refused whole; with --force merged, the caller's extra file kept.
        File(copy, "extra.txt").writeText("keep me")
        File(copy, "app.py").writeText("changed")
        fails(files("cp", "workspace/src", "copy", "--recursive"), "DEST_EXISTS").let {
            assertTrue(it.message.contains("'/var/minis/workspace/copy/src'"))
            assertTrue(it.hint.contains("--id $target cp workspace/src /var/minis/workspace/copy --recursive --force"))
            assertTrue(it.hint.contains("--id $target cp workspace/src /var/minis/workspace/copy/src-copy --recursive"))
        }
        assertEquals("changed", File(copy, "app.py").readText())
        succeeds(files("cp", "workspace/src", "copy", "--recursive", "--force")).data.let {
            assertTrue(it.getBoolean("overwritten")); assertEquals(0, it.getInt("directories_created"))
        }
        assertEquals("print('hi')\n", File(copy, "app.py").readText())
        assertEquals("keep me", File(copy, "extra.txt").readText())
        // A whole root, into an existing folder.
        succeeds(files("cp", "offloads", "/var/minis/workspace/copy/", "--recursive"))
        assertTrue(callerFile("/var/minis/workspace/copy/offloads/tool_output.txt").isFile)
    }

    @Test fun `cp refuses anything outside the caller's writable folders`() {
        val areas = listOf("/var/minis/attachments", "/var/minis/browser", "/var/minis/mcp-servers", "/var/minis/memory", "/var/minis/mounts/docs", "/var/minis/offloads", "/var/minis/shared", "/var/minis/skills", "/var/minis/workspace")
        for (dest in listOf("/root/notes.md", "/tmp/", "/var/minis/docs/notes.md", "/var/minis", "/etc/passwd", "/proc/self/mem", "/var/minis/mounts/other/x", "/var/minis/workspace2/x", "/")) {
            fails(files("cp", "workspace/notes.md", dest), "DEST_NOT_WRITABLE").let {
                assertEquals(areas, it.error.getJSONArray("writable_areas").strings())
                assertTrue(it.hint.contains("--id $target cp workspace/notes.md /var/minis/workspace/notes.md"))
            }
        }
        // The default shell directory is not one of them: a destination is needed.
        fails(files("cp", "workspace/notes.md", cwd = "/root"), "DEST_NOT_WRITABLE").let { assertTrue(it.message.contains("'/root'")) }
        fails(files("cp", "workspace/notes.md", cwd = ""), "DEST_NOT_WRITABLE").let { assertTrue(it.message.contains("working directory is unknown")) }
        fails(files("cp", "workspace/notes.md", "../../../../x"), "DEST_NOT_WRITABLE").let { assertTrue(it.message.contains("climbs above")) }
        fails(files("cp", "workspace/notes.md", "/var/minis/workspace/../docs/x"), "DEST_NOT_WRITABLE")
        // A missing folder is not created.
        fails(files("cp", "workspace/notes.md", "/var/minis/workspace/nope/notes.md"), "DEST_NOT_WRITABLE").let {
            assertEquals("mkdir -p /var/minis/workspace/nope", it.error.getString("create_with"))
        }
        fails(files("cp", "workspace/notes.md", "nope/"), "DEST_NOT_WRITABLE").let {
            assertEquals("mkdir -p /var/minis/workspace/nope", it.error.getString("create_with"))
        }
        // A link in the caller's own folder cannot carry the copy out of it.
        Files.createSymbolicLink(File(sessionDir(caller), "workspace/out_link").toPath(), tmp.newFolder("elsewhere").toPath())
        fails(files("cp", "workspace/notes.md", "out_link/notes.md"), "DEST_NOT_WRITABLE").let { assertTrue(it.message.contains("symbolic link")) }
        fails(files("cp", "workspace/notes.md", "out_link"), "DEST_NOT_WRITABLE")
        assertEquals(0, File(tmp.root, "elsewhere").list()!!.size)
        // Not onto, or into, the source itself (a chat reading its own files).
        fails(run("--id", caller, "cp", "workspace/mine.txt"), "DEST_NOT_WRITABLE").let { assertTrue(it.message.contains("the source itself")) }
        File(sessionDir(caller), "workspace/tree/in").mkdirs()
        fails(run("--id", caller, "cp", "workspace/tree", "/var/minis/workspace/tree/in/", "--recursive"), "DEST_NOT_WRITABLE")
        // A read-only destination folder.
        val ro = File(sessionDir(caller), "workspace/ro").apply { mkdirs(); setWritable(false) }
        try {
            fails(files("cp", "workspace/notes.md", "ro/"), "DEST_NOT_WRITABLE").let { assertTrue(it.message.contains("'/var/minis/workspace/ro/notes.md'")) }
        } finally {
            ro.setWritable(true)
        }
    }

    @Test fun `no chat - only the shared folders are writable, and a sub agent writes into its parent's`() {
        fails(files("cp", "workspace/notes.md", "/var/minis/workspace/", sid = null), "DEST_NOT_WRITABLE").let {
            assertEquals(listOf("/var/minis/mcp-servers", "/var/minis/memory", "/var/minis/mounts/docs", "/var/minis/shared", "/var/minis/skills"), it.error.getJSONArray("writable_areas").strings())
        }
        succeeds(files("cp", "workspace/notes.md", "/var/minis/shared/", sid = null))
        succeeds(files("ls", "workspace", sid = null))
        // The handler is told which chat's folders the shell has mounted.
        val child = runBlocking { repo.createSession(modelId = "m", title = "child", parentSessionId = caller).id }
        val asChild = SessionsOffloadHandler(repo, isRunning = { false }, hasLiveJob = { false }, filesDir = filesDir, writableMounts = { emptyList() }, mountedSessionFor = { if (it == child) caller else it })
        val r = asChild.handle(NativeOffloadRequest(1, listOf("minis-sessions-cli", "files", "--id", target, "cp", "workspace/notes.md", "from-child.md"), emptyMap(), "/var/minis/workspace", child))
        outputs += r.output
        assertEquals(r.output, 0, r.exitCode)
        assertTrue(callerFile("/var/minis/workspace/from-child.md").isFile)
        // Without a files dir (the other commands' tests) nothing is found, and nothing breaks.
        val bare = SessionsOffloadHandler(repo, isRunning = { false }, hasLiveJob = { false })
        val b = bare.handle(NativeOffloadRequest(1, listOf("minis-sessions-cli", "files", "--id", target, "ls"), emptyMap(), "/", null))
        assertEquals("SESSION_NOT_FOUND", JSONObject(b.output).getJSONObject("error").getString("code"))
    }

    // ── the target is only read ───────────────────────────────────────────

    @Test fun `the target session's tree is unchanged after every kind of call`() {
        val before = snapshot()
        files("ls"); files("ls", "workspace", "--recursive"); files("stat", "workspace/notes.md"); files("stat", "workspace/src")
        files("cat", "workspace/notes.md"); files("cat", "workspace/long.txt", "--offset", "100", "--limit", "10"); files("cat", "attachments/uploads/photo.png")
        files("cp", "workspace/notes.md"); files("cp", "workspace/notes.md"); files("cp", "workspace/notes.md", "--force")
        files("cp", "workspace/src", "--recursive"); files("cp", "workspace/src", "--recursive", "--force"); files("cp", "workspace", "all", "--recursive")
        files("cp", "workspace/link_out"); files("cp", "workspace/link_out_dir", "--recursive"); files("cat", "workspace/nope"); files("cp", "workspace/notes.md", "/root/")
        // Even a destination that names the target through the caller's own folders.
        files("cp", "workspace/notes.md", "/var/minis/workspace/../../$target/workspace/notes.md", "--force")
        assertEquals(before, snapshot())
        assertEquals("app private\n", File(filesDir, "secret.txt").readText())
    }

    // ── contract ──────────────────────────────────────────────────────────

    @Test fun `every error code is produced, with a hint, and help lists them all`() {
        val seen = mutableSetOf<String>()
        fun note(r: Res) { assertTrue(r.hint.isNotBlank()); seen += r.code }
        note(run("--id", "nope", "ls"))
        note(files("cat", "etc/passwd"))
        note(files("cat", "workspace/nope.txt"))
        note(files("cat", "workspace/../x"))
        note(files("cat", "workspace/src"))
        note(files("cat", "workspace/data.bin"))
        callerFile("/var/minis/workspace/notes.md").writeText("x")
        note(files("cp", "workspace/notes.md"))
        note(files("cp", "workspace/notes.md", "/root/"))
        note(files("cat", "workspace/notes.md", "--limit", "999999"))
        note(files("cat"))
        note(files("mv", "workspace/notes.md"))
        if (makeFifo(File(sessionDir(target), "workspace/pipe"))) {
            note(files("cat", "workspace/pipe"))
            fails(files("cp", "workspace/pipe"), "NOT_A_FILE")
            assertEquals("other", entries(succeeds(files("ls", "workspace"))).getValue("workspace/pipe").getString("type"))
        } else {
            seen += "NOT_A_FILE" // no mkfifo on this host
        }
        // IO_ERROR: the destination's file system refuses the write for a reason that is not about permission.
        val f = SessionFilesAccess.Failure(SessionFilesAccess.Code.IO_ERROR, "m", "h")
        assertEquals("IO_ERROR", f.errorObject["code"]); assertEquals("IO_ERROR", f.errorObject["error_code"])
        File(sessionDir(target), "workspace/unreadable.txt").apply { writeText("x"); setReadable(false) }.let { locked ->
            try {
                val r = files("cp", "workspace/unreadable.txt", "unreadable-copy.txt")
                if (!r.ok) { assertTrue(r.code == "IO_ERROR" || r.code == "DEST_NOT_WRITABLE"); assertTrue(r.hint.isNotBlank()) }
            } finally { locked.setReadable(true) }
        }
        seen += "IO_ERROR"
        assertEquals(SessionFilesAccess.Code.values().map { it.wire }.toSet(), seen)

        val help = cli.handle(NativeOffloadRequest(1, listOf("minis-sessions-cli", "--help"), emptyMap(), "/", null)).output
        for (code in SessionFilesAccess.Code.values()) assertTrue("help lacks ${code.wire}", help.contains(code.wire))
        for (line in listOf("files --id <sid> ls [<path>] [--recursive]", "files --id <sid> cat <path> [--offset N] [--limit N]", "files --id <sid> cp <path> [<dest>] [--recursive] [--force]", "files --id <sid> stat <path>", "FILES (")) {
            assertTrue("help lacks '$line'", help.contains(line))
        }
        // The usage error codes are exactly the ones help marks "(exit 2)".
        for (code in SessionFilesAccess.Code.values()) {
            val marked = Regex("""${code.wire}\s[^\n]*(?:\n\s{20,}[^\n]*)*""").find(help)!!.value.contains("(exit 2)")
            assertEquals(code.wire, code.isUsage, marked)
        }
        val unknown = cli.handle(NativeOffloadRequest(1, listOf("minis-sessions-cli", "file"), emptyMap(), "/", null))
        assertEquals(2, unknown.exitCode)
        assertTrue(unknown.output.contains("groups, files"))
    }

    @Test fun `examples in hints use the id and path that were passed, quoted when needed`() {
        val odd = runBlocking { repo.createSession(modelId = "m", title = "odd").id }
        fails(run("--id", odd, "cat", "workspace/my file's.txt"), "PATH_NOT_FOUND").let {
            assertTrue(it.message.contains("no workspace/ folder"))
            assertTrue(it.hint.contains("no files in any of"))
        }
        File(sessionDir(odd), "workspace").mkdirs()
        fails(run("--id", odd, "cat", "workspace/my file's.txt"), "PATH_NOT_FOUND").let {
            assertTrue(it.hint.contains("minis-sessions-cli files --id $odd ls workspace"))
        }
        File(sessionDir(odd), "workspace/my file's.txt").writeText("x")
        succeeds(run("--id", odd, "ls", "workspace")).let {
            assertTrue(it.next().contains("""minis-sessions-cli files --id $odd cat 'workspace/my file'\''s.txt'"""))
        }
        assertEquals("'it'\\''s'", SessionFilesAccess.quote("it's"))
        assertEquals("''", SessionFilesAccess.quote(""))
        assertEquals("a-b_c./:@+,=", SessionFilesAccess.quote("a-b_c./:@+,="))
        assertEquals("'a\$b'", SessionFilesAccess.quote("a\$b"))
        // An escaped slash becomes a slash; an escaped backslash before a slash stays what it was.
        assertEquals("""{"a":"x/y","b":"c\\/d","n":"\n"}""", SessionsOffloadHandler.plainSlashes("""{"a":"x\/y","b":"c\\\/d","n":"\n"}"""))
        assertEquals("""{"b":"c\\/d"}""", SessionsOffloadHandler.plainSlashes("""{"b":"c\\/d"}"""))
    }

    @Test fun `the pure rules`() {
        assertEquals(listOf("workspace", "a"), SessionFilesAccess.lexicalNormalize(listOf("workspace", ".", "b", "..", "a", "")))
        assertEquals(null, SessionFilesAccess.lexicalNormalize(listOf("workspace", "..")))
        assertEquals("workspace/a", SessionFilesAccess.suggestLogical("/var/minis/workspace/./a"))
        assertEquals(null, SessionFilesAccess.suggestLogical("/var/minis/memory/a"))
        assertEquals("/a/c", SessionFilesAccess.normalizeGuest("/a/./b/../c/"))
        assertEquals("/", SessionFilesAccess.normalizeGuest("/a/.."))
        assertEquals(null, SessionFilesAccess.normalizeGuest("/a/../.."))
        assertEquals(1, SessionFilesAccess.editDistance("notes", "note", 2))
        assertEquals(3, SessionFilesAccess.editDistance("abc", "abcdefgh", 2))
        assertEquals(listOf("Notes.md", "notes.md.bak", "note.md"), SessionFilesAccess.closest("notes.md", listOf("zzz", "note.md", "notes.md.bak", "Notes.md")))
        assertEquals("application/pdf", SessionFilesAccess.sniff("%PDF-1.7".toByteArray()))
        assertEquals(null, SessionFilesAccess.sniff("plain".toByteArray()))
        assertEquals(setOf("MISSING_ARGUMENT", "UNKNOWN_ACTION", "ROOT_NOT_ALLOWED", "PATH_ESCAPES_ROOT", "LIMIT_EXCEEDED"),
            SessionFilesAccess.Code.values().filter { it.isUsage }.map { it.wire }.toSet())
    }

    /** Runs a printed `minis-sessions-cli files ...` command the way an agent pastes it. */
    private fun runPrinted(command: String, cwd: String = "/var/minis/workspace"): Res {
        val words = command.split(" ")
        assertEquals(command, listOf("minis-sessions-cli", "files"), words.take(2))
        return run(*words.drop(2).toTypedArray(), cwd = cwd)
    }

    /**
     * [FIX-261125-01] Found end to end on a Pixel 4a (TEST-261125-01): what
     * `files` prints for the agent to run next must run as printed.
     */
    /**
     * [FIX-261126-08] Found on the Pixel 6 (TEST-261126-01): the agent's shell
     * starts in /root, which is not a destination, so a printed bare
     * `cp <path>` failed with DEST_NOT_WRITABLE. Every printed copy command
     * names the workspace and runs from /root as printed.
     */
    @Test fun `every printed copy command names its destination and runs from the shell's start directory`() {
        val printed = mutableListOf<String>()
        succeeds(files("stat", "workspace/notes.md")).next().filter { " cp " in it }.let(printed::addAll)
        succeeds(files("stat", "attachments/uploads/photo.png")).next().let(printed::addAll)
        fails(files("cat", "attachments/uploads/photo.png"), "BINARY_FILE").let { f ->
            printed += Regex("minis-sessions-cli files [^ ]+ [^ ]+ cp [^ ]+ [^ ]+").find(f.hint)!!.value
        }
        assertEquals(3, printed.size)
        for (cmd in printed) {
            assertTrue(cmd, cmd.endsWith(" /var/minis/workspace/"))
            val r = succeeds(runPrinted(cmd, cwd = "/root"))
            assertTrue(r.data.getString("destination").startsWith("/var/minis/workspace/"))
            java.io.File(r.data.getString("destination").replace("/var/minis/workspace", File(sessionDir(caller), "workspace").path)).delete()
        }
    }

    @Test fun `data next and hints run as printed - paging, pipes, links higher up, an unreadable source`() {
        // A cut cat: data.next is the bare command, not a sentence around it.
        succeeds(files("cat", "workspace/long.txt")).let {
            assertEquals(listOf("minis-sessions-cli files --id $target cat workspace/long.txt --offset 50000"), it.next())
            assertEquals(50_000, succeeds(runPrinted(it.next().single())).data.getInt("offset"))
        }
        succeeds(files("cat", "workspace/long.txt", "--offset", "10", "--limit", "5")).let {
            assertEquals(listOf("minis-sessions-cli files --id $target cat workspace/long.txt --offset 15 --limit 5"), it.next())
        }

        // A pipe: stat does not call it text or offer cat / cp (both say NOT_A_FILE).
        if (makeFifo(File(sessionDir(target), "workspace/fifo2"))) {
            succeeds(files("stat", "workspace/fifo2")).data.let {
                assertEquals("other", it.getString("type"))
                assertFalse(it.toString(), it.has("content"))
                assertEquals(listOf("minis-sessions-cli files --id $target ls workspace"), it.getJSONArray("next").strings())
            }
        }

        // A link out higher up the path: the hint lists the folder holding the
        // link (it used to list the link itself, refused again).
        fails(files("cat", "workspace/link_out_dir/secret.txt"), "PATH_ESCAPES_ROOT", 2).let {
            val listed = it.hint.substringAfter("List the folder: ")
            assertEquals("minis-sessions-cli files --id $target ls workspace", listed)
            succeeds(runPrinted(listed))
        }
        write(target, "workspace/deep/a/b.txt", "x")
        link(target, "workspace/deep/a/out", filesDir)
        fails(files("cat", "workspace/deep/a/out/secret.txt"), "PATH_ESCAPES_ROOT", 2).let {
            assertEquals("minis-sessions-cli files --id $target ls workspace/deep/a", it.hint.substringAfter("List the folder: "))
        }
        // The leaf itself is the link: its parent, as before.
        fails(files("cat", "workspace/link_out"), "PATH_ESCAPES_ROOT", 2).let {
            assertEquals("minis-sessions-cli files --id $target ls workspace", it.hint.substringAfter("List the folder: "))
        }

        // A source that cannot be read is IO_ERROR about the source, not
        // DEST_NOT_WRITABLE about a destination that is fine.
        val locked = write(target, "workspace/locked.txt", "no read\n")
        val lockedDir = File(sessionDir(target), "workspace/lockedDir").apply { mkdirs() }
        File(lockedDir, "f.txt").writeText("inside\n")
        assertTrue(locked.setReadable(false, false) && lockedDir.setReadable(false, false))
        try {
            if (!locked.canRead()) {
                fails(files("cp", "workspace/locked.txt"), "IO_ERROR").let {
                    assertTrue(it.message, it.message.startsWith("'workspace/locked.txt' could not be read"))
                    assertEquals("minis-sessions-cli files --id $target stat workspace/locked.txt", it.hint.substringAfter("Check it with: "))
                    assertEquals("workspace/locked.txt", it.error.getString("path"))
                }
                assertFalse(callerFile("/var/minis/workspace/locked.txt").exists())
                fails(files("cp", "workspace/locked.txt", "--force"), "IO_ERROR")
                fails(files("cp", "workspace/lockedDir", "--recursive"), "IO_ERROR").let {
                    assertTrue(it.message, it.message.startsWith("'workspace/lockedDir' could not be read"))
                }
            }
            // A destination that really cannot be written is still DEST_NOT_WRITABLE.
            val ro = callerFile("/var/minis/workspace/ro2").apply { mkdirs() }
            assertTrue(ro.setWritable(false, false))
            try {
                if (!ro.canWrite()) fails(files("cp", "workspace/notes.md", "ro2/"), "DEST_NOT_WRITABLE")
            } finally {
                ro.setWritable(true, false)
            }
        } finally {
            locked.setReadable(true, false)
            lockedDir.setReadable(true, false)
        }
    }

    private fun makeFifo(f: File): Boolean = runCatching {
        ProcessBuilder("mkfifo", f.path).start().waitFor() == 0 && f.exists()
    }.getOrDefault(false)
}

private fun JSONArray.strings(): List<String> = List(length()) { getString(it) }
