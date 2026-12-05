package com.openminis.app.speech

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-tts-paragraph-pipeline] The text stage of read-aloud, fed a
 * bubble's whole text as it grows. What these pin is that a reply is read
 * once, a retracted one is read again from its start, a bubble sealed
 * mid-run hands over what it still owed, and nothing that was received goes
 * unread while reading is on — not even the half-line a mute dropped.
 */
class ReadAloudFeedTest {

    private fun units(step: ReadAloudFeed.Step): List<String> =
        (step as? ReadAloudFeed.Step.Feed)?.units ?: emptyList()

    private fun restart(step: ReadAloudFeed.Step): Boolean =
        (step as? ReadAloudFeed.Step.Feed)?.restart == true

    private val sentence = "这是第一句，它已经足够长了呀，真的够长。"

    // -- growing text --

    @Test
    fun `a paragraph is a unit as soon as its blank line arrives`() {
        val feed = ReadAloudFeed()
        assertNull(feed.bubbleId)
        // The line is complete, the paragraph is not: short lines merge.
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "第一段。\n", live = true, eager = false))
        assertEquals(listOf("第一段。"), units(feed.onText("a", "第一段。\n\n", live = true, eager = false)))
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "第一段。\n\n第二段", live = true, eager = false))
        assertEquals(listOf("第二段。"), units(feed.onText("a", "第一段。\n\n第二段。\n\n", live = true, eager = false)))
        assertEquals("a", feed.bubbleId)
    }

    @Test
    fun `short lines merge until a blank line`() {
        val feed = ReadAloudFeed()
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "- 第一项\n- 第二项\n", live = true, eager = false))
        assertEquals(
            listOf("- 第一项\n- 第二项\n- 第三项"),
            units(feed.onText("a", "- 第一项\n- 第二项\n- 第三项\n\n", live = true, eager = false)),
        )
    }

    @Test
    fun `an idle player gets its first unit at a sentence end`() {
        val feed = ReadAloudFeed()
        val step = feed.onText("a", sentence + "第二句", live = true, eager = true)
        assertEquals(listOf(sentence), units(step))
        assertFalse(restart(step))
        // What is left waits for its paragraph like any other text.
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", sentence + "第二句。\n", live = true, eager = false))
        assertEquals(listOf("第二句。"), units(feed.onText("a", sentence + "第二句。\n\n", live = true, eager = false)))
    }

    @Test
    fun `an idle player does not hold a finished line for the next`() {
        val feed = ReadAloudFeed()
        // Nothing is queued: a short line is not merged with what may come.
        assertEquals(listOf("好的，如下。"), units(feed.onText("a", "好的，如下。\n", live = true, eager = true)))
        // Something is queued now: the list under it is one breath again.
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "好的，如下。\n- 第一项\n", live = true, eager = false))
    }

    @Test
    fun `the run ends with the open line spoken`() {
        val feed = ReadAloudFeed()
        assertEquals(listOf("第一段。"), units(feed.onText("a", "第一段。\n\n还有半行", live = true, eager = false)))
        assertEquals(listOf("还有半行"), units(feed.flush()))
        assertEquals(ReadAloudFeed.Step.None, feed.flush())
    }

    // -- bubbles --

    @Test
    fun `a new bubble is read from its first character and does not stop the speech`() {
        val feed = ReadAloudFeed()
        assertEquals(
            listOf("旧气泡第一段。"),
            units(feed.onText("a", "旧气泡第一段。\n\n旧气泡第二段", live = true, eager = false)),
        )
        val step = feed.onText("b", "新气泡。\n\n", live = true, eager = true)
        // The line the old bubble was still on goes first…
        assertEquals(listOf("旧气泡第二段", "新气泡。"), units(step))
        assertFalse("a bubble opened mid-run continues the reply", restart(step))
        assertEquals("b", feed.bubbleId)
    }

    @Test
    fun `the last chunks of a sealed bubble arrive with its final text`() {
        // The side channel is throttled: when a run seals a bubble and opens
        // another, the text past the last published chunk only ever turns up
        // in the canonical list.
        val feed = ReadAloudFeed()
        assertEquals(listOf("先看配置。"), units(feed.onText("a", "先看配置。\n\n结论是", live = true, eager = false)))
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "先看配置。\n\n结论是可以的。", live = false, eager = false))
        assertEquals(listOf("结论是可以的。"), units(feed.flush()))
    }

    // -- taken back and streamed again --

    @Test
    fun `a bubble that is re-streamed is read again from its start`() {
        val feed = ReadAloudFeed()
        feed.onText("a", "这是被撤回的第一段。\n\n还有第二句。", live = true, eager = false)
        val again = feed.onText("a", "重新", live = true, eager = false)
        assertTrue("nothing is a unit yet, but the old speech must still go", restart(again))
        assertTrue(units(again).isEmpty())
        val rest = feed.onText("a", "重新生成的第一段。\n\n", live = true, eager = false)
        assertEquals(listOf("重新生成的第一段。"), units(rest))
        assertFalse(restart(rest))
    }

    @Test
    fun `a bubble cleared for a retry is taken back before its new text arrives`() {
        // A retry empties the bubble first; the first re-streamed character
        // comes in a later delta.
        val feed = ReadAloudFeed()
        assertEquals(listOf("旧的第一段。"), units(feed.onText("a", "旧的第一段。\n\n", live = true, eager = false)))
        val cleared = feed.onText("a", "", live = true, eager = false)
        assertTrue(restart(cleared))
        assertTrue(units(cleared).isEmpty())
        val rest = feed.onText("a", "新的第一段。\n\n", live = true, eager = false)
        assertEquals(listOf("新的第一段。"), units(rest))
        assertFalse(restart(rest))
    }

    @Test
    fun `the opening of a re-streamed reply is not skipped as already spoken`() {
        // This is the bug: a length cursor saw "N chars handed over" and
        // dropped the first N characters of the new text.
        val feed = ReadAloudFeed()
        assertEquals(listOf(sentence + "后面还有。"), units(feed.onText("a", sentence + "后面还有。\n\n", live = true, eager = false)))
        val again = feed.onText("a", "重新开始的第一段。\n\n", live = true, eager = false)
        assertTrue(restart(again))
        // What the restart hands over is read in full, opening included.
        val spoken = StringBuilder(units(again).joinToString(""))
        spoken.append(units(feed.onText("a", "重新开始的第一段。\n\n重新开始的第二段。", live = true, eager = false)).joinToString(""))
        spoken.append(units(feed.flush()).joinToString(""))
        assertEquals("重新开始的第一段。重新开始的第二段。", spoken.toString())
    }

    @Test
    fun `a finished message whose final text differs is not a retraction`() {
        val feed = ReadAloudFeed()
        feed.onText("a", "流式出来的内容。\n\n", live = true, eager = false)
        // The canonical text lands cleaned up once the run is over.
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "整理后的内容。", live = false, eager = false))
    }

    @Test
    fun `a rewritten final text is not read again`() {
        val feed = ReadAloudFeed()
        assertEquals(listOf("第一段。"), units(feed.onText("a", "第一段。\n\n写到一半", live = true, eager = false)))
        // The turn failed and the message was replaced; the run is over.
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "第一段。\n\n（生成已中断）", live = false, eager = false))
        assertEquals("nothing of the streamed text is owed any more", ReadAloudFeed.Step.None, feed.flush())
    }

    @Test
    fun `a trailing newline dropped at run end changes nothing`() {
        val feed = ReadAloudFeed()
        assertEquals(listOf("最后一句。"), units(feed.onText("a", "最后一句。\n\n", live = true, eager = false)))
        assertEquals(ReadAloudFeed.Step.None, feed.onText("a", "最后一句。", live = false, eager = false))
    }

    // -- the buffer dropped by a stop --

    @Test
    fun `the half-line a stop dropped is still spoken when reading goes on`() {
        val feed = ReadAloudFeed()
        assertEquals(listOf("第一段。"), units(feed.onText("a", "第一段。\n\n半行还没", live = true, eager = false)))
        feed.wipe() // muted, or audio focus lost
        assertEquals(listOf("半行还没结束。"), units(feed.onText("a", "第一段。\n\n半行还没结束。\n\n", live = true, eager = false)))
    }

    @Test
    fun `a stop with nothing owed repeats nothing`() {
        val feed = ReadAloudFeed()
        feed.onText("a", "第一段。\n\n", live = true, eager = false)
        feed.wipe()
        assertEquals(listOf("第二段。"), units(feed.onText("a", "第一段。\n\n第二段。\n\n", live = true, eager = false)))
    }

    @Test
    fun `a stop right before the run ends still speaks the open line`() {
        val feed = ReadAloudFeed()
        feed.onText("a", "第一段。\n\n最后半句", live = true, eager = false)
        feed.wipe()
        assertEquals(listOf("最后半句"), units(feed.flush()))
    }

    @Test
    fun `a stop before a tool flush still speaks the lead-in`() {
        val feed = ReadAloudFeed()
        feed.onText("a", "让我先看看配置文件：", live = true, eager = false)
        feed.wipe()
        assertEquals(listOf("让我先看看配置文件："), units(feed.flush()))
    }

    @Test
    fun `a new bubble forgets what the old one was owed`() {
        val feed = ReadAloudFeed()
        feed.onText("a", "旧气泡第一段。\n\n旧气泡的半行", live = true, eager = false)
        feed.wipe()
        val step = feed.onText("b", "新气泡。\n\n", live = true, eager = false)
        assertEquals(listOf("新气泡。"), units(step))
        assertFalse(restart(step))
    }

    @Test
    fun `a reply that ended while reading was stopped is history`() {
        // Muted half-way, the reply went on and finished. Unmuting later
        // must not read the rest of it, here or at the next reply.
        val feed = ReadAloudFeed()
        feed.onText("a", "第一段。\n\n半行还没", live = true, eager = false)
        feed.wipe() // muted
        assertEquals(
            ReadAloudFeed.Step.None,
            feed.onText("a", "第一段。\n\n半行还没结束。\n\n后面还有一段。\n\n", live = false, eager = false),
        )
        assertEquals(ReadAloudFeed.Step.None, feed.flush())
        assertEquals(listOf("新回复。"), units(feed.onText("b", "新回复。\n\n", live = true, eager = false)))
    }

    // -- nothing lost, nothing twice --

    @Test
    fun `every character is spoken exactly once however the text arrives`() {
        val text = (
            "第一段。第二句！\n\n- 列表项一，带逗号。\n- 列表项二。\n\n" +
                "A paragraph in English, with a comma. And another sentence!\n" +
                "它跟着一行没有空行的文字？是的。\n\n" +
                "```kotlin\nval x = foo.bar()\n```\n\n<think>不该读。</think>结尾。"
        )
        val expected = (
            "第一段。第二句！- 列表项一，带逗号。- 列表项二。" +
                "A paragraph in English, with a comma. And another sentence!" +
                "它跟着一行没有空行的文字？是的。结尾。"
        )
        for (eager in listOf(false, true)) {
            val feed = ReadAloudFeed()
            val spoken = StringBuilder()
            // One character per delta, then the terminal pass.
            for (i in 1..text.length) {
                spoken.append(units(feed.onText("a", text.substring(0, i), live = true, eager = eager)).joinToString(""))
            }
            spoken.append(units(feed.flush()).joinToString(""))
            assertEquals(expected.replace(Regex("\\s"), ""), spoken.toString().replace(Regex("\\s"), ""))
        }
    }
}
