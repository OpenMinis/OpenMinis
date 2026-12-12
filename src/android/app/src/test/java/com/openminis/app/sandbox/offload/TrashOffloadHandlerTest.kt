package com.openminis.app.sandbox.offload

import com.openminis.app.fileguard.FileGuardConfiguration
import com.openminis.app.fileguard.FileGuardInitiator
import com.openminis.app.fileguard.FileGuardOperation
import com.openminis.app.fileguard.FileGuardRoot
import com.openminis.app.fileguard.FileGuardRootID
import com.openminis.app.fileguard.FileGuardTrashItem
import com.openminis.app.fileguard.FileGuardTrashOutcome
import com.openminis.app.fileguard.TrashLimits
import com.openminis.app.fileguard.TrashRuntime
import com.openminis.app.fileguard.TrashStore
import com.openminis.app.sandbox.NativeOffloadRequest
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * [FEAT-261121-07] The guest command `trash` against a real Trash in a
 * temporary directory: the six subcommands, their options, the JSON iOS's
 * command prints, and that removing for good needs the user's yes.
 */
class TrashOffloadHandlerTest {
    @get:Rule val tmp = TemporaryFolder()

    private lateinit var base: String
    private lateinit var runtime: TrashRuntime
    private lateinit var handler: TrashOffloadHandler
    private var config = FileGuardConfiguration()
    private val asked = ArrayList<Triple<String, Int, Long>>()
    private var userSays = true
    private var enabled = true

    @Before fun setUp() {
        base = tmp.root.canonicalPath
        File(base, "shared").mkdirs()
        File(base, "mount").mkdirs()
        config = FileGuardConfiguration(
            roots = listOf(
                FileGuardRoot(FileGuardRootID.Shared, "$base/shared", true, "/var/minis/shared"),
                FileGuardRoot(FileGuardRootID.Mount("M1"), "$base/mount", true, "/var/minis/mounts/work", "work"),
            ),
            sessionsBase = "$base/sessions",
            trashEnabled = true,
        )
        val store = TrashStore(File(base, "minis-trash"))
        var seconds = 1_800_000_000.0
        store.now = { seconds.also { seconds += 60 } }
        runtime = TrashRuntime(store, { TrashLimits(0, 0, 0, 7) }, { config }, { 10L shl 30 })
        handler = TrashOffloadHandler(
            runtime = { runtime },
            settings = { TrashOffloadHandler.Settings(enabled, keepDays = 7, sizeLimitMB = 2048) },
            sharedDir = { "$base/shared" },
            confirm = { action, items, bytes -> asked.add(Triple(action, items, bytes)); userSays },
            now = { 1_800_000_000_000L },
        )
    }

    private fun run(vararg argv: String) = handler.handle(NativeOffloadRequest(1, listOf("trash") + argv, emptyMap(), "/", "S1"))
    private fun json(vararg argv: String): JSONObject = JSONObject(run(*argv).output)

    private fun delete(rel: String, text: String, token: String, root: FileGuardRootID = FileGuardRootID.Shared): String {
        val dir = if (root == FileGuardRootID.Shared) "shared" else "mount"
        val guestBase = if (root == FileGuardRootID.Shared) "/var/minis/shared" else "/var/minis/mounts/work"
        val f = File(base, "$dir/$rel")
        f.parentFile!!.mkdirs()
        f.writeText(text)
        val item = FileGuardTrashItem(
            token, FileGuardOperation.UNLINK, "$guestBase/$rel", f.path, root, rel, false, FileGuardInitiator.Session("S1"), "CMD",
        )
        return (runtime.commit(item) as FileGuardTrashOutcome.Moved).batch
    }

    @Test fun `help, and an unknown command`() {
        val help = run("--help")
        assertEquals(0, help.exitCode)
        assertTrue(help.output.startsWith("trash - Minis's Trash"))
        val bad = run("frobnicate")
        assertEquals(2, bad.exitCode)
        assertTrue(bad.output.contains("\"invalid_args\""))
        assertTrue(bad.output.contains("Valid: list, status, restore, empty, purge, config."))
    }

