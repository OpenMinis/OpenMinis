package com.openminis.app.share

import android.content.Context
import android.net.Uri
import com.openminis.app.logging.AppLogger
import java.io.File

/**
 * [FIX-261121-09] (OpenMinis/OpenMinis#593) Where a file shared into the app
 * waits in the composer, and when it is removed.
 *
 * A shared file used to be copied three times before it was part of a
 * message: the provider's bytes into `filesDir/share_extension/`
 * ([ShareReceiverActivity]), from there into `cacheDir/share_inbound/` when
 * the composer took it (on the main thread), and from there into the
 * session's uploads folder at send. The `share_inbound` copy was then never
 * deleted: every shared file stayed in the cache for good.
 *
 * Now the second step is a rename - both folders are under `filesDir`, the
 * same file system and the same quota project, so no bytes move - and the
 * waiting file is deleted as soon as it is no longer wanted:
 *  - the message's attachments were stored (the uploads copy exists) - also
 *    when one of them could not be stored: the chip is gone either way;
 *  - the user removed the chip.
 * A send that was stopped puts its attachments back in the composer, so
 * nothing is released then.
 *
 * What these two points cannot see - a chat cleared with a chip in it, a
 * queued prompt withdrawn, the process ending with a chip in the composer -
 * is left to [sweepStale]: nothing that refers to a waiting file is stored
 * anywhere (drafts and queued prompts live in memory only), so a file older
 * than [STALE_AFTER_MS] belongs to no composer.
 */
object ShareInbox {
    private const val TAG = "ShareInbox"
    private const val DIR = "share_inbound"

    /** Three days: far beyond any draft that is still in memory. */
    const val STALE_AFTER_MS = 3L * 24 * 60 * 60 * 1000

    fun dir(filesDir: File): File = File(filesDir, DIR)

    /** Where builds before this change kept their copies; only ever swept. */
    fun legacyDir(cacheDir: File): File = File(cacheDir, DIR)

    /**
     * Take [staged] (a file in the share staging folder) into the inbox and
     * return the file the composer keeps, or null when that failed (the
     * staged file is then left where it is).
     *
     * A rename, so a file of any size costs nothing here; this runs on the
     * main thread. Only when the rename is refused (another file system, a
     * quota project boundary: EXDEV) are the bytes copied and the source
     * deleted.
     */
    fun moveIn(staged: File, filesDir: File, uniqueName: String): File? {
        val inbox = dir(filesDir)
        if (!inbox.isDirectory && !inbox.mkdirs() && !inbox.isDirectory) {
            AppLogger.warning(TAG, "cannot create the inbox folder")
            return null
        }
        val dest = File(inbox, uniqueName)
        if (staged.renameTo(dest)) return dest
        return try {
            staged.inputStream().use { input -> dest.outputStream().use { input.copyTo(it, 64 * 1024) } }
            runCatching { staged.delete() }
            AppLogger.info(TAG, "rename refused, copied ${dest.length()} bytes instead")
            dest
        } catch (e: Exception) {
            runCatching { dest.delete() }
            AppLogger.warning(TAG, "could not take ${staged.name} into the inbox: ${e.message}")
            null
        }
    }

    /** The inbox file behind [uri], or null when [uri] is anything else. */
    fun owned(uri: Uri?, filesDir: File, cacheDir: File): File? {
        if (uri == null || uri.scheme != "file") return null
        val file = File(uri.path ?: return null)
        val parent = runCatching { file.canonicalFile.parentFile }.getOrNull() ?: return null
        val roots = listOf(dir(filesDir), legacyDir(cacheDir)).mapNotNull { runCatching { it.canonicalFile }.getOrNull() }
        return if (parent in roots) file else null
    }

    /** Delete the inbox files among [uris]; anything else is not touched. Returns how many were deleted. */
    fun release(uris: Collection<Uri?>, filesDir: File, cacheDir: File): Int {
        var removed = 0
        for (uri in uris) {
            val file = owned(uri, filesDir, cacheDir) ?: continue
            if (file.delete()) removed++
        }
        return removed
    }

    /**
     * Delete inbox files last written more than [STALE_AFTER_MS] ago, in
     * this build's folder and in the old one. Run once per process start,
     * off the main thread. Returns the bytes freed.
     */
    fun sweepStale(filesDir: File, cacheDir: File, nowMs: Long = System.currentTimeMillis()): Long {
        var freed = 0L
        var removed = 0
        for (folder in listOf(dir(filesDir), legacyDir(cacheDir))) {
            val entries = folder.listFiles() ?: continue
            for (f in entries) {
                if (!f.isFile) continue
                val modified = f.lastModified()
                // 0 = the time could not be read: not known to be old, kept.
                if (modified <= 0L || nowMs - modified < STALE_AFTER_MS) continue
                val size = f.length()
                if (f.delete()) { freed += size; removed++ }
            }
        }
        if (removed > 0) AppLogger.info(TAG, "swept $removed stale shared file(s), $freed bytes")
        return freed
    }

    fun dir(context: Context): File = dir(context.filesDir)
}
