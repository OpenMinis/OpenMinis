package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import com.openminis.app.util.ReusedRegex
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.random.Random

/**
 * [FIX-261104-06] GH #426 / #518: the chat's block parser built a new
 * java.util.regex.Matcher for every line check, each holding native ICU memory
 * until a GC, and a long session or stream ran the process out of memory
 * mappings. These tests pin that the parser now reuses Matchers, and that the
 * gated line predicates answer exactly what the original patterns answer.
 */
class MarkdownLineMatcherReuseTest {

    // The original patterns, copied verbatim from StreamingMarkdownText.kt.
    private val thematic = Regex("^[-*_]{3,}\\s*$")
    private val standaloneImage = Regex("^!\\[.*]\\(.*\\)\\s*$")
    private val tableSeparator = Regex("^\\|?[\\s\\-:|]+\\|?$")
    private val taskItem = Regex("^[-*+]\\s+\\[[ xX]\\]\\s+.*")
    private val bulletItem = Regex("^[-*+]\\s+.*")
    private val numberedItem = Regex("^\\d+[.)](?!\\d)[.)\\s]*.*")

    private val fixtures = listOf(
        "", " ", "-", "--", "---", "***", "___", "-*_", "--- ", "---\t", "- - -", "----x",
        "- item", "-item", "* item", "+ item", "-\titem", "- ", "-  ", "- [ ] todo", "- [x] done",
        "* [X] Done", "- [] no", "1. one", "1) one", "12 three", "123.x", "1.", "1", "１. full-width",
        "٣. arabic digit", "a1. no", "| a | b |", "|---|:--:|", "---|---", ":--", "| - |", "|",
        "　|---|", " ---", "![a](b)", "![a](b) ", "![a](b) text", "!a](b)", "prose line",
        "Plain words, a dash - and 1. inside", "> quote", "# heading", " - x", "- x",
        "-\u000Bx", "- x\u000B", "- x ", "---　",
    )

    private fun corpus(): List<String> {
        val alphabet = "-*_+|:!][() xX1９.\t 　 \u000Bab#>"
        val rnd = Random(261104)
        val random = List(4000) {
            val len = rnd.nextInt(0, 9)
            buildString { repeat(len) { append(alphabet[rnd.nextInt(alphabet.length)]) } }
        }
        return fixtures + random
    }

    @Test
    fun gatedPredicatesAnswerLikeTheOriginalPatterns() {
        for (line in corpus()) {
            assertEquals("thematic '$line'", thematic.matches(line), isThematicBreakLine(line))
            assertEquals("image '$line'", standaloneImage.matches(line), isStandaloneImageLine(line))
            assertEquals("task '$line'", taskItem.matches(line), isTaskListItemLine(line))
            assertEquals("bullet '$line'", bulletItem.matches(line), isBulletListItemLine(line))
            assertEquals("numbered '$line'", numberedItem.matches(line), isNumberedListItemLine(line))
            // The parser hands the separator check trimmed lines only.
            val t = line.trim()
            assertEquals("separator '$t'", tableSeparator.matches(t), isTableSeparatorLine(t))
        }
    }

    private val longReply = buildString {
        repeat(40) { i ->
            append("## Step $i\n\nSome prose on line one.\nAnd a second line of prose.\n\n")
            append("- first point\n- second point\n  continued\n- [x] done item\n\n")
            append("1. one\n2. two\n3) three\n\n")
            append("| a | b |\n|---|:-:|\n| 1 | 2 |\n\n")
            append("```kotlin\nval x = $i\n```\n\n> quoted\n\n---\n\n![pic](minis://a/$i.png)\n\n")
        }
    }

    @Test
    fun parsingALongReplyCreatesNoMatcherPerLine() {
        debugParseBlockRaws(longReply) // warm this thread's matchers
        val before = ReusedRegex.matchersCreated.get()
        repeat(5) { debugParseBlockRaws(longReply) }
        debugParseIncrementalRaws(List(longReply.length / 200) { longReply.take((it + 1) * 200) })
        assertEquals(
            "a warmed thread must reuse its Matchers",
            before,
            ReusedRegex.matchersCreated.get(),
        )
    }

    @Test
    fun blockSplitIsUnchangedForTheSampleReply() {
        val shapes = debugParseBlockShapes(longReply)
        assertEquals(40 * 9, shapes.size)
        assertEquals(
            listOf(
                "Heading", "Paragraph", "UnorderedList", "OrderedList", "Table", "CodeBlock",
                "BlockQuote", "HorizontalRule", "Image",
            ),
            shapes.take(9),
        )
    }

    @Test
    fun theBlockParserNoLongerBuildsAMatcherPerCall() {
        val src = ProductionSources.read("ui/chat/StreamingMarkdownText.kt")
        val parser = src.substringAfter("private suspend fun parseMarkdownBlocks(")
            .substringBefore("enum class MdTableAlign")
        assertFalse("replaceFirst(regex) builds a Matcher per call", parser.contains(".replaceFirst("))
        assertFalse("Regex.matches builds a Matcher per call", Regex("""\.matches\(\w+Regex\)""").containsMatchIn(parser))
        assertFalse("findAll builds a Matcher per match", src.contains("inlineMediaRegex.findAll("))
        assertTrue(src.contains("private val bulletListItemRegex = ReusedRegex("))
    }
}
