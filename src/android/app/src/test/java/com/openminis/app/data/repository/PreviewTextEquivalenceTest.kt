package com.openminis.app.data.repository

import com.openminis.app.ProductionSources
import com.openminis.app.scheduled.ScheduledTaskMarker
import com.openminis.app.ui.markdown.InlineHtmlTags
import com.openminis.app.util.ReusedRegex
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.random.Random

/**
 * [PERF-261107-01] GH #426 / #518 / #453: the session-list preview ran ~11
 * fresh `Regex(...).replace` passes (plus the envelope strippers) over the
 * WHOLE message every time a message was stored, each one an Android Matcher
 * holding a native copy of the text until a GC. PreviewText now cleans a
 * provably sufficient head with reused Matchers. These tests pin that the
 * preview is character-for-character what the old chain produced, and that a
 * long reply no longer goes through the regexes whole.
 */
class PreviewTextEquivalenceTest {

    // ---- Test-only oracle: the implementation before PERF-261107-01, verbatim. ----

    private object Old {
        var matchers = 0
        var longestInput = 0

        private fun Regex.counted(input: String, replacement: String): String {
            matchers++
            longestInput = maxOf(longestInput, input.length)
            return replace(input, replacement)
        }

        private val SYSTEM_REMINDER = Regex(
            """<system-reminder\b[^>]*>.*?(?:</system-reminder\s*>|\z)""",
            setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
        )
        private val ATTACHED_FILES = Regex(
            """<user-attached-files\b[^>]*>.*?(?:</user-attached-files\s*>|\z)""",
            setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL),
        )
        private val STRAY_CLOSERS = Regex(
            """</(?:system-reminder|user-attached-files|scheduled_task)\s*>""",
            RegexOption.IGNORE_CASE,
        )
        private val ATTACHMENT_MARKERS = listOf(
            Regex("""\[attached [A-Za-z]+:[^\]]*]"""),
            Regex("""\[image omitted to save context[^\]]*]"""),
        )
        private val SCHEDULED_OPENER = Regex("""^\s*<scheduled_task\b""", RegexOption.IGNORE_CASE)

        fun stripSystemReminders(raw: String): String = SYSTEM_REMINDER.counted(raw, "").trim()

        fun stripForPreview(raw: String): String {
            var s = SYSTEM_REMINDER.counted(raw, "")
            s = ATTACHED_FILES.counted(s, "")
            s = STRAY_CLOSERS.counted(s, "")
            if (s.contains('[')) for (re in ATTACHMENT_MARKERS) s = re.counted(s, "")
            return s.trim()
        }

        fun cleanPreview(raw: String): String {
            return InlineHtmlTags.stripForPreview(stripForPreview(raw))
                .let { Regex("[\r\n]+").counted(it, " ") }
                .let { Regex("#{1,6}\\s").counted(it, "") }
                .let { Regex("\\*{1,3}|_{1,3}").counted(it, "") }
                .let { Regex("~~").counted(it, "") }
                .let { Regex("`{1,3}").counted(it, "") }
                .let { Regex("^\\s*[-*+]\\s", RegexOption.MULTILINE).counted(it, "") }
                .let { Regex("^\\s*\\d+\\.\\s", RegexOption.MULTILINE).counted(it, "") }
                .let { Regex("^>\\s?", RegexOption.MULTILINE).counted(it, "") }
                .let { Regex("\\[([^]]+)]\\([^)]+\\)").counted(it, "$1") }
                .let { Regex("!\\[([^]]*)]\\([^)]+\\)").counted(it, "$1") }
                .let { Regex("\\s{2,}").counted(it, " ") }
                .trim()
                .take(100)
        }

