package com.openminis.app.data

import com.openminis.app.data.repository.EnvVarRepository
import java.util.Base64

/**
 * OpenMinis/OpenMinis#548 export, `src/shared/envvars/import-spec.md` section 8.
 *
 * Three modes; [ExportMode.BASE64] is the default. The output is the whole
 * file text: the header line first, each note as a `# <note>` line directly
 * above its KEY line, lines joined with `\n`, one trailing newline. Checked
 * against `src/shared/envvars/export-cases.json` by EnvVarExportTest.
 *
 * Base64 is encoding, not protection: [ExportMode.BASE64] and
 * [ExportMode.PLAIN] both carry usable secrets ([ExportMode.carriesSecrets]),
 * so the UI confirms before writing them anywhere. Never write an export into
 * the app container - the agent's shell can read it there.
 */
enum class ExportMode(val headerValue: String) {
    TEMPLATE("none"),
    BASE64("base64"),
    PLAIN("plain");

    val carriesSecrets: Boolean get() = this != TEMPLATE

    companion object {
        val DEFAULT = BASE64
    }
}

object EnvVarExport {

    /** One variable to export, in list order. */
    data class Entry(val key: String, val value: String, val note: String = "")

    /**
     * [FEAT-261110-03] The MIME type handed to the save picker. Not
     * `text/plain`: DocumentsUI appends the type's own extension whenever the
     * name's extension does not map to it, and `.env` maps to nothing, so
     * `minis.env` was saved as `minis.env.txt` (Pixel 4a, Android 13).
     * `application/octet-stream` makes the provider keep the name as given.
     * The import picker already accepts this type, and the importer reads a
     * `.env` name (or any non-JSON text) as dotenv.
     */
    const val MIME_TYPE = "application/octet-stream"
    const val DEFAULT_FILE_NAME = "minis.env"

    private const val BASE64_PREFIX = "base64:"
    private val BARE_SAFE = Regex("^[A-Za-z0-9_./:@+=,\\-]+$")
    private val LINE_BREAKS = Regex("\\s*[\\r\\n]+\\s*")

    fun header(mode: ExportMode) = "# minis-env-export v1 values=${mode.headerValue}"

    fun serialize(entries: List<Entry>, mode: ExportMode = ExportMode.DEFAULT): String {
        val lines = ArrayList<String>(entries.size * 2 + 1)
        lines += header(mode)
        for (e in entries) {
            val note = oneLine(e.note)
            if (note.isNotEmpty()) lines += "# $note"
            lines += "${e.key}=${encodedValue(e.value, mode)}"
        }
        return lines.joinToString("\n") + "\n"
    }

    /** Reads keys, notes and values (EncryptedSharedPreferences) in list order. */
    fun entriesFrom(repo: EnvVarRepository): List<Entry> =
        repo.entries.value.map { Entry(it.key, repo.getValue(it.key).orEmpty(), it.note) }

    /**
     * Section 8 "bare-safe": non-empty, one line, no edge whitespace, only
     * `A-Z a-z 0-9 _ . / : @ + = , -`, and not starting with `base64:`.
     */
    fun isBareSafe(value: String): Boolean =
        value.isNotEmpty() && !value.startsWith(BASE64_PREFIX) && BARE_SAFE.matches(value)

    /**
     * Section 8: an empty value is always written bare (`KEY=`), in every
     * mode - never `KEY=base64:`.
     */
    private fun encodedValue(value: String, mode: ExportMode): String = when {
        mode == ExportMode.TEMPLATE || value.isEmpty() -> ""
        mode == ExportMode.BASE64 -> base64(value)
        else -> if (isBareSafe(value)) value else base64(value)
    }

    private fun base64(value: String) =
        BASE64_PREFIX + Base64.getEncoder().encodeToString(value.toByteArray(Charsets.UTF_8))

    /** A note never spans lines: a line break would end the comment early. */
    private fun oneLine(note: String) = note.replace(LINE_BREAKS, " ").trim()
}
