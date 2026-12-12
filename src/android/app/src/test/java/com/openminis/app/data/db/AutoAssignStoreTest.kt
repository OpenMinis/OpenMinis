package com.openminis.app.data.db

import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import com.openminis.app.backup.BackupExporter
import com.openminis.app.backup.BackupRecordMapper
import com.openminis.app.data.repository.ChatRepository
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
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
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FEAT-261104-02] Per-group auto-assign and the filing source: the store
 * writes, the 15 -> 16 migration (and its no-op downgrade), and backup.
 */
@RunWith(RobolectricTestRunner::class)
class AutoAssignStoreTest {

    private lateinit var db: AppDatabase
    private lateinit var dao: ChatDao
    private lateinit var repo: ChatRepository

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        dao = db.chatDao()
        repo = ChatRepository(dao)
    }

    @After
    fun tearDown() = db.close()

    private fun session(id: String, at: Long = 1) =
        ChatSessionEntity(id = id, title = "T $id", modelId = "m", createdAt = at, updatedAt = at)

    @Test
    fun `a new group is not auto-assign unless asked`() = runBlocking {
        val plain = repo.createFolder("Plain")
        val auto = repo.createFolder("Auto", autoAssign = true)
        assertFalse(dao.getFolder(plain.id)!!.isAutoAssign)
        assertTrue(dao.getFolder(auto.id)!!.isAutoAssign)
        // NULL (a row from before the column) reads as off.
        assertFalse(FolderEntity(id = "x", name = "x", createdAt = 1, updatedAt = 1).isAutoAssign)
    }

    @Test
    fun `switching auto-assign is a record edit, and a no-op when unchanged`() = runBlocking {
        val f = repo.createFolder("G")
        val before = dao.getFolder(f.id)!!.updatedAt
        repo.setFolderAutoAssign(f.id, false)
        assertEquals(before, dao.getFolder(f.id)!!.updatedAt)
        Thread.sleep(2)
        repo.setFolderAutoAssign(f.id, true)
        val on = dao.getFolder(f.id)!!
        assertTrue(on.isAutoAssign)
        assertTrue(on.updatedAt > before)
    }

    @Test
    fun `auto filing records auto, a deliberate move records manual, ungrouping clears`() = runBlocking {
        val f = repo.createFolder("G", autoAssign = true)
        dao.insertSession(session("a"))
        dao.insertSession(session("m"))
        assertTrue(repo.setFolderIfUnfiled(f.id, "a"))
        repo.setFolderForSessions(f.id, listOf("m"))
        assertEquals(ChatSessionEntity.FOLDER_SOURCE_AUTO, dao.getSession("a")!!.folderSource)
        assertTrue(dao.getSession("a")!!.isAutoFiled)
        assertEquals(ChatSessionEntity.FOLDER_SOURCE_MANUAL, dao.getSession("m")!!.folderSource)
        assertFalse(dao.getSession("m")!!.isAutoFiled)
        // The user moves the auto-filed chat by hand: it becomes manual.
        val g = repo.createFolder("H")
        repo.setFolderForSessions(g.id, listOf("a"))
        assertEquals(g.id, dao.getSession("a")!!.folderId)
        assertEquals(ChatSessionEntity.FOLDER_SOURCE_MANUAL, dao.getSession("a")!!.folderSource)
        // Ungrouping drops the source with the group.
        repo.setFolderForSessions(null, listOf("a"))
        assertNull(dao.getSession("a")!!.folderId)
        assertNull(dao.getSession("a")!!.folderSource)
        // A hand-filed chat is never overridden by an automatic filing.
        assertFalse(repo.setFolderIfUnfiled(g.id, "m"))
        assertEquals(f.id, dao.getSession("m")!!.folderId)
    }

    @Test
    fun `remove takes out only a chat that is still auto-filed in that group`() = runBlocking {
        val f = repo.createFolder("G", autoAssign = true)
        dao.insertSession(session("a"))
        dao.insertSession(session("m"))
        repo.setFolderIfUnfiled(f.id, "a")
        repo.setFolderForSessions(f.id, listOf("m"))
        assertFalse(repo.removeAutoFiled("m", f.id))
        assertEquals(f.id, dao.getSession("m")!!.folderId)
        assertFalse(repo.removeAutoFiled("a", "other-group"))
        assertTrue(repo.removeAutoFiled("a", f.id))
        assertNull(dao.getSession("a")!!.folderId)
        assertNull(dao.getSession("a")!!.folderSource)
    }

    @Test
    fun `dissolving a group clears the source of its members`() = runBlocking {
        val f = repo.createFolder("G", autoAssign = true)
        dao.insertSession(session("a"))
        repo.setFolderIfUnfiled(f.id, "a")
        repo.dissolveFolder(f.id)
        assertNull(dao.getSession("a")!!.folderSource)
    }

    @Test
    fun `the examples query carries the source, hand-filed first`() = runBlocking {
        val f = repo.createFolder("G", autoAssign = true)
        dao.insertSession(session("a", at = 30))
        dao.insertSession(session("m", at = 10))
        repo.setFolderIfUnfiled(f.id, "a")
        repo.setFolderForSessions(f.id, listOf("m"))
        val recent = repo.recentSessionTitlesByFolder()[f.id]!!
        assertEquals(listOf("T m", "T a"), recent.titles)
        assertEquals(30, recent.activity)
    }

    // ── migration 15 -> 16 on a database built from the committed 15.json ──

    private val schemaDir = File("schemas/com.openminis.app.data.db.AppDatabase")

    private fun createFromSchema(file: File, version: Int, name: String): SupportSQLiteDatabase {
        val json = JSONObject(File(schemaDir, "$version.json").readText()).getJSONObject("database")
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            androidx.sqlite.db.SupportSQLiteOpenHelper.Configuration.builder(RuntimeEnvironment.getApplication())
                .name(file.absolutePath)
                .callback(object : androidx.sqlite.db.SupportSQLiteOpenHelper.Callback(version) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        val entities = json.getJSONArray("entities")
                        for (i in 0 until entities.length()) {
                            val e = entities.getJSONObject(i)
                            val table = e.getString("tableName")
                            db.execSQL(e.getString("createSql").replace("\${TABLE_NAME}", table))
                            val idx = e.optJSONArray("indices") ?: continue
                            for (k in 0 until idx.length()) {
                                db.execSQL(idx.getJSONObject(k).getString("createSql").replace("\${TABLE_NAME}", table))
                            }
                        }
                        val setup = json.getJSONArray("setupQueries")
                        for (i in 0 until setup.length()) db.execSQL(setup.getString(i))
                    }

                    override fun onUpgrade(db: SupportSQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
                })
                .build(),
        )
        return helper.writableDatabase
    }

    @Test
    fun `upgrading from 15 keeps every group off and every filing manual`() = runBlocking {
        val file = File(RuntimeEnvironment.getApplication().cacheDir, "autoassign-mig.db").also { it.delete() }
        createFromSchema(file, 15, "mig").use { old ->
            old.execSQL("INSERT INTO folders (id, name, origin, sort_index, created_at, updated_at) VALUES ('f1', 'Work', 'manual', 0, 1, 1)")
            old.execSQL(
                "INSERT INTO sessions (id, title, model_id, created_at, updated_at, memory_enabled, edit_count, folder_id) " +
                    "VALUES ('s1', 'Old', 'm', 1, 1, 1, 0, 'f1')",
            )
        }
        // Room validates the migrated schema against the entities on open.
        val migrated = Room.databaseBuilder(RuntimeEnvironment.getApplication(), AppDatabase::class.java, file.absolutePath)
            // [FIX-261105-10] 16 -> 17 (sessions.lineage) follows on the way up.
            // [FEAT-261113-06] And 17 -> 18 (sessions.category_source).
            .addMigrations(AppDatabase.MIGRATION_15_16, AppDatabase.MIGRATION_16_17, AppDatabase.MIGRATION_17_18)
            .allowMainThreadQueries()
            .build()
        try {
            val d = migrated.chatDao()
            val f = d.getFolder("f1")!!
            assertNull(f.autoAssign)
            assertFalse(f.isAutoAssign)
            val s = d.getSession("s1")!!
            assertEquals("f1", s.folderId)
            assertNull(s.folderSource)
            assertFalse(s.isAutoFiled)
            // The downgrade is a no-op: run it and the new columns still hold their values.
            d.setFolderAutoAssign("f1", true, 2)
            ChatRepository(d).setFolderForSessions(null, listOf("s1"))
            d.setSessionFolderIfUnfiled("s1", "f1", ChatSessionEntity.FOLDER_SOURCE_AUTO)
            AppDatabase.MIGRATION_16_15.migrate(migrated.openHelper.writableDatabase)
            assertTrue(d.getFolder("f1")!!.isAutoAssign)
            assertEquals(ChatSessionEntity.FOLDER_SOURCE_AUTO, d.getSession("s1")!!.folderSource)
            migrated.openHelper.writableDatabase.query("PRAGMA integrity_check").use { c ->
                assertTrue(c.moveToFirst()); assertEquals("ok", c.getString(0))
            }
        } finally {
            migrated.close()
            file.delete()
        }
    }

    @Test
    fun `this build is on schema 16 or later`() {
        // [FIX-261105-10] 17 added sessions.lineage; see LineageMigrationTest.
        assertTrue(DatabaseVersionGuard.CODE_DB_VERSION >= 16)
    }

    // ── backup ──────────────────────────────────────────────────────────────

    @Test
    fun `backup writes autoAssign and folderSource and reads them back`() {
        val f = FolderEntity(id = "f", name = "G", createdAt = 1, updatedAt = 5, autoAssign = true)
        val rec = BackupExporter.folderRecord(f).jsonObject
        assertTrue(rec["autoAssign"]!!.jsonPrimitive.boolean)
        assertFalse(BackupExporter.folderRecord(f.copy(autoAssign = null)).jsonObject["autoAssign"]!!.jsonPrimitive.boolean)
        val back = (BackupRecordMapper.folder(rec, null) as BackupRecordMapper.Decoded.Apply).entity
        assertEquals(true, back.autoAssign)

        val s = session("s").copy(folderId = "f", folderSource = ChatSessionEntity.FOLDER_SOURCE_AUTO, updatedAt = 5)
        val srec = BackupExporter.sessionRecord(s).jsonObject
        assertEquals("auto", srec["session"]!!.jsonObject["folderSource"]!!.jsonPrimitive.content)
        val sback = (BackupRecordMapper.session(srec, null) as BackupRecordMapper.Decoded.Apply).entity
        assertEquals(ChatSessionEntity.FOLDER_SOURCE_AUTO, sback.folderSource)
    }

    @Test
    fun `an older backup without the fields - groups read off, this device's filing source is kept`() {
        val oldFolder = buildJsonObject {
            put("id", JsonPrimitive("f")); put("name", JsonPrimitive("G"))
            put("createdAt", JsonPrimitive("2026-01-01T00:00:00Z")); put("updatedAt", JsonPrimitive("2026-01-02T00:00:00Z"))
        }
        val f = (BackupRecordMapper.folder(oldFolder, null) as BackupRecordMapper.Decoded.Apply).entity
        assertNull(f.autoAssign)
        assertFalse(f.isAutoAssign)

        fun oldSession(folderId: String): JsonObject = Json.parseToJsonElement(
            """{"session":{"id":"s","title":"T","modelId":"m","createdAt":"2026-01-01T00:00:00Z",
               "updatedAt":"2026-01-03T00:00:00Z","folderId":"$folderId"}}""",
        ).jsonObject
        val existing = session("s").copy(folderId = "f", folderSource = ChatSessionEntity.FOLDER_SOURCE_AUTO)
        // Same filing: keep the source this device recorded.
        val same = (BackupRecordMapper.session(oldSession("f"), existing) as BackupRecordMapper.Decoded.Apply).entity
        assertEquals(ChatSessionEntity.FOLDER_SOURCE_AUTO, same.folderSource)
        // Another group: the old source does not apply; absent reads as manual.
        val other = (BackupRecordMapper.session(oldSession("g"), existing) as BackupRecordMapper.Decoded.Apply).entity
        assertNull(other.folderSource)
        assertFalse(other.isAutoFiled)
    }
}
