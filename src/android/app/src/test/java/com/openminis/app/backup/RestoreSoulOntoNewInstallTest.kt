package com.openminis.app.backup

import androidx.room.Room
import com.openminis.app.agent.SoulStore
import com.openminis.app.data.db.AppDatabase
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [PAR-261112-01] iOS 7ac75e8aa (FIX-261112-02): after a restore onto a new
 * install everything came back except the Soul - the assistant was "Minis"
 * again. On iOS the cause was a "keep the newer local file" rule that read
 * the default SOUL.md, written at first launch, as an edit made here.
 *
 * Android has no such rule: the backup's memory files always replace the
 * local ones, which the first test pins. But the name and icon the chat
 * header draws come from SoulStore.cachedMetadata, which was only re-read at
 * launch, so the restored Soul still showed as "Minis" until the app was
 * restarted - the same thing to the user.
 */
@RunWith(RobolectricTestRunner::class)
class RestoreSoulOntoNewInstallTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private lateinit var db: AppDatabase
    private lateinit var pkg: File

    private val backedUpSoul = """---
name: "Pika"
style: "short and cheerful"
lang: "auto"
---

Always answer as Pika.
"""

    @Before fun setUp() {
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        File(context.filesDir, "minis-global/memory").deleteRecursively()
        // A new install: first launch writes the default Soul, later than any backup.
        SoulStore.ensureExists(context)
        SoulStore.refreshCache(context)
        pkg = File(context.cacheDir, "pkg-soul").apply { deleteRecursively() }
        File(pkg, "data/memory").mkdirs()
        File(pkg, "data/memory/SOUL.md").apply {
            writeText(backedUpSoul)
            setLastModified(System.currentTimeMillis() - 7L * 24 * 3600 * 1000)
        }
        File(pkg, "data/memory/GLOBAL.md").writeText("remember this")
    }

    @After fun tearDown() {
        db.close()
        pkg.deleteRecursively()
        File(context.filesDir, "minis-global/memory").deleteRecursively()
        SoulStore.refreshCache(context)
    }

    @Test fun `the default Soul of a new install is replaced by the older one in the backup`() {
        assertEquals("Minis", SoulStore.load(context)?.metadata?.name)
        val report = BackupImporter(context, db).importMemory(pkg)
        assertEquals(2, report.filesWritten)
        val soul = SoulStore.load(context)!!
        assertEquals("Pika", soul.metadata.name)
        assertEquals("short and cheerful", soul.metadata.style)
        assertTrue(soul.body.contains("Always answer as Pika."))
    }

    @Test fun `the restored Soul is what the chat header shows without a restart`() {
        assertEquals("Minis", SoulStore.cachedMetadata.value.name)
        BackupImporter(context, db).importMemory(pkg)
        assertEquals("Pika", SoulStore.cachedMetadata.value.name)
    }

    @Test fun `a Soul changed on this device is replaced by the backup's too`() {
        SoulStore.fileLocation(context).writeText(backedUpSoul.replace("Pika", "Changed Here"))
        BackupImporter(context, db).importMemory(pkg)
        assertEquals("Pika", SoulStore.load(context)?.metadata?.name)
    }
}
