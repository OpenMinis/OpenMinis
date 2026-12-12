package com.openminis.app.data.db

import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import com.openminis.app.backup.BackupExporter
import com.openminis.app.backup.BackupRecordMapper
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FEAT-261113-06] 17 -> 18 adds `sessions.category_source`; 18 -> 17 is a
 * no-op that keeps it. Built from the committed 17.json, like
 * LineageMigrationTest. Also the backup record: the field's wire name is
 * `categorySource`, and a package without it does not erase this device's.
 */
@RunWith(RobolectricTestRunner::class)
class CategorySourceMigrationTest {

    private val schemaDir = File("schemas/com.openminis.app.data.db.AppDatabase")

    private fun createFromSchema(file: File, version: Int): SupportSQLiteDatabase {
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
    fun `upgrading from 17 - old icons have no source, old sub agent sessions become agent, the downgrade keeps it all`() = runBlocking {
        val file = File(RuntimeEnvironment.getApplication().cacheDir, "category-source-mig.db").also { it.delete() }
        createFromSchema(file, 17).use { old ->
            val insert = "INSERT INTO sessions (id, title, model_id, created_at, updated_at, memory_enabled, edit_count, category, parent_session_id) VALUES "
            old.execSQL(insert + "('plain', 'Old', 'm', 1, 1, 1, 0, 'code', NULL)")
            old.execSQL(insert + "('none', 'Old', 'm', 1, 1, 1, 0, NULL, NULL)")
            old.execSQL(insert + "('child', 'Sub', 'm', 1, 1, 1, 0, NULL, 'plain')")
            old.execSQL(insert + "('childPicked', 'Sub', 'm', 1, 1, 1, 0, 'research', 'plain')")
        }
        // Room validates the migrated schema against the entities on open.
        val migrated = Room.databaseBuilder(RuntimeEnvironment.getApplication(), AppDatabase::class.java, file.absolutePath)
            .addMigrations(AppDatabase.MIGRATION_17_18)
            .addCallback(AppDatabase.AGENT_ICON_BACKFILL)
            .allowMainThreadQueries()
            .build()
        try {
            val d = migrated.chatDao()
            assertEquals("code", d.getSession("plain")!!.category)
            assertNull("NULL = chosen before the column existed", d.getSession("plain")!!.categorySource)
            assertNull(d.getSession("none")!!.category)
            assertEquals("agent", d.getSession("child")!!.category)
            assertEquals("rule", d.getSession("child")!!.categorySource)
            assertEquals("an icon already there is not replaced", "research", d.getSession("childPicked")!!.category)
            assertNull(d.getSession("childPicked")!!.categorySource)

            d.saveSessionIcon("none", "bug", 5)
            AppDatabase.MIGRATION_18_17.migrate(migrated.openHelper.writableDatabase)
            assertEquals("manual", d.getSession("none")!!.categorySource)
            assertEquals("rule", d.getSession("child")!!.categorySource)
            migrated.openHelper.writableDatabase.query("PRAGMA integrity_check").use { c ->
                assertTrue(c.moveToFirst()); assertEquals("ok", c.getString(0))
            }
        } finally {
            migrated.close()
            file.delete()
        }
    }

    /**
     * [FIX-261115-10] A database left at version 19 by the removed to-do
     * builds (version 18 plus a `todos` table) opens again on version 18.
     */
    @Test
    fun `a database left at the removed version 19 opens on 18 and keeps its rows and the orphaned table`() = runBlocking {
        val file = File(RuntimeEnvironment.getApplication().cacheDir, "v19-left.db").also { it.delete() }
        createFromSchema(file, 18).use { old ->
            old.execSQL(
                "INSERT INTO sessions (id, title, model_id, created_at, updated_at, memory_enabled, edit_count, category, parent_session_id) " +
                    "VALUES ('kept', 'Old', 'm', 1, 1, 1, 0, 'code', NULL)",
            )
            old.execSQL("CREATE TABLE IF NOT EXISTS todos (id TEXT NOT NULL PRIMARY KEY, title TEXT NOT NULL)")
            old.execSQL("INSERT INTO todos VALUES ('t1', 'left behind')")
            old.version = 19
        }
        assertTrue(DatabaseVersionGuard.isHandledDowngrade(19))
        val opened = Room.databaseBuilder(RuntimeEnvironment.getApplication(), AppDatabase::class.java, file.absolutePath)
            .addMigrations(AppDatabase.MIGRATION_19_18)
            .allowMainThreadQueries()
            .build()
        try {
            assertEquals("code", opened.chatDao().getSession("kept")!!.category)
            val db = opened.openHelper.writableDatabase
            assertEquals(18, db.version)
            db.query("SELECT title FROM todos").use { c ->
                assertTrue(c.moveToFirst()); assertEquals("left behind", c.getString(0))
            }
            db.query("PRAGMA integrity_check").use { c ->
                assertTrue(c.moveToFirst()); assertEquals("ok", c.getString(0))
            }
        } finally {
            opened.close()
            file.delete()
        }
        val src = com.openminis.app.ProductionSources.read("data/db/AppDatabase.kt")
        assertTrue("registered with the builder", src.contains("MIGRATION_19_18,\n                    )"))
    }

    @Test
    fun `the code version, the guard and the registered migrations move together`() {
        assertEquals(18, DatabaseVersionGuard.CODE_DB_VERSION)
        val src = com.openminis.app.ProductionSources.read("data/db/AppDatabase.kt")
        assertTrue(src.contains("version = 18,"))
        assertTrue(src.contains("MIGRATION_17_18, MIGRATION_18_17,"))
        assertTrue("the backfill runs on every open", src.contains(".addCallback(AGENT_ICON_BACKFILL)"))
        assertTrue(File(schemaDir, "18.json").readText().contains("category_source"))
        val guard = com.openminis.app.ProductionSources.read("data/db/DatabaseVersionGuard.kt")
        assertTrue(guard.contains("(onDiskVersion == 18 && CODE_DB_VERSION == 17)"))
    }

    // ── Backup ──────────────────────────────────────────────────────────

    private val base = ChatSessionEntity(id = "s1", title = "T", modelId = "m", createdAt = 1_000, updatedAt = 2_000)

    private fun exported(e: ChatSessionEntity): JsonObject = BackupExporter.sessionRecord(e).jsonObject

    private fun restored(record: JsonObject, existing: ChatSessionEntity?) =
        (BackupRecordMapper.session(record, existing) as BackupRecordMapper.Decoded.Apply).entity

    @Test
    fun `the backup carries categorySource under the iOS name and reads it back`() {
        val rec = exported(base.copy(category = "bug", categorySource = "manual"))
        assertEquals(JsonPrimitive("manual"), rec["session"]!!.jsonObject["categorySource"])
        assertEquals("manual", restored(rec, existing = null).categorySource)
        assertEquals(JsonNull, exported(base.copy(category = "bug"))["session"]!!.jsonObject["categorySource"])
        // No icon, no source - whatever the record says.
        assertNull(restored(exported(base.copy(category = null, categorySource = "manual")), null).categorySource)
    }

    @Test
    fun `a package from a build without the field keeps this device's record for the same icon`() {
        val old = JsonObject(
            mapOf("session" to JsonObject(exported(base.copy(category = "bug", updatedAt = 9_000))["session"]!!.jsonObject - "categorySource")),
        )
        assertFalse(old["session"]!!.jsonObject.containsKey("categorySource"))
        val local = base.copy(category = "bug", categorySource = "manual")
        assertEquals("manual", restored(old, local).categorySource)
        assertNull("another icon: unknown", restored(old, local.copy(category = "code")).categorySource)
        assertNull(restored(old, existing = null).categorySource)
        val unknown = JsonObject(
            mapOf("session" to JsonObject(exported(base.copy(category = "bug", updatedAt = 9_000))["session"]!!.jsonObject + ("categorySource" to JsonPrimitive("weird")))),
        )
        assertNull("a value this build does not know is dropped", restored(unknown, existing = null).categorySource)
    }
}
