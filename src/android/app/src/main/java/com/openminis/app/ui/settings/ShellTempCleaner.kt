package com.openminis.app.ui.settings

import android.content.Context
import com.openminis.app.data.session.SessionStorage
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.attribute.BasicFileAttributes

/**
 * [PAR-261028-05] "Clear Temporary Files" on Settings > Storage: empties the
 * Shell Container's /tmp. Port of iOS T-storage-clear-temp (FEAT-261027-09).
 *
 * Shell programs leave files in the guest's /tmp that nothing ever removes;
 * the Storage page counted them inside "Shell Container", where they could not
 * be seen or cleared. On Android the guest's /tmp is a plain host directory
 * under the rootfs (PRoot binds nothing over it), so it is cleared from the
 * host - unlike iOS, where it has to run inside the guest for fakefs.
 *
 * What is kept: sockets, FIFOs and devices (a running program's endpoints),
 * anything changed in the last [KEEP_RECENT_MS] (a running command may still
 * be writing or about to read it - the host cannot see the guest's open
 * files), directories that are not empty afterwards, and /tmp itself.
 * Symlinks are removed as links, never followed.
 */
internal object ShellTempCleaner {
    const val KEEP_RECENT_MS = 10 * 60 * 1000L

    data class Result(val freedBytes: Long, val keptCount: Int, val failedCount: Int)

    fun tmpDir(context: Context): File = File(context.filesDir, "alpine-rootfs/tmp")

    fun size(dir: File): Long = if (dir.isDirectory) SessionStorage.directorySize(dir) else 0L

    fun clear(dir: File, nowMs: Long = System.currentTimeMillis()): Result {
        if (!dir.isDirectory) return Result(0L, 0, 0)
        val acc = Acc()
        dir.listFiles()?.forEach { clearEntry(it.toPath(), nowMs, acc) }
        return Result(acc.freed, acc.kept, acc.failed)
    }

    private class Acc { var freed = 0L; var kept = 0; var failed = 0 }

    /** Returns whether [path] is gone afterwards. */
    private fun clearEntry(path: Path, nowMs: Long, acc: Acc): Boolean {
        val attrs = try {
            Files.readAttributes(path, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
        } catch (_: IOException) {
            acc.failed++
            return false
        }
        val recent = nowMs - attrs.lastModifiedTime().toMillis() < KEEP_RECENT_MS
        return when {
            attrs.isDirectory -> {
                var allGone = true
                path.toFile().listFiles()?.forEach { if (!clearEntry(it.toPath(), nowMs, acc)) allGone = false }
                // Only an empty directory goes; its own mtime just changed with
                // the deletions, so recency is not asked of it.
                allGone && delete(path, 0L, acc)
            }
            attrs.isRegularFile || attrs.isSymbolicLink -> {
                if (recent) {
                    acc.kept++
                    false
                } else {
                    delete(path, if (attrs.isRegularFile) attrs.size() else 0L, acc)
                }
            }
            // Socket, FIFO or device: a running program's endpoint.
            else -> {
                acc.kept++
                false
            }
        }
    }

    private fun delete(path: Path, bytes: Long, acc: Acc): Boolean = try {
        Files.delete(path)
        acc.freed += bytes
        true
    } catch (_: IOException) {
        acc.failed++
        false
    }
}
