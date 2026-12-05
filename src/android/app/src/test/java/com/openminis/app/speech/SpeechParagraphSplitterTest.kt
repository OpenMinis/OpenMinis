package com.openminis.app.speech

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-tts-paragraph-pipeline] Read-aloud units are whole lines, not
 * sentences. What these pin: a paragraph is spoken as one request, short
 * lines merge, nothing is ever handed to an engine over the length cap, and —
 * whichever way the text arrives — no character is lost or spoken twice.
 */
class SpeechParagraphSplitterTest {

    private fun split(text: String, eager: Boolean = false): List<String> {
        val buffer = StringBuilder(text)
        return SpeechParagraphSplitter.extract(buffer, streaming = false, eager = eager).also {
            assertEquals("a terminal pass consumes the whole buffer", "", buffer.toString())
        }
    }

    /** The same text one character at a time, then the terminal pass a stream end runs. */
    private fun stream(text: String, eager: Boolean = false): List<String> {
        val buffer = StringBuilder()
        val units = mutableListOf<String>()
        for (c in text) {
            buffer.append(c)
            units += SpeechParagraphSplitter.extract(buffer, streaming = true, eager = eager)
        }
        units += SpeechParagraphSplitter.extract(buffer, streaming = false)
        assertEquals("nothing is left behind", "", buffer.toString())
        return units
    }

    // ── whole lines ──

    @Test
    fun `a paragraph is one unit however many sentences it has`() {
        assertEquals(listOf("第一句。第二句！第三句？"), split("第一句。第二句！第三句？"))
        assertEquals(
            listOf("One sentence. Another one! A third?"),
            split("One sentence. Another one! A third?"),
        )
    }

    @Test
    fun `a blank line ends a paragraph`() {
        assertEquals(listOf("段落一。", "段落二。"), split("段落一。\n\n段落二。\n"))
        assertEquals(listOf("para one", "para two"), split("para one\n\n\npara two"))
    }

    @Test
    fun `short lines merge into one unit`() {
        val list = "- 第一项：甲\n- 第二项：乙\n- 第三项：丙\n"
        assertEquals(listOf("- 第一项：甲\n- 第二项：乙\n- 第三项：丙"), split(list))

        val table = "| 名称 | 价格 |\n| --- | --- |\n| 苹果 | 5 元 |\n| 香蕉 | 3 元 |\n"
        assertEquals(listOf(table.trimEnd('\n')), split(table))
    }

    @Test
    fun `lines merge only up to the soft limit`() {
        val line = "字".repeat(60) + "\n"
        val text = line + line + line
        val units = split(text)
        assertEquals("60 + 60 is over the limit, so the second line closes the unit", 2, units.size)
        assertEquals(text.length, units.sumOf { it.length + 1 })
        assertTrue(units[0].startsWith("字".repeat(60) + "\n"))
    }

    // ── length caps ──

    @Test
    fun `a long line closes at its next sentence end past the hard limit`() {
        val sentence = "这是一句测试。"
        val text = sentence.repeat(60) // 420 chars on one line
        val units = split(text)
        assertEquals(2, units.size)
        assertEquals(SpeechParagraphSplitter.HARD_LIMIT + 1, units[0].length)
        assertEquals(text, units.joinToString(""))
        assertTrue(units.all { it.length <= SpeechParagraphSplitter.MAX_UNIT })
    }

    @Test
    fun `a line with no boundary at all is still cut at the cap`() {
        val units = split("字".repeat(1200))
        assertEquals(listOf(500, 500, 200), units.map { it.length })
    }

    @Test
    fun `nothing an engine receives is over the cap`() {
        val messy = (
            "无标点的长行".repeat(90) + "\n\n" +
                "https://example.com/" + "a".repeat(700) + "。\n\n" +
                "带逗号，".repeat(200) + "。\n\n" +
                "`" + "code()".repeat(120) + "`\n"
            )
        for (unit in split(messy) + stream(messy)) {
            assertTrue("unit of ${unit.length} chars: '${unit.take(30)}…'", unit.length <= SpeechParagraphSplitter.MAX_UNIT)
        }
    }

    // ── streaming ──

    @Test
    fun `an open line waits for its end while streaming`() {
        val line = "字".repeat(120)
        val buffer = StringBuilder(line.substring(0, 60))
        assertTrue(SpeechParagraphSplitter.extract(buffer, streaming = true).isEmpty())
        buffer.append(line.substring(60)) // the line is complete, but its end has not arrived
        assertTrue(SpeechParagraphSplitter.extract(buffer, streaming = true).isEmpty())
        assertEquals(line, buffer.toString())
        buffer.append("\n")
        assertEquals(listOf(line), SpeechParagraphSplitter.extract(buffer, streaming = true))
        assertEquals("", buffer.toString())
    }

    @Test
    fun `a short line waits for the paragraph it belongs to`() {
        val buffer = StringBuilder("段落一。")
        assertTrue(SpeechParagraphSplitter.extract(buffer, streaming = true).isEmpty())
        buffer.append("\n")
        // Complete, but short: the next line may belong to the same breath.
        assertTrue(SpeechParagraphSplitter.extract(buffer, streaming = true).isEmpty())
        assertEquals("段落一。\n", buffer.toString())
        buffer.append("\n段落二。")
        assertEquals(listOf("段落一。"), SpeechParagraphSplitter.extract(buffer, streaming = true))
        assertEquals("段落二。", buffer.toString())
    }

