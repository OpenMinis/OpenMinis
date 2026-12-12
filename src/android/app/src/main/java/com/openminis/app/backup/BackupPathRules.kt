package com.openminis.app.backup

import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermission

/**
 * [PAR-261101-06] Rules for what a package's own index says. Port of iOS
 * BackupPath.lexical (4a3e36c19), decodeLines (8579c8c4e) and the mode handling
 * of 1c30c6854. All of it is text the package supplies, so it is checked before
 * anything touches the filesystem, and a refusal says why.
 */
internal object BackupPathRules {

    /** Why a package path is not restored; the text is what the log shows. */
    enum class Rejection(val label: String) {
        EMPTY("empty path"),
        EMPTY_SEGMENT("empty segment"),
        PARENT("contains \"..\""),
        ABSOLUTE("absolute"),
        DRIVE_PREFIX("drive prefix"),
        TOO_LONG("path too long"),
        /** The second pass: it resolves outside its category's folder. */
        ESCAPES_ROOT("escapes its folder"),
    }

    /** NAME_MAX, in UTF-8 bytes. */
    private const val MAX_SEGMENT_BYTES = 255
    /** PATH_MAX on Darwin, for the package-relative part alone; the same limit on every platform. */
    private const val MAX_PATH_BYTES = 1024

    private fun utf8(s: String) = s.toByteArray(Charsets.UTF_8).size

    /**
     * The first pass, text only: null when [rel] is fine. A package written by
     * any Minis passes, so only a hand-edited or hostile one is refused. The
     * canonical-path check stays as the second pass.
     */
    fun lexical(rel: String): Rejection? {
        if (rel.isEmpty()) return Rejection.EMPTY
        if (rel.startsWith("//") || rel.startsWith("\\\\")) return Rejection.DRIVE_PREFIX
        if (rel.startsWith("/") || rel.startsWith("\\")) return Rejection.ABSOLUTE
        if (utf8(rel) > MAX_PATH_BYTES) return Rejection.TOO_LONG
        var kept = 0
        for (seg in rel.split('/', '\\')) {
            if (seg.isEmpty()) return Rejection.EMPTY_SEGMENT
            if (seg == ".") continue
            if (seg == "..") return Rejection.PARENT
            // Only at the start, where Windows reads it as a prefix: further
            // down "c:x" is an ordinary name, and refusing it would drop a
            // real file from another device's backup.
            if (kept == 0 && seg.length >= 2 && seg[1] == ':' && seg[0].isAsciiLetter()) return Rejection.DRIVE_PREFIX
            if (utf8(seg) > MAX_SEGMENT_BYTES) return Rejection.TOO_LONG
            kept++
        }
        return if (kept == 0) Rejection.EMPTY else null
    }

    private fun Char.isAsciiLetter() = this in 'a'..'z' || this in 'A'..'Z'

    /** Why a file index line was not used. */
    enum class LineRejection(val label: String) {
        NOT_JSON("not a JSON object"),
        NO_PATH("no path"),
        NO_CATEGORY("no category"),
        BAD_FIELD("a field has the wrong type"),
    }

    class DecodedIndex(val entries: List<BackupFileIndexEntry>, val rejected: List<Pair<Int, LineRejection>>)

    /**
     * Every line of a file index: the entries, and each refused line with its
     * number and reason. A line used to vanish here with nothing counted.
     * Android and Windows leave defaults out, so absent optional fields are
     * fine; an empty category matches nothing, so it is refused, not kept.
     */
    fun decodeLines(lines: Sequence<String>): DecodedIndex {
        val entries = ArrayList<BackupFileIndexEntry>()
        val rejected = ArrayList<Pair<Int, LineRejection>>()
        lines.forEachIndexed { i, line ->
            if (line.isBlank()) return@forEachIndexed
            val problem = runCatching {
                val entry = BackupFormat.json.decodeFromString(BackupFileIndexEntry.serializer(), line)
                when {
                    entry.path.isEmpty() -> LineRejection.NO_PATH
                    entry.category.isEmpty() -> LineRejection.NO_CATEGORY
                    else -> { entries.add(entry); null }
                }
            }.getOrElse { classify(line) }
            if (problem != null) rejected.add(i + 1 to problem)
        }
        return DecodedIndex(entries, rejected)
    }

    private fun classify(line: String): LineRejection {
        val o = runCatching { org.json.JSONObject(line) }.getOrNull() ?: return LineRejection.NOT_JSON
        return if (!o.has("path")) LineRejection.NO_PATH else LineRejection.BAD_FIELD
    }

    /** "no path: 2, no category: 1": each reason once. */
    fun summary(rejected: List<Pair<Int, LineRejection>>): String =
        rejected.groupingBy { it.second }.eachCount().entries.joinToString(", ") { "${it.key.label}: ${it.value}" }

    /** The low nine permission bits of [file], or null when the filesystem has none to read. */
    fun readMode(file: java.io.File): Int? = runCatching {
        var mode = 0
        for (p in Files.getPosixFilePermissions(file.toPath())) mode = mode or (1 shl (8 - p.ordinal))
        mode
    }.getOrNull()

    /** For a package that recorded no mode: a file starting with "#!" was almost certainly a script. */
    fun shebangMode(file: java.io.File): Int? = runCatching {
        file.inputStream().use { i ->
            val head = ByteArray(2)
            if (i.read(head) == 2 && head[0] == '#'.code.toByte() && head[1] == '!'.code.toByte()) 0b111_101_101 else null
        }
    }.getOrNull()

    /** Set the low nine bits of [mode] on [file]; a failure leaves the default and is reported by false. */
    fun applyMode(file: java.io.File, mode: Int): Boolean = runCatching {
        val all = PosixFilePermission.values()
        Files.setPosixFilePermissions(file.toPath(), all.filterTo(HashSet()) { mode and (1 shl (8 - it.ordinal)) != 0 })
        true
    }.getOrDefault(false)
}
