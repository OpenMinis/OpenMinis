package com.openminis.app.tools

import com.openminis.app.data.repository.MemoryRepository
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * [FIX-261124-04] memory_write rewrites the whole daily log (newest entry
 * first). Twenty calls of one turn keep all twenty entries, and a file_edit
 * of the same log at the same time lands too.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class MemoryWriteParallelTest {

    @Test fun `parallel memory writes keep every entry`() {
        val dir = Files.createTempDirectory("TEST-ZZ-memory").toFile()
        try {
            val repo = MemoryRepository(dir)
            repo.writeMemory("seed-entry")
            val log = dir.listFiles()!!.single { it.name.endsWith(".md") }
            val callers = Executors.newFixedThreadPool(21)
            val start = CountDownLatch(1)
            val writes = (0 until 20).map { i ->
                callers.submit<String> { start.await(); repo.writeMemory("TEST-ZZ entry $i") }
            }
            val edit = callers.submit<ToolExecutionResult> {
                start.await()
                FileEditTool.runEdit(log, "/var/minis/memory/${log.name}", "seed-entry", "seed-edited", false, "t")
            }
            start.countDown()
            writes.forEach { assertTrue(it.get(30, TimeUnit.SECONDS).startsWith("Memory saved")) }
            assertTrue(edit.get(30, TimeUnit.SECONDS).success)
            callers.shutdown()
            val text = log.readText()
            (0 until 20).forEach { assertTrue("entry $it", text.contains("TEST-ZZ entry $it\n")) }
            assertTrue(text.contains("seed-edited"))
            assertEquals(21, Regex("<!-- ").findAll(text).count())
        } finally {
            dir.deleteRecursively()
        }
    }
}
