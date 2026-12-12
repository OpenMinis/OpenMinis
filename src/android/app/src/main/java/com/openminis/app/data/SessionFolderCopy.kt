package com.openminis.app.data

import com.openminis.app.logging.AppLogger
import java.io.File
import java.nio.file.Files

/**
 * [FIX-261105-13] (INV-261105-03 F3) A duplicated chat's own copy of the
 * session folder, `<filesDir>/minis-sessions/<id>/` (attachments, offloads,
 * workspace, browser). Before, a duplicate shared nothing on disk: its shell
 * saw an empty /var/minis/attachments and workspace, although the copied
 * messages refer to files there.
 *
 * Same rules as Windows `copy_session_dir` and iOS
 * `SessionForkManager.copySessionFiles`, except that `browser/` is copied:
 * on Android it holds downloads and snapshots the messages refer to, not a
 * WebView profile. Symlinks are skipped (a link can point outside the
 * session). Best effort per file.
 */
object SessionFolderCopy {
    private const val TAG = "SessionFolderCopy"

    private val SESSION_ID = Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

    /** Copies `minis-sessions/<from>` to `minis-sessions/<to>`; returns the files copied. */
    fun copy(filesDir: File, from: String, to: String): Int {
        // A non-UUID id could name something that is not a session folder.
        if (!SESSION_ID.matches(from) || !SESSION_ID.matches(to)) return 0
        val root = File(filesDir, "minis-sessions")
        val source = File(root, from)
        if (!source.isDirectory) return 0
        return copyTree(source, File(root, to))
    }

    internal fun copyTree(source: File, dest: File): Int {
        var copied = 0
        val children = source.listFiles() ?: return 0
        dest.mkdirs()
        for (child in children) {
            if (Files.isSymbolicLink(child.toPath())) continue
            val target = File(dest, child.name)
            if (child.isDirectory) {
                copied += copyTree(child, target)
            } else if (child.isFile) {
                runCatching { child.copyTo(target, overwrite = false) }
                    .onSuccess { copied += 1 }
                    .onFailure { AppLogger.warning(TAG, "copy ${child.name} failed: ${it.javaClass.simpleName}") }
            }
        }
        return copied
    }
}
