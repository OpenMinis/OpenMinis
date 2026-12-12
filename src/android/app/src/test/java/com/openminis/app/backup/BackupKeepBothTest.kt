package com.openminis.app.backup

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.CompactMarkerEntity
import com.openminis.app.data.db.MessageEntity
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FIX-261105-10] (INV-261105-03 F2) Restore "keep both", driven by the shared
 * vectors `src/shared/backup-restore/keep_both_vectors.json` (contract:
 * keep_both.md). Real exporter on a source database, real importer on the
 * device database.
 */
@RunWith(RobolectricTestRunner::class)
class BackupKeepBothTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private lateinit var device: AppDatabase
    private lateinit var source: AppDatabase

    private val doc: JSONObject by lazy {
        var dir: File? = File("").absoluteFile
        while (dir != null && !File(dir, "src/shared/backup-restore").isDirectory) dir = dir.parentFile
        JSONObject(File(dir!!, "src/shared/backup-restore/keep_both_vectors.json").readText())
    }

    private fun case(name: String) = doc.getJSONObject("cases").getJSONObject(name)

    @Before
    fun setUp() {
        device = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        source = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        File(context.filesDir, "minis-sessions").deleteRecursively()
    }

    @After
    fun tearDown() {
        device.close(); source.close()
        File(context.filesDir, "minis-sessions").deleteRecursively()
    }

    private fun ms(iso: String) = BackupRecordMapper.run {
        kotlinx.serialization.json.JsonObject(mapOf("t" to kotlinx.serialization.json.JsonPrimitive(iso))).millis("t")!!
    }

    private suspend fun seed(db: AppDatabase, side: JSONObject) {
        val dao = db.chatDao()
        val sessions = side.optJSONArray("sessions") ?: JSONArray()
        for (i in 0 until sessions.length()) {
            val s = sessions.getJSONObject(i)
            val at = ms(s.getString("updatedAt"))
            dao.insertSession(ChatSessionEntity(id = s.getString("id"), title = s.getString("title"), modelId = "m", createdAt = at, updatedAt = at))
        }
        val messages = side.optJSONArray("messages") ?: JSONArray()
        for (i in 0 until messages.length()) {
            val m = messages.getJSONObject(i)
            val at = if (m.has("createdAtMs")) m.getLong("createdAtMs") else ms(m.getString("createdAt"))
            val parts = m.optJSONArray("parts")?.toString() ?: """[{"type":"text","value":"${m.getString("text")}"}]"""
            dao.insertMessage(
                MessageEntity(
                    id = m.getString("id"), sessionId = m.getString("sessionId"), role = m.getString("role"),
                    partsJson = parts, createdAt = at, sortOrder = m.getInt("sortOrder"), updatedAt = at,
                ),
            )
        }
        val markers = side.optJSONArray("compactMarkers") ?: JSONArray()
        for (i in 0 until markers.length()) {
            val c = markers.getJSONObject(i)
            dao.insertCompactMarker(
                CompactMarkerEntity(
                    id = c.getString("id"), sessionId = c.getString("sessionId"), summary = "sum",
                    firstKeptSortOrder = Int.MAX_VALUE, compactedCount = 2, createdAt = 1_800_000_001_000,
                    firstKeptMessageId = c.optString("firstKeptMessageId").ifEmpty { null },
                    lastCompactedMessageId = c.optString("lastCompactedMessageId").ifEmpty { null },
                    version = c.getInt("version"),
                ),
            )
        }
    }

    /** Package from [pkg] (written by the real exporter), restored onto [local]. */
    private suspend fun run(c: JSONObject): BackupImporter.CategoryReport {
        seed(source, c.getJSONObject("package"))
        val files = c.getJSONObject("package").optJSONArray("files") ?: JSONArray()
        for (i in 0 until files.length()) {
            val f = File(context.filesDir, "minis-sessions/" + files.getString(i).removePrefix("chats/"))
            f.parentFile!!.mkdirs(); f.writeText("package bytes")
        }
        val summary = BackupExporter(context, source).export(
            BackupExporter.Options(
                categories = setOf(BackupCategory.CHATS), includeCredentials = false,
                snapshotAtMillis = Long.MAX_VALUE,
            ),
        )
        val out = File(context.cacheDir, "kb-${System.nanoTime()}").apply { mkdirs() }
        BackupZip.extract(summary.packageFile, out)
        // The device: its own state, its own copy of the files.
        File(context.filesDir, "minis-sessions").deleteRecursively()
        seed(device, c.getJSONObject("local"))
        val sessions = c.getJSONObject("local").optJSONArray("sessions") ?: JSONArray()
        for (i in 0 until sessions.length()) {
            val f = File(context.filesDir, "minis-sessions/${sessions.getJSONObject(i).getString("id")}/attachments/p1.png")
            f.parentFile!!.mkdirs(); f.writeText("local bytes")
        }
        val per = c.getJSONObject("options").getJSONObject("perItem")
        val perItem = per.keys().asSequence().associateWith { BackupImporter.ItemMode.fromWire(per.getString(it)) }
        return BackupImporter(context, device)
            .import(out, BackupImporter.Options(categories = setOf(BackupCategory.CHATS), perItem = perItem))
            .categories.single()
    }

    private fun kind(m: MessageEntity): String {
        val parts = JSONArray(m.partsJson)
        val types = (0 until parts.length()).map { parts.getJSONObject(it).getString("type") }
        return when {
            "toolUse" in types -> "toolUse"
            "toolResult" in types -> "toolResult"
            "mediaRef" in types -> "${m.role}Text+media"
            else -> "${m.role}Text"
        }
    }

    @Test
    fun `keep both restores a copy beside the existing chat`() = runBlocking {
        val c = case("keep_both_existing_session")
        val expect = c.getJSONObject("expect")
        val report = run(c)
        val dao = device.chatDao()

        // The local chat is untouched.
        val local = expect.getJSONObject("localUnchanged")
        assertEquals(local.getString("title"), dao.getSession("S1")!!.title)
        assertEquals(listOf("L1"), dao.loadMessages("S1").map { it.id })
        assertEquals("local bytes", File(context.filesDir, "minis-sessions/S1/attachments/p1.png").readText())
        assertNull(dao.getSession("S1")!!.lineage)

        // The copy.
        assertEquals(1, report.keptBoth.size)
        val n = report.keptBoth.single().newId
        assertEquals("S1", report.keptBoth.single().id)
        val copy = dao.getSession(n)!!
        val want = expect.getJSONObject("copy")
        assertEquals(want.getJSONObject("titleSuffix").getString("en"), copy.title)
        assertEquals(ms(want.getString("updatedAt")), copy.updatedAt)
        assertEquals(JSONObject(want.getJSONObject("lineage").toString()).toString(), JSONObject(copy.lineage!!).toString())

        val msgs = dao.loadMessages(n)
        val kinds = want.getJSONArray("messageKinds")
        assertEquals((0 until kinds.length()).map { kinds.getString(it) }, msgs.map(::kind))
        assertTrue("every message id is new", msgs.none { it.id in setOf("M1", "M2", "M3", "M4") })
        assertEquals(4, msgs.map { it.id }.toSet().size)
        val times = want.getJSONArray("createdAtMs")
        assertEquals((0 until times.length()).map { times.getLong(it) }, msgs.map { it.createdAt })
        val media = JSONArray(msgs[0].partsJson).getJSONObject(1).getJSONObject("value").getString("relativePath")
        assertEquals(want.getString("mediaRelativePath").replace("N/", "$n/"), media)
        assertTrue(msgs[1].partsJson.contains("\"toolu_1\"") && msgs[2].partsJson.contains("\"toolu_1\""))

        val markers = dao.listCompactMarkers(n)
        assertEquals(1, markers.size)
        assertEquals(msgs[1].id, markers.single().lastCompactedMessageId)
        assertEquals(msgs[2].id, markers.single().firstKeptMessageId)
        assertNotEquals("C1", markers.single().id)
        assertEquals("package bytes", File(context.filesDir, "minis-sessions/$n/attachments/p1.png").readText())
    }

    @Test
    fun `keep both of a chat this device does not have is a plain insert`() = runBlocking {
        val c = case("keep_both_absent_session_is_plain_insert")
        val report = run(c)
        val s = device.chatDao().getSession("S2")!!
        assertEquals("New", s.title)
        assertNull(s.lineage)
        assertEquals(listOf("M9"), device.chatDao().loadMessages("S2").map { it.id })
        assertTrue(report.keptBoth.isEmpty())
    }

    @Test
    fun `skip leaves the chat, its messages and files alone`() = runBlocking {
        val c = case("skip_leaves_everything")
        run(c)
        val dao = device.chatDao()
        assertEquals("Mine", dao.getSession("S3")!!.title)
        assertTrue(dao.loadMessages("S3").isEmpty())
        assertEquals(1, dao.listSessions().size)
    }

    @Test
    fun `an unknown mode reads as merge`() {
        assertEquals(BackupImporter.ItemMode.MERGE, BackupImporter.ItemMode.fromWire("replace"))
        assertEquals(BackupImporter.ItemMode.MERGE, BackupImporter.ItemMode.fromWire(null))
        assertEquals(BackupImporter.ItemMode.KEEP_BOTH, BackupImporter.ItemMode.fromWire("keep_both"))
    }

    @Test
    fun `the suffix is localized, with no space before a full-width one`() {
        val want = case("keep_both_existing_session").getJSONObject("expect").getJSONObject("copy").getJSONObject("titleSuffix")
        fun suffix(dir: String): String {
            val xml = File("src/main/res/$dir/strings.xml").readText()
            return Regex("""<string name="restore_keep_both_title_suffix">([^<]+)</string>""").find(xml)!!.groupValues[1]
        }
        assertEquals(want.getString("en"), BackupImporter.keepBothTitle("Trip", suffix("values")))
        assertEquals(want.getString("zh-Hans"), BackupImporter.keepBothTitle("Trip", suffix("values-zh")))
        assertEquals(want.getString("zh-Hant"), BackupImporter.keepBothTitle("Trip", suffix("values-zh-rTW")))
    }

    @Test
    fun `lineage travels as an object, keeps unknown keys, and drops what is not an object`() {
        val c = case("lineage_wire")
        val obj = BackupFormat.json.parseToJsonElement(
            """{"session":{"id":"S","lineage":${c.getJSONObject("backupSessionRecordLineage")}}}""",
        ) as kotlinx.serialization.json.JsonObject
        val text = BackupRecordMapper.lineageText(BackupRecordMapper.run { obj.unwrapNested("session") })!!
        assertEquals(c.getJSONObject("expect").getJSONObject("storedTextParsesTo").toString(), JSONObject(text).toString())
        val bad = BackupFormat.json.parseToJsonElement("""{"id":"S","lineage":"${c.getString("unparsable")}"}""") as kotlinx.serialization.json.JsonObject
        assertNull(BackupRecordMapper.lineageText(bad))

        // Export writes it back as an object; a record without it keeps the local value.
        val row = ChatSessionEntity(id = "S", modelId = "m", createdAt = 1, updatedAt = 1, lineage = text)
        val rec = BackupExporter.sessionRecord(row).jsonObject_session()
        assertTrue(rec["lineage"] is kotlinx.serialization.json.JsonObject)
        val older = BackupFormat.json.parseToJsonElement("""{"session":{"id":"S","updatedAt":"2027-01-15T08:00:00Z"}}""")
            as kotlinx.serialization.json.JsonObject
        val merged = BackupRecordMapper.session(older, row) as BackupRecordMapper.Decoded.Apply
        assertEquals(text, merged.entity.lineage)
    }

    @Test
    fun `media paths outside the session folder stay`() {
        val parts = """[{"type":"mediaRef","value":{"relativePath":"2027/01/15/S1/x.png"}},""" +
            """{"type":"toolResult","value":{"mediaRef":{"relativePath":"S1/a.png"},"snapshot":{"mediaRef":{"relativePath":"S1/b.png"}}}}]"""
        val out = BackupRecordMapper.rebaseMediaPaths(parts, "S1", "N")
        assertTrue(out.contains("\"2027/01/15/S1/x.png\""))
        assertTrue(out.contains("\"N/a.png\"") && out.contains("\"N/b.png\""))
        assertFalse(out.contains("\"S1/a.png\""))
        assertEquals("not json", BackupRecordMapper.rebaseMediaPaths("not json", "S1", "N"))
    }

    private fun kotlinx.serialization.json.JsonElement.jsonObject_session(): kotlinx.serialization.json.JsonObject =
        (this as kotlinx.serialization.json.JsonObject)["session"] as kotlinx.serialization.json.JsonObject
}
