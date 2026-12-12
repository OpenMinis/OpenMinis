package com.openminis.app.backup.remote

/**
 * [PAR-261112-01] Backends whose backup folder is part of the address the
 * user types, not a separate setting picked in a folder browser (port of iOS
 * BackupURLFolderRule, 5d757f77b).
 *
 * WebDAV only. Its URL already ends in a path, and the folder browser showed
 * that path as "/" - a user who had put the folder in the URL was asked to
 * pick a folder again, starting from "/". And a URL edited later was tested
 * by listing the old, separately stored folder under the new address, which
 * failed unless that folder was "/", so the edit could not be saved.
 */
object BackupUrlFolderRule {

    /** Whether this rclone backend keeps the backup folder in its URL. */
    fun applies(backend: String?): Boolean = backend == "webdav"

    /**
     * The separately stored folder an edited connection is saved with: empty
     * for a backend whose folder is in the URL, null (leave it alone) for
     * every other backend.
     */
    fun folderAfterConnectionEdit(backend: String?): String? = if (applies(backend)) "" else null

    /**
     * [url] with a separately stored [folder] appended, for a remote saved
     * before the folder moved into the URL. Each path component is
     * percent-encoded; an empty folder returns the URL unchanged.
     */
    fun url(url: String, folder: String): String {
        val parts = folder.split('/').filter { it.isNotEmpty() }
        if (parts.isEmpty()) return url
        val base = url.trim(' ').trimEnd('/')
        return base + "/" + parts.joinToString("/") { encodeComponent(it) }
    }

    /**
     * Whether an rclone error says the folder itself is missing (as opposed
     * to a wrong address or wrong credentials).
     */
    fun isMissingFolder(message: String): Boolean {
        val m = message.lowercase()
        return m.contains("directory not found") || (m.contains("not found") && m.contains("404"))
    }

    /**
     * How to create the folder [url] points at: pairs of (an address above
     * it, the folder path below that address), nearest address first.
     *
     * rclone's WebDAV backend cannot create its own root - a mkdir of "" on
     * a remote whose URL is the missing folder does nothing - so the folder
     * is made as a child of an address that exists. Trying the nearest first
     * keeps the usual case to one request; the deeper pairs cover a URL with
     * several missing levels (rclone creates the levels in between). The
     * folder path is percent-decoded, because rclone encodes it again.
     * Empty when the URL has no folder to create.
     */
    fun creationPlans(url: String): List<Pair<String, String>> {
        val trimmed = url.trim().trimEnd('/')
        val schemeEnd = trimmed.indexOf("://")
        if (schemeEnd <= 0) return emptyList()
        val pathStart = trimmed.indexOf('/', schemeEnd + 3)
        if (pathStart < 0) return emptyList()
        val origin = trimmed.substring(0, pathStart)
        val segments = trimmed.substring(pathStart + 1).split('/').filter { it.isNotEmpty() }
        return (segments.size - 1 downTo 0).map { keep ->
            val above = if (keep == 0) origin else origin + "/" + segments.take(keep).joinToString("/")
            above to segments.drop(keep).joinToString("/") { decodeComponent(it) }
        }
    }

    private fun decodeComponent(s: String): String =
        runCatching { java.net.URLDecoder.decode(s.replace("+", "%2B"), "UTF-8") }.getOrDefault(s)

    // What a URL path component may carry unescaped, minus the characters
    // that would end the component or start an escape ("/", ";", "?", "%").
    private const val UNESCAPED = "!$&'()*+,-.:=@_~"

    private fun encodeComponent(s: String): String = buildString {
        for (b in s.toByteArray(Charsets.UTF_8)) {
            val c = (b.toInt() and 0xFF).toChar()
            if (c.code < 0x80 && (c.isLetterOrDigit() || c in UNESCAPED)) append(c)
            else append('%').append("%02X".format(b.toInt() and 0xFF))
        }
    }
}
