package com.openminis.app.backup

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.MessageEntity
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FIX-261105-08] (INV-261105-03 F1) A restore must not put an older copy of
 * a message over a newer local one; a newer one still replaces it. Round trip:
 * export, change the device, import the package.
 */
@RunWith(RobolectricTestRunner::class)
class BackupMessageMergeTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private lateinit var db: AppDatabase

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
    }

    @After
    fun tearDown() = db.close()

    private fun text(s: String) = """[{"type":"text","text":"$s"}]"""

    private fun session(id: String, updatedAt: Long) =
        ChatSessionEntity(id = id, title = "t", modelId = "m", createdAt = 1_000, updatedAt = updatedAt)

    private fun message(id: String, sid: String, body: String, order: Int, updatedAt: Long? = null) =
        MessageEntity(
            id = id, sessionId = sid, role = if (order % 2 == 0) "user" else "assistant",
            partsJson = text(body), createdAt = 1_000L + order, sortOrder = order, updatedAt = updatedAt,
        )

    private suspend fun exportPackage(): File {
        val summary = BackupExporter(context, db).export(
            BackupExporter.Options(categories = setOf(BackupCategory.CHATS), includeCredentials = false),
        )
        val out = File(context.cacheDir, "extract-${System.nanoTime()}").apply { mkdirs() }
        BackupZip.extract(summary.packageFile, out)
        return out
    }

    private suspend fun restore(pkg: File) =
        BackupImporter(context, db).import(pkg, BackupImporter.Options(categories = setOf(BackupCategory.CHATS)))

    private suspend fun body(id: String) = db.chatDao().loadMessages("s1").single { it.id == id }.partsJson

    @Test
    fun `a message edited after the backup keeps its newer content (session locally newer)`() = runBlocking {
        val dao = db.chatDao()
        dao.insertSession(session("s1", 2_000))
        dao.insertMessage(message("m0", "s1", "question", 0))
        dao.insertMessage(message("m1", "s1", "old answer", 1))
        val pkg = exportPackage()

        // After the backup: the answer row is rewritten in place (rerun trims
        // its parts, updateMessageParts bumps updated_at) and the session moves on.
        dao.updateMessageParts("m1", text("new answer"), updatedAt = 9_000)
        dao.touchSession("s1", 9_000)

        val r = restore(pkg).categories.single()
        assertEquals(text("new answer"), body("m1"))
        assertEquals(text("question"), body("m0"))
        assertEquals("both messages kept as up to date", listOf(0, 0, 3), listOf(r.imported, r.updated, r.skipped))
        assertEquals(2, r.declaredAccounted)
    }

    @Test
    fun `a message changed in the package after this device's copy replaces it`() = runBlocking {
        val dao = db.chatDao()
        dao.insertSession(session("s1", 2_000))
        dao.insertMessage(message("m1", "s1", "from package", 1))
        val pkg = exportPackage()
        // This device holds an older row with the same id.
        dao.insertMessage(message("m1", "s1", "stale local", 1, updatedAt = 500).copy(createdAt = 500))

        val r = restore(pkg).categories.single()
        assertEquals(text("from package"), body("m1"))
        assertEquals(1, r.updated)
    }

    @Test
    fun `restoring the same package twice changes nothing the second time`() = runBlocking {
        val dao = db.chatDao()
        dao.insertSession(session("s1", 2_000))
        dao.insertMessage(message("m0", "s1", "question", 0))
        dao.insertMessage(message("m1", "s1", "answer", 1, updatedAt = null))
        val pkg = exportPackage()
        restore(pkg)
        val second = restore(pkg).categories.single()
        assertEquals(listOf(0, 0), listOf(second.imported, second.updated))
        assertEquals(2, second.declaredAccounted)
        assertEquals(listOf("m0", "m1"), dao.loadMessages("s1").map { it.id })
    }

    @Test
    fun `messages of a session new to this device are all inserted`() = runBlocking {
        val dao = db.chatDao()
        dao.insertSession(session("s1", 2_000))
        dao.insertMessage(message("m0", "s1", "question", 0))
        dao.insertMessage(message("m1", "s1", "answer", 1))
        val pkg = exportPackage()
        dao.deleteMessages("s1"); dao.deleteSession("s1")

        val r = restore(pkg).categories.single()
        assertEquals(listOf("m0", "m1"), dao.loadMessages("s1").map { it.id })
        assertEquals("1 session + 2 messages", 3, r.imported)
    }

    // [FIX-261105-12] (INV-261105-03 N1) insertSession is REPLACE, and messages
    // and compact markers cascade on delete: a newer package session used to
    // remove every one this device had. The importer now UPDATEs the row.
    @Test
    fun `a backup whose session is newer does not delete messages only this device has`() = runBlocking {
        val dao = db.chatDao()
        dao.insertSession(session("s1", 5_000))
        dao.insertMessage(message("m0", "s1", "question", 0))
        val pkg = exportPackage()

        // This device: an older session row, but one message the package lacks
        // (e.g. the package came from the other device of a relay pair).
        dao.touchSession("s1", 3_000)
        dao.insertMessage(message("local-only", "s1", "only here", 1, updatedAt = 3_000))

        restore(pkg)
        val ids = dao.loadMessages("s1").map { it.id }
        assertEquals(listOf("m0", "local-only"), ids)
    }

    @Test
    fun `a newer package session keeps this device's compact markers`() = runBlocking {
        val dao = db.chatDao()
        dao.insertSession(session("s1", 5_000))
        dao.insertMessage(message("m0", "s1", "question", 0))
        val pkg = exportPackage()
        dao.touchSession("s1", 3_000)
        dao.insertMessage(message("m1", "s1", "answer", 1, updatedAt = 3_000))
        dao.insertCompactMarker(
            com.openminis.app.data.db.CompactMarkerEntity(
                id = "c-local", sessionId = "s1", summary = "s", firstKeptSortOrder = Int.MAX_VALUE,
                compactedCount = 1, createdAt = 3_000, lastCompactedMessageId = "m0", firstKeptMessageId = "m1", version = 2,
            ),
        )

        val r = restore(pkg).categories.single()
        assertEquals(listOf("c-local"), dao.listCompactMarkers("s1").map { it.id })
        assertEquals(listOf("m0", "m1"), dao.loadMessages("s1").map { it.id })
        assertEquals("the package's newer row was applied", 5_000L, dao.getSession("s1")!!.updatedAt)
        assertEquals(1, r.updated)
    }

    @Test
    fun `a locally newer session keeps its own fields and messages`() = runBlocking {
        val dao = db.chatDao()
        dao.insertSession(session("s1", 2_000))
        dao.insertMessage(message("m0", "s1", "question", 0))
        val pkg = exportPackage()
        dao.updateSessionTitle("s1", "renamed here", 9_000)
        dao.insertMessage(message("local-only", "s1", "only here", 1, updatedAt = 9_000))

        restore(pkg)
        val s = dao.getSession("s1")!!
        assertEquals("renamed here", s.title)
        assertEquals(9_000L, s.updatedAt)
        assertEquals(listOf("m0", "local-only"), dao.loadMessages("s1").map { it.id })
    }

    @Test
    fun `the importer never writes an existing session row with REPLACE`() {
        val src = com.openminis.app.ProductionSources.read("backup/BackupImporter.kt")
        assertEquals(
            "existing rows go through updateSessionRow",
            1, Regex("""if \(d\.isNew\) dao\.insertSession\(d\.entity\) else dao\.updateSessionRow\(d\.entity\)""").findAll(src).count(),
        )
        // The only other insertSession is the keep_both copy, under a new id.
        assertEquals(2, Regex("""dao\.insertSession\(""").findAll(src).count())
    }
}
