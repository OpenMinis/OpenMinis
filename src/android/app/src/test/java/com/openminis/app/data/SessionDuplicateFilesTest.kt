package com.openminis.app.data

import androidx.room.Room
import com.openminis.app.ProductionSources
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.ChatRepository
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FIX-261105-13] (INV-261105-03 F3) A duplicated chat gets its own copy of
 * the session directory (`minis-sessions/<id>/{attachments,offloads,workspace,
 * browser}`): the copied messages point at those files through the
 * per-session mounts. Was the INV-261105-03 repro.
 */
@RunWith(RobolectricTestRunner::class)
class SessionDuplicateFilesTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository
    private lateinit var filesDir: File

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
        filesDir = File(context.cacheDir, "fork-${System.nanoTime()}").apply { mkdirs() }
    }

    @After
    fun tearDown() {
        db.close()
        filesDir.deleteRecursively()
    }

    @Test
    fun `the duplicate gets the source's session files`() = runBlocking {
        val src = repo.createSession(modelId = "m", title = "src")
        repo.appendMessage(
            sessionId = src.id, role = "user",
            partsJson = """[{"type":"text","value":"see /var/minis/attachments/uploads/a.txt"},""" +
                """{"type":"mediaRef","value":{"id":"P","relativePath":"${src.id}/browser/p.png","mimeType":"image/png"}},""" +
                """{"type":"mediaRef","value":{"id":"Q","relativePath":"2026/11/05/${src.id}/q.png","mimeType":"image/png"}}]""",
        )
        val upload = File(filesDir, "minis-sessions/${src.id}/attachments/uploads/a.txt")
        upload.parentFile!!.mkdirs(); upload.writeText("hello")
        val work = File(filesDir, "minis-sessions/${src.id}/workspace/notes.md")
        work.parentFile!!.mkdirs(); work.writeText("# notes")
        val snap = File(filesDir, "minis-sessions/${src.id}/browser/p.png")
        snap.parentFile!!.mkdirs(); snap.writeText("png")
        java.nio.file.Files.createSymbolicLink(File(work.parentFile, "out").toPath(), filesDir.toPath())

        val newId = SessionForkManager(repo, null, filesDir).duplicateSession(src.id)
        assertNotNull(newId)
        val copyRoot = File(filesDir, "minis-sessions/$newId")
        assertTrue("upload copied", File(copyRoot, "attachments/uploads/a.txt").isFile)
        assertTrue("workspace copied", File(copyRoot, "workspace/notes.md").isFile)
        assertTrue("browser copied", File(copyRoot, "browser/p.png").isFile)
        assertFalse("symlink not copied", File(copyRoot, "workspace/out").exists())

        val parts = repo.loadMessages(newId!!).single().partsJson
        assertTrue(parts, parts.contains("\"$newId/browser/p.png\""))
        assertTrue("dated media layout stays", parts.contains("\"2026/11/05/${src.id}/q.png\""))

        // The copy no longer depends on the source's folder. (The link goes
        // first: deleteRecursively would follow it into filesDir.)
        java.nio.file.Files.delete(File(work.parentFile, "out").toPath())
        File(filesDir, "minis-sessions/${src.id}").deleteRecursively()
        assertTrue(File(copyRoot, "attachments/uploads/a.txt").isFile)
    }

    @Test
    fun `a non-session id copies nothing`() {
        File(filesDir, "minis-sessions/memory").apply { mkdirs(); File(this, "x").writeText("x") }
        assertEquals(0, SessionFolderCopy.copy(filesDir, "memory", java.util.UUID.randomUUID().toString()))
    }

    @Test
    fun `the list's Duplicate action copies the folder and rebases media too`() {
        // The UI path is SessionListViewModel.duplicateSession, a second copy
        // loop next to SessionForkManager's.
        val vm = ProductionSources.read("ui/sessions/SessionListViewModel.kt")
        val body = vm.substringAfter("fun duplicateSession(id: String) {").substringBefore("\n    }\n")
        assertTrue(body.contains("SessionFolderCopy.copy(context.filesDir, id, newSession.id)"))
        assertTrue(body.contains("rebaseMediaPaths(msg.partsJson, id, newSession.id)"))
        assertTrue("before the messages", body.indexOf("SessionFolderCopy.copy") < body.indexOf("chatRepository.appendMessage("))
    }
}
