package com.openminis.app.sandbox.offload

import org.json.JSONArray
import org.json.JSONObject

/**
 * [PAR-261117-01] What a command that lists things tells its caller when the
 * list is longer than one answer: how many there are, where this answer
 * stops, and the exact command that reads on (iOS OffloadPaging.h,
 * FIX-261116-13). Pure.
 *
 * The fields, the same in every command:
 *   count        rows in this answer (each command already had it)
 *   total        rows that match, before --limit / --offset
 *   offset       rows skipped (--offset, default 0)
 *   limit        the limit that was applied (absent when there was none)
 *   max_limit    the most one answer can hold, where a ceiling exists
 *   truncated    true when rows are left after this answer
 *   next_offset  where the next answer starts (only when truncated)
 *   hint         what to do next, as a command that can be run as it is
 */
internal object OffloadPaging {
    /** A tool result longer than this is cut before the model sees it. */
    const val TOOL_RESULT_CHARS = 15_000

    class BadArg(message: String) : Exception(message)

    /**
     * A whole-number option ("12", not "12x", "+12", " 12" or "1e3") of at
     * least [minimum]; [fallback] when the option is absent. A bad value
     * throws [BadArg] with a message that says what is accepted.
     */
    fun countArg(raw: String?, name: String, fallback: Int, minimum: Int): Int {
        raw ?: return fallback
        val n = raw.toIntOrNull()
        if (n == null || n < minimum || raw != n.toString()) {
            throw BadArg("Invalid $name '$raw'. Use a whole number from $minimum, e.g. $name ${if (minimum > 0) minimum else 100}.")
        }
        return n
    }

    private val PLAIN = Regex("[A-Za-z0-9_@%+=:,./-]+")

    /** A value as one shell word, so a hint's command can be pasted and run. */
    fun shellWord(value: String): String =
        if (value.isNotEmpty() && !value.startsWith("-") && PLAIN.matches(value)) value
        else "'" + value.replace("'", "'\\''") + "'"

    /** " --name value" for a hint's command, or "" when the option was not given. */
    fun option(name: String, value: String?): String = if (value == null) "" else " $name ${shellWord(value)}"

    /** The rows of one answer: [all] from [offset], at most [limit] of them; [limit] < 0 is no limit. */
    fun <T> slice(all: List<T>, offset: Int, limit: Int): List<T> {
        val start = offset.coerceIn(0, all.size)
        val end = if (limit < 0) all.size else minOf(start + maxOf(limit, 0), all.size)
        return if (start == 0 && end == all.size) all else all.subList(start, end)
    }

    fun slice(all: JSONArray, offset: Int, limit: Int): JSONArray {
        val start = offset.coerceIn(0, all.length())
        val end = if (limit < 0) all.length() else minOf(start + maxOf(limit, 0), all.length())
        if (start == 0 && end == all.length()) return all
        return JSONArray().also { out -> for (i in start until end) out.put(all.get(i)) }
    }

    /** The sentence that keeps a long answer whole: a tool result over the limit is cut, a file is not. */
    fun fileAdvice(file: String): String =
        "For a large read add `--compact > $file` and read the file (jq, or file_read in parts): " +
            "a tool result longer than $TOOL_RESULT_CHARS characters is cut."

    /**
     * Adds the paging fields to [data].
     *
     * [limit] < 0: the command applied none. [requestedLimit] above
     * [maxLimit]: the hint says it was lowered. [maxLimit] 0: no ceiling.
     * [command]: the command so far, with its filters and without --limit /
     * --offset. `hint` is written when rows are left, when the limit was
     * lowered, or when the offset is past the end; an existing one is kept
     * and added to.
     */
    fun describe(
        data: JSONObject,
        total: Int,
        offset: Int,
        returned: Int,
        limit: Int,
        requestedLimit: Int = limit,
        maxLimit: Int = 0,
        command: String,
        file: String? = null,
    ): JSONObject {
        val end = minOf(offset, total) + returned
        val more = end < total
        data.put("total", total)
        data.put("offset", offset)
        if (limit >= 0) data.put("limit", limit)
        if (maxLimit > 0) data.put("max_limit", maxLimit)
        data.put("truncated", more)

        val hint = ArrayList<String>()
        data.optString("hint").takeIf { it.isNotEmpty() }?.let(hint::add)
        if (maxLimit in 1 until requestedLimit) {
            hint += "--limit $requestedLimit is above the maximum: it was lowered to $maxLimit."
        }
        if (more && limit == 0) {
            hint += "--limit 0 returns no rows; there are $total. Use a positive --limit."
        } else if (more) {
            data.put("next_offset", end)
            val next = if (limit >= 0) "$command --limit $limit --offset $end" else "$command --offset $end"
            hint += "$returned of $total returned, ${total - end} left. Next page: `$next`. " +
                "Repeat with next_offset until truncated is false."
            if (file != null) hint += fileAdvice(file)
        } else if (offset > 0 && offset >= total) {
            hint += "--offset $offset is past the end: there are $total."
        }
        if (hint.isNotEmpty()) data.put("hint", hint.joinToString(" "))
        return data
    }
}