        /** extractTextPreview's text-part branch (agent callbacks aside). */
        fun textPreview(text: String): String? {
            if (text.isBlank()) return null
            val bare = stripSystemReminders(text)
            matchers++
            if (SCHEDULED_OPENER.containsMatchIn(bare)) {
                val noun = com.openminis.app.agent.jobs.AgentCallbackLabels.scheduled
                val marker = ScheduledTaskMarker.parse(bare) ?: return noun
                val name = marker.label.trim().ifEmpty { cleanPreview(marker.prompt) }.trim()
                return (if (name.isEmpty()) noun else "$noun · $name").take(100)
            }
            return cleanPreview(text).ifEmpty { null }
        }
    }

    private fun textRow(text: String): String =
        JSONArray().put(JSONObject().put("type", "text").put("value", text)).toString()

    // ---- Corpus ----

    private val fixtures = listOf(
        "", " ", "\n", "\r\n\r\n", "hello", "  hello  ", "# Title\nbody", "###### six\n####### seven",
        "**bold** and __under__ and ***both***", "~~gone~~ ~~~three", "`code` and ```fence```",
        "- item\n* star\n+ plus\n  - nested", "1. one\n22. two\n3) three", "> quote\n>> nested\n>no space",
        "see [the docs](https://x.y/z) now", "![alt](a.png) and ![](b.png)", "[a]b](u)", "[]x](u)", "[x](",
        "[open only", "close only](u)", "a <br> b<br/>c<BR />d", "`a<br>b` stays", "<b>bold</b> <i>x</i>",
        "&lt;br&gt; &amp; &#60;", "```\n<br> in fence\n```\nafter", "    indented <br>\n\ntext",
        "<system-reminder>hidden</system-reminder>visible", "<SYSTEM-REMINDER x=1>never closed",
        "text</system-reminder> stray", "<user-attached-files>\n/a\n/b\n</user-attached-files>\nmsg",
        "[attached image: a.png] caption", "[image omitted to save context, 3 MB] rest",
        "emoji 😀🎉 and CJK 中文字符 混合", "全角　空格 nbsp sep para\u0085nel",
        "\t\ttabs\t\t", "1. - x > q", "#　heading", "a\u000Bb\u000Cc",
        "x".repeat(150), "word ".repeat(400), "中".repeat(3000), "[".repeat(3000) + "a".repeat(200),
        "a".repeat(2000) + "[link text that spans the cut " + "b".repeat(3000) + "](u)",
        "**".repeat(2000) + "abc".repeat(500), " ".repeat(5000) + "ab".repeat(100),
        "😀".repeat(3000), "<b>" + "x".repeat(5000) + "</b>", "&".repeat(4000) + "ab".repeat(80),
    )

    private val fragments = listOf(
        "Hello", "world", "the quick brown fox", "中文句子", "日本語のテキスト", "😀", "🎉👍",
        " ", "  ", "\t", "\n", "\r\n", "\n\n", " ", "　", " ",
        "# ", "## ", "###### ", "####### ", "- ", "* ", "+ ", "1. ", "42. ", "> ", ">",
        "**", "__", "***", "_", "~~", "~", "`", "``", "```", "```kotlin\n", "\n```\n",
        "[", "]", "(", ")", "](", "[link](https://e.com/p)", "![img](u.png)", "![](x)",
        "[a]", "[]", "()", "[x](", "](y)", "[1]",
        "<br>", "<br/>", "<BR >", "<b>", "</b>", "<code>", "</code>", "<div>", "&lt;", "&amp;", "&#x3C;", "\\<",
        "<system-reminder>", "</system-reminder>", "<user-attached-files>", "</user-attached-files>",
        "[attached image: f.png]", "[image omitted to save context]", "</scheduled_task>",
        "0", "123", "a1", ".", ",", "!", "|", "    ",
    )

    private fun randomText(rnd: Random): String {
        val target = when (rnd.nextInt(4)) {
            0 -> rnd.nextInt(0, 200)
            1 -> rnd.nextInt(200, 2_500)
            2 -> rnd.nextInt(2_500, 9_000)
            else -> rnd.nextInt(9_000, 30_000)
        }
        // A per-text mix: some texts are bracket- or markup-heavy, most prose-heavy.
        val proseBias = rnd.nextDouble()
        return buildString {
            while (length < target) {
                if (rnd.nextDouble() < proseBias) append(fragments[rnd.nextInt(3)]).append(' ')
                else append(fragments[rnd.nextInt(fragments.size)])
            }
        }
    }

    /**
     * Markup that vanishes, then 99 letters, then a token, placed so the first
     * head ends inside the token: the 100th preview character depends on how
     * the token is cut. Pins the "cut between two letters" rule.
     */
    private val cutInsideToken: List<String> = listOf(
        "~~", "**", "__", "``", "```", " ~~", "  x", "\n- x", "\n1. x", "\n> x", "## x", "[x](y)", "![x](y)",
        "<br>", "&lt;", "\u2028- x", "\r\n", "1.", "\t\t",
    ).flatMap { tok -> (0..8).map { shift -> "*".repeat(1949 - shift) + "a".repeat(99) + tok + "b".repeat(300) } }

    private fun corpus(): List<String> {
        val rnd = Random(261107)
        return fixtures + cutInsideToken + List(4000) { randomText(rnd) }
    }

    // ---- Tests ----

    @Test
    fun `the preview is exactly the old chain's, for every input`() {
        var viaHead = 0
        for ((n, text) in corpus().withIndex()) {
            PreviewText.longestChainInput.set(0)
            val now = PreviewText.clean(text)
            assertEquals("input #$n (${text.length} chars): ${text.take(80)}", Old.cleanPreview(text), now)
            if (PreviewText.longestChainInput.get() < text.length) viaHead++
        }
        // The corpus must actually exercise the head path, or the comparison proves little.
        assertTrue("only $viaHead inputs took the head path", viaHead > 1000)
    }

    @Test
    fun `extractTextPreview reads as before, scheduled fires and envelopes included`() {
        val fire = ScheduledTaskMarker(
            taskId = "11111111-2222-3333-4444-555555555555", label = "", nextFireAtMs = 1_791_024_000_000,
            prompt = "**Check** the\nbuild log", firedAtMs = 1_791_023_940_000, fireIndex = 2, remaining = 1,
            triggerLabel = "loop(60s×3)", insertedMidTask = false,
        ).xml
        val extra = listOf(fire, "<system-reminder>q</system-reminder>\n$fire", "  <scheduled_task", "<scheduled_taskX")
        for ((n, text) in (corpus().take(1500) + extra).withIndex()) {
            assertEquals("input #$n: ${text.take(80)}", Old.textPreview(text), ChatRepository.extractTextPreview(textRow(text)))
        }
    }

    @Test
    fun `a 100K reply runs the regexes on a bounded head with reused Matchers`() {
        val reply = buildString {
            var i = 0
            while (length < 100_000) {
                append("## Step ${i++}\n\nSome **prose** with a [link](https://e.com/$i) and `code`.\n")
                append("- point one\n- point two\n\n```kotlin\nval x = $i\n```\n\n")
            }
        }
        Old.matchers = 0
        Old.longestInput = 0
        val expected = Old.textPreview(reply)
        PreviewText.clean(reply) // warm this thread's Matchers
        val before = ReusedRegex.matchersCreated.get()
        PreviewText.longestChainInput.set(0)
        repeat(20) { assertEquals(expected, ChatRepository.extractTextPreview(textRow(reply))) }

        assertTrue("old chain ran on the whole reply", Old.longestInput == reply.length)
        assertEquals("old: one fresh Matcher per pattern per preview", 18, Old.matchers)
        assertTrue("new chain input ${PreviewText.longestChainInput.get()}", PreviewText.longestChainInput.get() <= 2048)
        assertEquals("a warmed thread builds no Matcher", before, ReusedRegex.matchersCreated.get())
        println("PERF-261107-01: ${reply.length}-char reply: old ${Old.matchers} Matchers over ${Old.longestInput} chars; " +
            "new 0 new Matchers, longest regex input ${PreviewText.longestChainInput.get()} chars")
    }

    @Test
    fun `no Regex is built on the preview's hot path`() {
        val repo = ProductionSources.read("data/repository/ChatRepository.kt")
        val clean = repo.substring(repo.indexOf("private fun cleanPreview(")).lineSequence().first()
        assertTrue(clean, clean.contains("PreviewText.clean(raw)"))
        assertFalse(clean.contains("Regex("))

        // In PreviewText, Regex appears only as ReusedRegex constants, never in a function body.
        val preview = ProductionSources.read("data/repository/PreviewText.kt")
        val bodies = preview.substring(preview.indexOf("fun clean("))
        assertFalse("a Regex built inside a function", Regex("""(?<!Reused)Regex\(""").containsMatchIn(bodies))
        val tags = ProductionSources.read("data/repository/InternalTags.kt")
        assertFalse("InternalTags builds a plain Regex", Regex("""(?<!Reused)Regex\(""").containsMatchIn(tags))
    }
}
