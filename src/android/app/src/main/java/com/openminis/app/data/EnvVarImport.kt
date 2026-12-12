package com.openminis.app.data

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.util.Base64

/**
 * Parser for environment variable import files (OpenMinis/OpenMinis#548).
 * The rules are the shared contract in `src/shared/envvars/import-spec.md`;
 * `dotenv-cases.json` next to it is the conformance vector set this file is
 * tested against. Do not fork the rules here - change the spec first.
 */
object EnvVarImport {

    enum class Format { ENV, JSON }

    /** Spec section 6. [wire] is the name used in the shared vectors. */
    enum class Status(val wire: String) {
        NEW("new"),
        CONFLICT("conflict"),
        IDENTICAL("identical"),
        INVALID_KEY("invalid_key"),
        INVALID_VALUE("invalid_value"),
        SANITIZED("sanitized"),
        EMPTY("empty"),
        DUPLICATE_IN_FILE("duplicate_in_file"),
    }

    enum class Warning(val wire: String) { NO_EXPANSION("no_expansion"), COERCED("coerced") }

    /** Whole-file failures (spec sections 4 and 5); no entries are produced. */
    enum class FileError(val wire: String) {
        TOO_LARGE("too_large"),
        TOO_MANY_ENTRIES("too_many_entries"),
        INVALID_JSON("invalid_json"),
        TOP_LEVEL_NOT_OBJECT("top_level_not_object"),
    }

    /** One row of the preview: key already upper-cased, value already decoded. */
    data class ParsedEntry(
        val key: String,
        val value: String,
        val status: Status,
        val warnings: List<Warning> = emptyList(),
    )

    data class ParseResult(val entries: List<ParsedEntry>, val fileError: FileError? = null)

    const val MAX_BYTES = 1024 * 1024
    const val MAX_ENTRIES = 500
    const val MAX_KEY_LENGTH = 255
    private const val BASE64_PREFIX = "base64:"
    private val KEY_REGEX = Regex("^[A-Za-z][A-Za-z0-9_]*$")
    private val EXPANSION_REGEX = Regex("""\$\{[^}]*\}""")

    /** JSON when the text (or the file name) says so, `.env` otherwise. */
    fun detectFormat(text: String, fileName: String? = null): Format {
        if (fileName?.lowercase()?.endsWith(".json") == true) return Format.JSON
        val head = text.trimStart()
        return if (head.startsWith("{") || head.startsWith("[")) Format.JSON else Format.ENV
    }

    /**
     * Parses [text]. [existing] returns the stored value for an upper-cased
     * key, or null when the store has no such variable; it decides between
     * new / conflict / identical.
     */
    fun parse(text: String, format: Format, existing: (String) -> String? = { null }): ParseResult {
        if (text.toByteArray(Charsets.UTF_8).size > MAX_BYTES) return ParseResult(emptyList(), FileError.TOO_LARGE)
        val raw = when (format) {
            Format.ENV -> parseEnv(text)
            Format.JSON -> parseJson(text) ?: return ParseResult(emptyList(), jsonError(text))
        }
        if (raw.size > MAX_ENTRIES) return ParseResult(emptyList(), FileError.TOO_MANY_ENTRIES)
        return ParseResult(classify(raw, existing))
    }

    /** A row before store lookup and duplicate detection. */
    private class Raw(val key: String, val value: String, val status: Status?, val warnings: List<Warning>)

    // -- .env (spec section 3) --

    private fun parseEnv(text: String): List<Raw> {
        val lines = text.replace("\r\n", "\n").replace('\r', '\n').split('\n')
        val out = mutableListOf<Raw>()
        var i = 0
        while (i < lines.size) {
            // Only the left edge is trimmed: trailing spaces can sit inside a
            // quoted value.
            val line = lines[i++].trimStart()
            if (line.isBlank() || line.startsWith("#")) continue
            val body = if (line.startsWith("export ")) line.removePrefix("export ").trimStart() else line
            val eq = body.indexOf('=')
            if (eq < 0) {
                out += Raw(body.trim().uppercase(), "", Status.INVALID_KEY, emptyList())
                continue
            }
            val key = body.substring(0, eq).trim().uppercase()
            val rest = body.substring(eq + 1).trimStart()
            val value: String? = when {
                rest.startsWith("\"") -> {
                    // A double-quoted value may span lines: keep consuming
                    // lines (from the original, untrimmed text) until the
                    // closing quote.
                    var buf = rest.substring(1)
                    var closed = closingQuote(buf)
                    while (closed < 0 && i < lines.size) {
                        buf += "\n" + lines[i++]
                        closed = closingQuote(buf)
                    }
                    if (closed < 0) null else unescape(buf.substring(0, closed))
                }
                rest.startsWith("'") -> {
                    val end = rest.indexOf('\'', 1)
                    if (end < 0) null else rest.substring(1, end)
                }
                else -> stripInlineComment(rest).trim()
            }
            out += if (value == null) Raw(key, "", Status.INVALID_VALUE, emptyList()) else decoded(key, value, emptyList())
        }
        return out
    }

