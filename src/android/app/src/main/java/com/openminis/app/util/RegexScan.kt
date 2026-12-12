package com.openminis.app.util

/**
 * Regex scans that use ONE java.util.regex.Matcher for the whole input.
 *
 * On Android a Matcher copies its entire input into native memory (ICU's
 * MatcherState::updateInput / utext_openUChars) and frees it only when the
 * Matcher is garbage collected. Kotlin's `findAll` and `replace(input) { }`
 * build a NEW Matcher for every match (`MatcherMatchResult.next()` calls
 * `matcher.pattern().matcher(input)`), so N matches over an L-character input
 * hold about N x 2L bytes of native memory until the next GC - one Scudo
 * mapping each. GH #426 (INV-261028-01 repro.md): one diagnostic pass over
 * 20 long replies left 3,665 copies of an 80K-character message, 577 MB, in
 * native memory.
 *
 * The helpers below match exactly what `findAll` / `replace(input) { }`
 * return for patterns that cannot match the empty string (every caller's).
 * The MatchResult handed to callers is a snapshot: `value`, `range`,
 * `groupValues` and `groups[i]` work; `next()` returns null and named groups
 * are not supported.
 */

/** How many times the pattern occurs in [input], with one Matcher. */
fun Regex.countMatches(input: CharSequence): Int {
    val m = toPattern().matcher(input)
    var n = 0
    while (m.find()) n++
    return n
}

/** Calls [action] for each match in order, with one Matcher. */
inline fun Regex.forEachMatch(input: CharSequence, action: (MatchResult) -> Unit) {
    val m = toPattern().matcher(input)
    while (m.find()) action(RegexScan.snapshot(m, input))
}

/** The matches of `findAll(input).toList()`, with one Matcher. */
fun Regex.matchList(input: CharSequence): List<MatchResult> {
    val out = ArrayList<MatchResult>()
    forEachMatch(input) { out.add(it) }
    return out
}

/**
 * `replace(input) { transform(it) }` with one Matcher. Like Kotlin's, the
 * transform's result is inserted literally: `$` and `\` in it are not
 * group references or escapes.
 */
inline fun Regex.replaceEach(input: CharSequence, transform: (MatchResult) -> CharSequence): String {
    val m = toPattern().matcher(input)
    if (!m.find()) return input.toString()
    val sb = StringBuilder(input.length)
    var last = 0
    do {
        sb.append(input, last, m.start())
        sb.append(transform(RegexScan.snapshot(m, input)))
        last = m.end()
    } while (last < input.length && m.find())
    if (last < input.length) sb.append(input, last, input.length)
    return sb.toString()
}

/**
 * [FIX-261104-06] A pattern for per-line checks in a hot loop: ONE Matcher per
 * thread, reset for each input, instead of a new Matcher per call.
 *
 * `Regex.matches(line)` / `find` / `String.replaceFirst(regex, ...)` each build a
 * new Matcher, which on Android allocates an ICU RegexMatcher plus a native
 * copy of the input that is freed only after a GC (see the file comment).
 * The chat's block parser ran several of these on every line of every reply
 * and on every streaming tick, so a long session or a long stream piled up
 * tens of thousands of them; on Android 16/17 each lands in its own small
 * Scudo mapping and the process aborts at vm.max_map_count (GH #426, #518).
 * `Matcher.reset(input)` frees the previous input copy before copying the new
 * one, so a reused Matcher holds exactly one copy per thread.
 *
 * Results are those of the same [Regex]: same pattern, same engine. Calls
 * must not nest on one instance (each call finishes before it returns; group
 * values are copied out), which holds for every caller: none passes a lambda.
 */
class ReusedRegex(pattern: String, options: Set<RegexOption> = emptySet()) {
    val regex = Regex(pattern, options)
    private val compiled = regex.toPattern()
    private val local = object : ThreadLocal<java.util.regex.Matcher>() {
        override fun initialValue(): java.util.regex.Matcher {
            matchersCreated.incrementAndGet()
            return compiled.matcher("")
        }
    }

    private inline fun <T> use(input: CharSequence, block: (java.util.regex.Matcher) -> T): T {
        val m = local.get()!!.reset(input)
        try {
            return block(m)
        } finally {
            // Do not keep a large input (and its native copy) alive between calls.
            if (input.length > RELEASE_ABOVE_CHARS) m.reset("")
        }
    }

    /** `regex.matches(input)`. */
    fun matches(input: CharSequence): Boolean = use(input) { it.matches() }

    /** `regex.containsMatchIn(input)`. */
    fun containsMatchIn(input: CharSequence): Boolean = use(input) { it.find() }

    /** `regex.find(input)?.groupValues` (unmatched groups as ""), copied out. */
    fun findGroups(input: CharSequence): List<String>? = use(input) { m ->
        if (!m.find()) return@use null
        List(m.groupCount() + 1) { g -> m.group(g) ?: "" }
    }

    /**
     * `regex.replace(input, replacement)`: every match replaced, `$1` in
     * [replacement] naming a group as in [Regex.replace].
     */
    fun replaceAll(input: CharSequence, replacement: String): String =
        use(input) { it.replaceAll(replacement) }

    /** `input.replaceFirst(regex, "")`. */
    fun removeFirst(input: String): String = use(input) { m ->
        if (!m.find()) input else input.substring(0, m.start()) + input.substring(m.end())
    }

    companion object {
        private const val RELEASE_ABOVE_CHARS = 4096

        /** Matchers created by all instances, for tests. */
        val matchersCreated = java.util.concurrent.atomic.AtomicInteger()
    }
}

object RegexScan {
    /** The matcher's current match, copied out so the matcher can move on. */
    fun snapshot(m: java.util.regex.Matcher, input: CharSequence): MatchResult {
        val count = m.groupCount() + 1
        val starts = IntArray(count) { m.start(it) }
        val ends = IntArray(count) { m.end(it) }
        return Snapshot(input, starts, ends)
    }

    private class Snapshot(
        private val input: CharSequence,
        private val starts: IntArray,
        private val ends: IntArray,
    ) : MatchResult {
        override val range: IntRange get() = starts[0] until ends[0]
        override val value: String get() = input.substring(starts[0], ends[0])

        override val groupValues: List<String> = object : AbstractList<String>() {
            override val size: Int get() = starts.size
            override fun get(index: Int): String =
                if (starts[index] < 0) "" else input.substring(starts[index], ends[index])
        }

        override val groups: MatchGroupCollection = object : MatchGroupCollection, AbstractCollection<MatchGroup?>() {
            override val size: Int get() = starts.size
            override fun iterator(): Iterator<MatchGroup?> = (0 until size).map { get(it) }.iterator()
            override fun get(index: Int): MatchGroup? =
                if (starts[index] < 0) null
                else MatchGroup(input.substring(starts[index], ends[index]), starts[index] until ends[index])
        }

        override fun next(): MatchResult? = null
    }
}
