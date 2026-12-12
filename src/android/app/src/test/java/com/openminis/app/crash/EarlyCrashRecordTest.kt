package com.openminis.app.crash

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.util.TimeZone

/** GH #426: crash-file time stamps say their offset; the early record is written and counted once. */
class EarlyCrashRecordTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test
    fun stampsCarryTheOffsetAndKeepTheSortablePrefix() {
        val saved = TimeZone.getDefault()
        try {
            TimeZone.setDefault(TimeZone.getTimeZone("Asia/Shanghai"))
            val t = 1_761_642_142_000L // 2025-10-28T09:02:22Z
            assertEquals("2025-10-28_17-02-22+0800", CrashStamp.file(t))
            assertEquals("2025-10-28T17:02:22+08:00", CrashStamp.iso(t))
            assertEquals("2025-10-28T17:02:22+08:00 (epoch 1761642142)", CrashStamp.timeLine(t))
            TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
            assertEquals("2025-10-28_09-02-22+0000", CrashStamp.file(t))
            assertEquals("2025-10-28T09:02:22Z", CrashStamp.iso(t))
        } finally {
            TimeZone.setDefault(saved)
        }
    }

    @Test
    fun earlyRecordHoldsTheExceptionAndCauseOnTheCrashingThread() {
        val dir = tmp.newFolder("logs")
        val error = IllegalStateException("outer", OutOfMemoryError("pthread_create (1040KB stack) failed: Try again"))
        EarlyCrashRecord.write(dir, Thread.currentThread(), error)
        val files = dir.listFiles()!!.toList()
        assertEquals(1, files.size)
        val f = files[0]
        assertTrue(f.name, f.name.startsWith("crash-") && f.name.endsWith(EarlyCrashRecord.SUFFIX))
        val text = f.readText()
        assertTrue(text, text.contains("java.lang.IllegalStateException: outer"))
        assertTrue(text, text.contains("Caused by: java.lang.OutOfMemoryError: pthread_create"))
        assertTrue(text, text.contains("Thread: " + Thread.currentThread().name))
        assertTrue(text, text.contains("Resources: maps="))
        assertTrue(text, Regex("Time: \\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(Z|[+-]\\d{2}:\\d{2}) \\(epoch \\d+\\)").containsMatchIn(text))
    }

    @Test
    fun writeNeverThrowsEvenWhenTheDirectoryCannotBeUsed() {
        val notADir = tmp.newFile("plain-file")
        EarlyCrashRecord.write(notADir, Thread.currentThread(), RuntimeException("x"))
    }

    @Test
    fun anEarlyRecordCountsOnlyWithoutAFullReportBesideIt() {
        val dir = tmp.newFolder("logs2")
        val base = 1_761_642_142_000L
        fun file(name: String, at: Long) = java.io.File(dir, name).apply { writeText("x"); setLastModified(at) }
        val early1 = file("crash-2025-10-28_17-02-22+0800-early.log", base)
        val full1 = file("crash-2025-10-28_17-02-23+0800.log", base + 3_000)
        val early2 = file("crash-2025-10-28_18-00-00+0800-early.log", base + 3_600_000)
        val native = file("native-crash-2025-10-28_19-00-00+0800.log", base + 7_200_000)
        val kept = CrashFrequencyDetector.withoutCoveredEarlyRecords(arrayOf(early1, full1, early2, native)).map { it.name }.toSet()
        assertFalse("covered early record dropped", early1.name in kept)
        assertTrue(full1.name in kept)
        assertTrue("early record without a report counts", early2.name in kept)
        assertTrue(native.name in kept)
    }
}