    @Test fun `list is the default and names each deletion, newest first`() {
        val empty = json()
        assertTrue(empty.getBoolean("ok"))
        assertEquals("trash", empty.getString("tool"))
        assertEquals("list", empty.getString("action"))
        assertEquals("2027-01-15T08:00:00Z", empty.getString("timestamp"))
        assertEquals(0, empty.getJSONObject("data").getInt("count"))
        assertEquals("The Trash is empty.", empty.getJSONObject("data").getString("hint"))

        val first = delete("a.txt", "alpha", "t1")
        for (i in 1..6) delete("d/f$i", "x", "t2")
        val second = runtime.store.batches().first().id
        val data = json("list").getJSONObject("data")
        assertEquals(2, data.getInt("count"))
        assertEquals(11L, data.getLong("size_bytes"))
        val newest = data.getJSONArray("batches").getJSONObject(0)
        assertEquals(second, newest.getString("batch"))
        assertEquals(6, newest.getInt("items"))
        assertEquals("/var/minis/shared", newest.getString("folder"))
        assertEquals("session:S1", newest.getString("deleted_by"))
        // The first five files, and how many more.
        assertEquals(5, newest.getJSONArray("entries").length())
        assertEquals(1, newest.getInt("more_entries"))
        assertEquals("/var/minis/shared/d/f1", newest.getJSONArray("entries").getJSONObject(0).getString("path"))
        assertEquals("000001", newest.getJSONArray("entries").getJSONObject(0).getString("entry"))
        assertEquals("file", newest.getJSONArray("entries").getJSONObject(0).getString("type"))
        assertTrue(newest.getString("deleted_at").matches(Regex("""\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ""")))
        // --batch (or `ls <id>`): every file of one.
        assertEquals(6, json("list", "--batch", second).getJSONObject("data").getJSONArray("entries").length())
        assertEquals(first, json("ls", first).getJSONObject("data").getString("batch"))
        val none = run("list", "--batch", "nope")
        assertEquals(1, none.exitCode)
        assertEquals("no_data", JSONObject(none.output).getJSONObject("error").getString("code"))
    }

    @Test fun `status and config print the settings, read-only`() {
        delete("a.txt", "alpha", "t1")
        for (sub in listOf("status", "config")) {
            val o = json(sub)
            assertEquals(sub, o.getString("action"))
            val d = o.getJSONObject("data")
            assertTrue(d.getBoolean("enabled"))
            assertEquals(7, d.getInt("keep_days"))
            assertEquals(2048, d.getInt("size_limit_mb"))
            assertEquals(1, d.getInt("batches"))
            assertEquals(5L, d.getLong("size_bytes"))
            assertTrue(d.getString("settings").startsWith("minis-config files.trash.enabled"))
        }
        enabled = false
        assertFalse(json("status").getJSONObject("data").getBoolean("enabled"))
    }

    @Test fun `restore puts a deletion or one file back, and never replaces`() {
        val batch = delete("docs/plan.md", "the plan", "t1")
        delete("docs/b.md", "b", "t1")
        assertEquals(2, run("restore").exitCode)
        // One file, and the name is taken again.
        File(base, "shared/docs/plan.md").writeText("new")
        val one = json("restore", batch, "--entry", "000001").getJSONObject("data")
        assertEquals(1, one.getInt("restored"))
        assertEquals(0, one.getInt("failed"))
        val item = one.getJSONArray("items").getJSONObject(0)
        assertEquals("/var/minis/shared/docs/plan.md", item.getString("path"))
        assertTrue(item.getBoolean("restored"))
        assertTrue(item.getBoolean("renamed"))
        assertTrue(item.getString("restored_as").startsWith("/var/minis/shared/docs/plan (restored "))
        assertEquals("new", File(base, "shared/docs/plan.md").readText())
        // The rest of it.
        val rest = json("restore", batch).getJSONObject("data")
        assertEquals(1, rest.getInt("restored"))
        assertFalse(rest.getJSONArray("items").getJSONObject(0).has("restored_as"))
        assertEquals("b", File(base, "shared/docs/b.md").readText())
        assertEquals("no_data", JSONObject(run("restore", batch).output).getJSONObject("error").getString("code"))
        assertTrue(asked.isEmpty())
    }

