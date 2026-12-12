package com.openminis.app.backup

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [T-android-backup-history-loader] Source-level guard, in the same spirit as
 * `GroupResolveCredentialFilterTest`: pin the property that makes the fix hold,
 * cheaply, from a plain JVM unit test.
 *
 * `BackupHistory` marks the region reachable from the UI thread with two
 * `MAIN-THREAD PATH` sentinels. Everything a Compose composition or a click
 * handler can get to lives between them, and NOTHING there may open the store:
 * no `readText`, no `File(...)`, no `decodeFromString`, no rename, no `mkdirs`.
 * A behavioural test can only prove today's call sites are clean; this one fails
 * the moment somebody puts a disk call back on that path — which is exactly how
 * the ANR got in the first time: `get()` -> `reconcileInterrupted()` ->
 * `records()` -> `readText` + `decodeFromString`, on the caller's thread, and
 * every caller on that path was the UI thread.
 *
 * Comments are stripped before the check, so prose about `readText` is fine.
 */
class BackupHistoryLoaderGuardTest {

    private val source: File = listOf(
        "src/main/java/com/openminis/app/backup/BackupHistory.kt",
        "app/src/main/java/com/openminis/app/backup/BackupHistory.kt",
    ).map(::File).firstOrNull { it.isFile }
        ?: throw AssertionError(
            "BackupHistory.kt not found; unit tests run with the module dir as " +
                "the working directory, so src/main/java/... should resolve",
        )

    private fun stripComments(text: String): String =
        text.lines().joinToString("\n") { line ->
            val i = line.indexOf("//")
            if (i >= 0) line.substring(0, i) else line
        }

    private fun uiThreadRegion(): String {
        val text = source.readText()
        val start = text.indexOf("MAIN-THREAD PATH - START")
        val end = text.indexOf("MAIN-THREAD PATH - END")
        assertTrue("MAIN-THREAD PATH - START sentinel missing", start >= 0)
        assertTrue("MAIN-THREAD PATH - END sentinel missing", end > start)
        return stripComments(text.substring(start, end))
    }

    @Test
    fun `the UI-thread path of BackupHistory touches no disk`() {
        val region = uiThreadRegion()
        val forbidden = listOf(
            "readText",
            "writeText",
            "decodeFromString",
            "encodeToString",
            "FileOutputStream",
            "Files.",
            "mkdirs",
            "renameTo",
            "storeFile",
            "File(",
        )
        for (token in forbidden) {
            assertFalse(
                "`$token` is on BackupHistory's UI-thread path — that is the ANR. " +
                    "Move it below the MAIN-THREAD PATH - END sentinel and run it on " +
                    "`loader` / `writer` instead.",
                region.contains(token),
            )
        }
    }

    @Test
    fun `the UI-thread path still contains the entry points it is meant to guard`() {
        // Guards the guard: if the sentinels drifted past the code they cover,
        // the test above would pass on an empty region.
        val region = uiThreadRegion()
        assertTrue("records() must be inside the guarded region", region.contains("fun records()"))
        assertTrue("ensureLoaded() must be inside", region.contains("fun ensureLoaded()"))
        assertTrue("the deferred-mutation path must be inside", region.contains("deferUntilLoaded"))
        // The one blocking call inside the region — waiting for the load — must
        // sit BEHIND the isMainThread() branch, or it is the hang again.
        val records = region.substringAfter("fun records()").substringBefore("fun ensureLoaded")
        val mainCheck = records.indexOf("isMainThread()")
        val wait = records.indexOf("loadNow()")
        assertTrue("records() must ask isMainThread() first", mainCheck >= 0)
        assertTrue("records() must not wait for the load before that branch", wait > mainCheck)
    }

    @Test
    fun `get() does not reconcile on the caller's thread`() {
        val text = stripComments(source.readText())
        val get = text.substringAfter("fun get(context: Context): BackupHistory")
        val body = get.substringBefore("\n    }") // end of the companion object
        assertTrue("get() should warm the load", body.contains("ensureLoaded()"))
        assertFalse(
            "get() must not reconcile inline — that is the read that ran on the " +
                "UI thread the first time the history was touched",
            body.contains("reconcileInterrupted("),
        )
        assertFalse("get() must not call records()", body.contains("records()"))
    }
}
