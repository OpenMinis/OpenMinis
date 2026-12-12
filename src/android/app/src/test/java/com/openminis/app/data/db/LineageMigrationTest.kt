package com.openminis.app.data.db

import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FIX-261105-10] 16 -> 17 adds `sessions.lineage`; 17 -> 16 is a no-op that
 * keeps it. Built from the committed 16.json, like AutoAssignStoreTest.
 */
@RunWith(RobolectricTestRunner::class)
class LineageMigrationTest {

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
    fun `upgrading from 16 reads null lineage, and the downgrade keeps a written one`() = runBlocking {
        val file = File(RuntimeEnvironment.getApplication().cacheDir, "lineage-mig.db").also { it.delete() }
        createFromSchema(file, 16).use { old ->
            old.execSQL(
                "INSERT INTO sessions (id, title, model_id, created_at, updated_at, memory_enabled, edit_count) " +
                    "VALUES ('s1', 'Old', 'm', 1, 1, 1, 0)",
            )
        }
        // Room validates the migrated schema against the entities on open.
        val migrated = Room.databaseBuilder(RuntimeEnvironment.getApplication(), AppDatabase::class.java, file.absolutePath)
            // [FEAT-261113-06] 17 -> 18 (sessions.category_source) follows on the way up.
            .addMigrations(AppDatabase.MIGRATION_16_17, AppDatabase.MIGRATION_17_18)
            .allowMainThreadQueries()
            .build()
        try {
            val d = migrated.chatDao()
            val s = d.getSession("s1")!!
            assertEquals("Old", s.title)
            assertNull(s.lineage)
            val lineage = """{"kind":"keep_both","sourceSessionId":"s0"}"""
            d.insertSession(s.copy(id = "s2", lineage = lineage))
            AppDatabase.MIGRATION_17_16.migrate(migrated.openHelper.writableDatabase)
            assertEquals(lineage, d.getSession("s2")!!.lineage)
            migrated.openHelper.writableDatabase.query("PRAGMA integrity_check").use { c ->
                assertTrue(c.moveToFirst()); assertEquals("ok", c.getString(0))
            }
        } finally {
            migrated.close()
            file.delete()
        }
    }

    // The current schema version is pinned by the test of the newest
    // migration (CategorySourceMigrationTest).
}