    @Test
    fun `what is cut from a stream is what the finished text gives`() {
        val longParagraph = "第二段比较长，" + "它一直在写，".repeat(40) + "然后结束了。"
        val text = "## 标题\n\n" +
            "第一段有三句话。这是第二句！还有第三句？\n列表如下：\n- 甲\n- 乙\n\n" +
            longParagraph + "\n\n" +
            "详见 https://example.com/a?b=1 这里的说明。"
        assertEquals(split(text), stream(text))
    }

    @Test
    fun `a digit-period at the end of a delta waits for the next one`() {
        val buffer = StringBuilder("价格是 28.")
        assertTrue(SpeechParagraphSplitter.extract(buffer, streaming = true, eager = true).isEmpty())
        buffer.append("98 元，") // "28.98" — not a boundary
        assertTrue(SpeechParagraphSplitter.extract(buffer, streaming = true, eager = true).isEmpty())
    }

    // ── eager: the idle player's fast start ──

    @Test
    fun `an idle player gets the first unit at its first sentence end`() {
        val buffer = StringBuilder()
        val units = mutableListOf<String>()
        for (c in "这是一句足够长的第一句话，用来测试快速起播。第二句短。") {
            buffer.append(c)
            units += SpeechParagraphSplitter.extract(buffer, streaming = true, eager = true)
        }
        assertEquals(listOf("这是一句足够长的第一句话，用来测试快速起播。"), units)
        assertEquals("第二句短。", buffer.toString())
    }

    @Test
    fun `eager applies to one unit only`() {
        val text = "这是第一句话，它已经足够长了呀，真的够长。第二句也够长了呀也够长了。第三句也够长了呀也够长了。"
        val units = split(text, eager = true)
        assertEquals(
            listOf("这是第一句话，它已经足够长了呀，真的够长。", "第二句也够长了呀也够长了。第三句也够长了呀也够长了。"),
            units,
        )
    }

    @Test
    fun `eager does not make tiny units`() {
        assertEquals(listOf("好的。第二句也够长了呀也够长了。"), split("好的。第二句也够长了呀也够长了。", eager = true))
    }

    // ── never cut through ──

    @Test
    fun `numbers are not split`() {
        assertEquals(listOf("圆周率是 3.14 左右。"), split("圆周率是 3.14 左右。", eager = true))
        assertEquals(listOf("总计 1,000,000 元。"), split("总计 1,000,000 元。", eager = true))
        assertEquals(listOf("版本 1.11.2 已发布。"), split("版本 1.11.2 已发布。", eager = true))
        assertEquals(listOf("用 node.js 运行，例如 e.g. 这样。"), split("用 node.js 运行，例如 e.g. 这样。", eager = true))
    }

    @Test
    fun `a url is not cut at its own punctuation`() {
        val text = "详见 https://example.com/a?b=1#c.d 的说明。"
        assertEquals(listOf(text), split(text, eager = true))
    }

    @Test
    fun `an ordered-list marker is not a sentence end`() {
        val units = split("1. 打开设置\n2. 点击关于\n3. 完成\n")
        assertEquals(1, units.size)
        assertTrue(units[0].startsWith("1. 打开设置"))
    }

    // ── non-body blocks ──

    @Test
    fun `a fenced code block is stepped over whole`() {
        assertEquals(
            listOf("说明：", "后文。"),
            split("说明：\n```kotlin\nval x = foo.bar()\n```\n后文。"),
        )
    }

    @Test
    fun `an open fence holds the buffer until it closes`() {
        val buffer = StringBuilder("说明：\n```python\nprint(1)\n")
        assertTrue(SpeechParagraphSplitter.extract(buffer, streaming = true).isEmpty())
        buffer.append("```\n后文。")
        assertEquals(listOf("说明："), SpeechParagraphSplitter.extract(buffer, streaming = true))
        assertEquals("后文。", buffer.toString())
    }

    @Test
    fun `a fence that never closes takes what follows it`() {
        assertEquals(listOf("前文。"), split("前文。\n```\ncode\n后文段落。"))
    }

    @Test
    fun `reasoning written as a tag is stepped over whole`() {
        val text = "<think>\n用户想要测试。\n让我想想。！？\n</think>\n\n正文第一段。！\n"
        assertEquals(listOf("正文第一段。！"), split(text))
        assertEquals(split(text), stream(text))
    }

    @Test
    fun `a tag in the middle of a sentence keeps the sentence`() {
        // A reply EXPLAINING the tag: only the tag goes (the sanitizer's job), the words stay.
        assertEquals(listOf("结果是把 <think> 当作结束"), split("结果是把 <think> 当作结束"))
    }

    // ── nothing lost, nothing twice ──

    @Test
    fun `every character of a reply is spoken exactly once`() {
        val text = (
            "第一段。第二句！\n\n" +
                "- 列表项一，带逗号。\n- 列表项二。\n\n" +
                "A paragraph in English, with a comma. And another sentence!\n" +
                "它跟着一行没有空行的文字？是的。\n\n" +
                "结尾。"
            )
        for (units in listOf(split(text), split(text, eager = true), stream(text), stream(text, eager = true))) {
            assertEquals(text.replace(Regex("\\s"), ""), units.joinToString("").replace(Regex("\\s"), ""))
        }
    }
}