    /** Index of the first unescaped `"` in [s], or -1. */
    private fun closingQuote(s: String): Int {
        var j = 0
        while (j < s.length) {
            when (s[j]) {
                '\\' -> j += 2
                '"' -> return j
                else -> j++
            }
        }
        return -1
    }

    private fun unescape(s: String): String {
        val sb = StringBuilder(s.length)
        var j = 0
        while (j < s.length) {
            val c = s[j]
            if (c != '\\' || j + 1 >= s.length) { sb.append(c); j++; continue }
            when (val n = s[j + 1]) {
                'n' -> sb.append('\n')
                'r' -> sb.append('\r')
                't' -> sb.append('\t')
                '"' -> sb.append('"')
                '\\' -> sb.append('\\')
                else -> sb.append('\\').append(n) // unknown escapes stay literal
            }
            j += 2
        }
        return sb.toString()
    }

    /** Unquoted values drop a trailing ` #comment` (space, then `#`). */
    private fun stripInlineComment(s: String): String {
        val idx = Regex("""\s#""").find(s)?.range?.first ?: return s
        return s.substring(0, idx)
    }

    // -- JSON (spec section 4) --

    private fun parseJson(text: String): List<Raw>? {
        val root = runCatching { Json.parseToJsonElement(text) }.getOrNull() as? JsonObject ?: return null
        return root.map { (rawKey, v) ->
            val key = rawKey.trim().uppercase()
            when {
                v is JsonNull || v !is JsonPrimitive -> Raw(key, "", Status.INVALID_VALUE, emptyList())
                v.isString -> decoded(key, v.content, emptyList())
                else -> decoded(key, v.content, listOf(Warning.COERCED))
            }
        }
    }

    private fun jsonError(text: String): FileError =
        if (runCatching { Json.parseToJsonElement(text) }.isSuccess) FileError.TOP_LEVEL_NOT_OBJECT
        else FileError.INVALID_JSON

    // -- shared --

    /** Applies the `base64:` rule (spec section 2). */
    private fun decoded(key: String, value: String, warnings: List<Warning>): Raw {
        if (!value.startsWith(BASE64_PREFIX)) return Raw(key, value, null, warnings)
        val plain = decodeBase64(value.substring(BASE64_PREFIX.length))
            ?: return Raw(key, "", Status.INVALID_VALUE, emptyList())
        return Raw(key, plain, null, warnings)
    }

    private fun decodeBase64(s: String): String? {
        val bytes = try { Base64.getDecoder().decode(s) } catch (_: IllegalArgumentException) { return null }
        val utf8 = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try { utf8.decode(ByteBuffer.wrap(bytes)).toString() } catch (_: CharacterCodingException) { null }
    }

    /** Characters the store strips: anything but printable ASCII and tab. */
    private fun needsSanitizing(v: String): Boolean = v.any { it.code !in 0x20..0x7E && it != '\t' }

    private fun isValidKey(k: String) = k.length <= MAX_KEY_LENGTH && KEY_REGEX.matches(k)

    private fun classify(raw: List<Raw>, existing: (String) -> String?): List<ParsedEntry> {
        // The last occurrence of a valid key wins; earlier ones are duplicates.
        val lastIndex = HashMap<String, Int>()
        raw.forEachIndexed { idx, r -> if (isValidKey(r.key) && r.status == null) lastIndex[r.key] = idx }
        return raw.mapIndexed { idx, r ->
            val status = when {
                !isValidKey(r.key) -> Status.INVALID_KEY
                r.status != null -> r.status
                lastIndex[r.key] != idx -> Status.DUPLICATE_IN_FILE
                r.value.isEmpty() -> Status.EMPTY
                needsSanitizing(r.value) -> Status.SANITIZED
                else -> when (existing(r.key)) {
                    null -> Status.NEW
                    r.value -> Status.IDENTICAL
                    else -> Status.CONFLICT
                }
            }
            val warnings = if (EXPANSION_REGEX.containsMatchIn(r.value)) r.warnings + Warning.NO_EXPANSION else r.warnings
            ParsedEntry(r.key, r.value, status, warnings)
        }
    }
}
