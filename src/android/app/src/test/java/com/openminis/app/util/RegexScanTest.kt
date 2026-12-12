package com.openminis.app.util

import com.openminis.app.diagnostics.CONTENT_DIAG_SCAN_CHARS
import com.openminis.app.diagnostics.ContentDiag
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * GH #426: the single-Matcher helpers must give exactly what Kotlin's
 * findAll / replace(input) { } gave at every call site they replaced, so each
 * site's pattern is checked against the stdlib on the same inputs.
 */
class RegexScanTest {

    // The call sites' patterns, copied verbatim.
    private val patterns = listOf(
        Regex("`([^`]+)`"), // MarkdownClipboard code spans
        Regex("!\\[([^\\]]*)\\]\\(([^)]+)\\)"), // MarkdownClipboard images
        Regex("\\[([^\\]]+)\\]\\(([^)]+)\\)"), // MarkdownClipboard links
        Regex(" CODE (\\d+) CODE "), // MarkdownClipboard code placeholders
        Regex("!?\\[([^\\]]*)\\]\\(([^)\\s]+)[^)]*\\)"), // VoiceTextSanitizer links
        Regex("https?://[^\\s)\\]]+"), // VoiceTextSanitizer bare URLs
        Regex("""<!-- \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} -->\n"""), // MemoryRepository markers
        Regex( // SyntaxHighlighter TOKEN_REGEX
            """(//[^\n]*|#[^\n]*|/\*[\s\S]*?\*/)|("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`)|(\b\d+\.?\d*\b)|(\b[a-zA-Z_]\w*\b)|([^\s\w]+|\s+)""",
        ),
        Regex("￼" + "MATH(\\d+)" + "￼"), // MarkdownParser math placeholders
    )

    private val inputs = listOf(
        "",
        "no match here",
        "`a` and `b c` and ``",
        "![alt](minis://x.png) ![](u) [t](https://e.com/a_b?q=1$2) [x](y)",
        "see https://example.com/p?a=\$1&b=\\2 and http://h/x) end",
        "<!-- 2026-10-28 17:02:22 -->\nbody one\n<!-- 2026-10-28 17:03:00 -->\nbody two\n",
        "val x = 42 // comment \$1\n\"str\\\"ing\" 'c' `t` /* block\n */ 3.14 _id",
        "中文 ￼MATH0￼ 文字 ￼MATH12￼ 尾",
        " CODE 0 CODE  mid  CODE 1 CODE ",
    )

    private fun shape(m: MatchResult) =
        listOf(m.value, m.range, m.groupValues, (0 until m.groupValues.size).map { m.groups[it]?.let { g -> g.value to g.range } })

    @Test
    fun matchListAndForEachMatchEqualFindAll() {
        for (re in patterns) for (input in inputs) {
            val expected = re.findAll(input).map(::shape).toList()
            assertEquals("$re on '$input'", expected, re.matchList(input).map(::shape))
            val seen = mutableListOf<List<Any?>>()
            re.forEachMatch(input) { seen.add(shape(it)) }
            assertEquals("$re forEach on '$input'", expected, seen)
            assertEquals("$re count on '$input'", expected.size, re.countMatches(input))
        }
    }

    @Test
    fun replaceEachEqualsReplaceWithLambda() {
        // Transforms that put `$` and `\` into the output: inserted literally, as Kotlin's replace does.
        val transforms = listOf<(MatchResult) -> CharSequence>(
            { "<${it.value}>" },
            { "\$1\\0[${it.groupValues.getOrElse(1) { "" }}]" },
            { "" },
            { it.groupValues.last() + "\$" },
        )
        for (re in patterns) for (input in inputs) for ((i, t) in transforms.withIndex()) {
            assertEquals("$re #$i on '$input'", re.replace(input, t), re.replaceEach(input, t))
        }
    }

    @Test
    fun contentDiagCountsUnchangedForBodiesWithinTheScanWindow() {
        val body = buildString {
            append("# t\n\n")
            repeat(40) { append("para \\(x_$it\\) and \$\$y\$\$ \\[z\\]\n\n") }
            append("| a | b |\n|---|:--:|\n| 1 | 2 |\n\n```kotlin\nval a = 1\n```\n\n~~~\nraw\n~~~\n")
        }
        val s = ContentDiag.summarize(body)
        // The previous implementation (whole-body findAll), kept here as the reference.
        val fence = Regex("""(?m)^\s{0,3}(```|~~~)""").findAll(body).count()
        val table = Regex("""(?m)^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?\s*$""").findAll(body).count()
        val math = Regex("""\$\$""").findAll(body).count() / 2 +
            Regex("""\\\[""").findAll(body).count() + Regex("""\\\(""").findAll(body).count()
        val paragraphs = body.split(Regex("\\n\\s*\\n")).count { it.isNotBlank() }.coerceAtLeast(1)
        assertEquals((fence + 1) / 2, s.codeBlockCount)
        assertEquals(table, s.tableCount)
        assertEquals(math, s.mathCount)
        assertEquals(paragraphs, s.paragraphs)
        assertEquals(body.length, s.chars)
        assertEquals(body.length, s.scannedChars)
    }

    @Test
    fun contentDiagScansOnlyTheWindowOfALongBody() {
        val unit = "x \\(a\\) y\n"
        val body = unit.repeat(CONTENT_DIAG_SCAN_CHARS / unit.length * 3)
        val s = ContentDiag.summarize(body)
        assertEquals(body.length, s.chars)
        assertEquals(body.count { it == '\n' } + 1, s.lines)
        assertEquals(CONTENT_DIAG_SCAN_CHARS, s.scannedChars)
        assertEquals(Regex("""\\\(""").findAll(body.take(CONTENT_DIAG_SCAN_CHARS)).count(), s.mathCount)
    }
}