    @Test fun `a folder that is gone - the files stay in the Trash until restored under the shared folder`() {
        val batch = delete("sub/report.pdf", "pdf", "t1", FileGuardRootID.Mount("M1"))
        config = config.copy(roots = config.roots.filter { it.id == FileGuardRootID.Shared })
        val failed = json("restore", batch).getJSONObject("data")
        assertEquals(0, failed.getInt("restored"))
        assertEquals(1, failed.getInt("failed"))
        assertEquals("The folder it came from is no longer there.", failed.getJSONArray("items").getJSONObject(0).getString("error"))
        assertTrue(failed.getString("hint").contains("--to-shared"))
        assertEquals(1, runtime.store.batch(batch)!!.entries.size)
        val ok = json("restore", batch, "--to-shared").getJSONObject("data")
        assertEquals(1, ok.getInt("restored"))
        assertEquals("/var/minis/shared/Restored from Trash/$batch", ok.getString("restored_under"))
        assertEquals("pdf", File(base, "shared/Restored from Trash/$batch/sub/report.pdf").readText())
        assertNull(runtime.store.batch(batch))
    }

    @Test fun `empty and purge delete for good only after the user's yes`() {
        // Nothing there: nothing to ask.
        assertEquals(0, json("empty").getJSONObject("data").getInt("deleted_batches"))
        assertTrue(asked.isEmpty())
        val a = delete("a.txt", "alpha", "t1")
        delete("b.txt", "be", "t1")
        val c = delete("c.txt", "c", "t2")
        assertEquals(2, run("purge").exitCode)
        // "No": nothing is deleted, and the command is told not to retry.
        userSays = false
        for (argv in listOf(listOf("empty"), listOf("purge", a), listOf("purge", a, "--entry", "000001"))) {
            val refused = run(*argv.toTypedArray())
            assertEquals(1, refused.exitCode)
            val error = JSONObject(refused.output).getJSONObject("error")
            assertEquals("authorization_denied", error.getString("code"))
            assertTrue(error.getString("message").contains("Nothing was deleted. Do not retry; tell the user."))
        }
        assertEquals(3, runtime.store.batches().sumOf { it.entries.size })
        assertEquals(listOf(Triple("empty", 3, 8L), Triple("purge", 2, 7L), Triple("purge", 1, 5L)), asked.toList())
        // "Yes".
        userSays = true
        assertEquals(1, json("purge", a, "--entry", "000001").getJSONObject("data").getInt("deleted_items"))
        assertEquals(listOf("000002"), runtime.store.batch(a)!!.entries.map { it.id })
        assertEquals("no_data", JSONObject(run("purge", a, "--entry", "000001").output).getJSONObject("error").getString("code"))
        assertEquals(1, json("purge", c).getJSONObject("data").getInt("deleted_items"))
        assertNull(runtime.store.batch(c))
        val emptied = json("empty").getJSONObject("data")
        assertEquals(1, emptied.getInt("deleted_batches"))
        assertEquals(1, emptied.getInt("deleted_items"))
        assertTrue(runtime.store.batches().isEmpty())
    }

    @Test fun `compact is one line and quiet is nothing`() {
        delete("a.txt", "alpha", "t1")
        val compact = run("list", "--compact").output
        assertEquals(1, compact.trimEnd('\n').lines().size)
        assertTrue(JSONObject(compact).getBoolean("ok"))
        assertEquals("\n", run("status", "-q").output)
        assertTrue(run("list").output.lines().size > 5)
    }

    @Test fun `the options are the ones the server lets through`() {
        assertNull(OffloadKnownOptions.rejection("trash", listOf("restore", "B", "--entry", "000001", "--to-shared", "--compact")))
        assertNull(OffloadKnownOptions.rejection("trash", listOf("list", "--batch=B")))
        val rejected = OffloadKnownOptions.rejection("trash", listOf("empty", "--force"))
        assertEquals(2, rejected!!.exitCode)
        assertTrue(rejected.output.contains("unknown option: --force"))
        // No flag answers the confirmation for the user.
        assertEquals(2, OffloadKnownOptions.rejection("trash", listOf("empty", "--yes"))!!.exitCode)
    }

    @Test fun `the Trash is left out of every backup, the system's and the app's own`() {
        for (name in listOf("backup_rules.xml", "data_extraction_rules.xml")) {
            val xml = File("src/main/res/xml/$name").readText()
            val expected = if (name == "backup_rules.xml") 1 else 2
            assertEquals(name, expected, Regex("""<exclude domain="file" path="minis-trash/" />""").findAll(xml).count())
        }
        // The app's own backup names the folders it packs; the Trash is none of them.
        val exporter = File("src/main/java/com/openminis/app/backup/BackupExporter.kt").readText()
        assertFalse(exporter.contains("minis-trash"))
        assertFalse(Regex("""File\(context\.filesDir\)\s*\.walk|filesDir\.walk""").containsMatchIn(exporter))
    }
}
