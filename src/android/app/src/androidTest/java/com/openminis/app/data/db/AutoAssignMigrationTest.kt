package com.openminis.app.data.db

import androidx.room.testing.MigrationTestHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * [FEAT-261104-02] 15 -> 16 adds `folders.auto_assign` and
 * `sessions.folder_source`; 16 -> 15 is a no-op that keeps them. Mirrors
 * ChildSessionMigrationTest. NOTE: connectedAndroidTest UNINSTALLS the app
 * under test — run only on a device whose data is disposable.
 */
@RunWith(AndroidJUnit4::class)
class AutoAssignMigrationTest {
    private val dbName = "auto-assign-migration-test"

    @get:Rule
    val helper = MigrationTestHelper(
        InstrumentationRegistry.getInstrumentation(),
        AppDatabase::class.java,
        emptyList(),
        FrameworkSQLiteOpenHelperFactory(),
    )

    @Test
    fun upgrade15to16_existingRowsReadNull() {
        helper.createDatabase(dbName, 15).use { db ->
            db.execSQL("INSERT INTO folders (id, name, origin, sort_index, created_at, updated_at) VALUES ('f1', 'Work', 'manual', 0, 1, 1)")
            db.execSQL(
                "INSERT INTO sessions (id, title, model_id, created_at, updated_at, memory_enabled, edit_count, folder_id) " +
                    "VALUES ('s1', 'Old', 'm', 1, 1, 1, 0, 'f1')",
            )
        }
        helper.runMigrationsAndValidate(dbName, 16, true, AppDatabase.MIGRATION_15_16).use { db ->
            db.query("SELECT auto_assign FROM folders WHERE id='f1'").use { c ->
                assertTrue(c.moveToFirst()); assertTrue(c.isNull(0))
            }
            db.query("SELECT folder_id, folder_source FROM sessions WHERE id='s1'").use { c ->
                assertTrue(c.moveToFirst()); assertEquals("f1", c.getString(0)); assertTrue(c.isNull(1))
            }
        }
    }

    @Test
    fun downgrade16to15_keepsColumnsAndValues() {
        helper.createDatabase(dbName, 16).use { db ->
            db.execSQL("INSERT INTO folders (id, name, origin, sort_index, created_at, updated_at, auto_assign) VALUES ('f1', 'Work', 'manual', 0, 1, 1, 1)")
            db.execSQL(
                "INSERT INTO sessions (id, title, model_id, created_at, updated_at, memory_enabled, edit_count, folder_id, folder_source) " +
                    "VALUES ('s1', 'T', 'm', 1, 1, 1, 0, 'f1', 'auto')",
            )
        }
        helper.runMigrationsAndValidate(dbName, 15, true, AppDatabase.MIGRATION_16_15).use { db ->
            db.query("SELECT auto_assign FROM folders WHERE id='f1'").use { c ->
                assertTrue(c.moveToFirst()); assertEquals(1, c.getInt(0))
            }
            db.query("SELECT folder_source FROM sessions WHERE id='s1'").use { c ->
                assertTrue(c.moveToFirst()); assertEquals("auto", c.getString(0))
            }
            db.query("PRAGMA integrity_check").use { c -> assertTrue(c.moveToFirst()); assertEquals("ok", c.getString(0)) }
        }
    }
}
