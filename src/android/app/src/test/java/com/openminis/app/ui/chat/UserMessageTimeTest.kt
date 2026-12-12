package com.openminis.app.ui.chat

import com.openminis.app.IosSources
import com.openminis.app.backup.BackupExporter
import com.openminis.app.backup.BackupRecordMapper
import com.openminis.app.data.db.DatabaseVersionGuard
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.ZoneId

/**
 * [FIX-261029-09] GH #503: the time the model is told rides on each user prompt
 * ("[Current time: 2026-10-29 10:42 +08:00]"), stored with it, instead of the
 * date in the system prompt's Runtime context.
 */
class UserMessageTimeTest {

    // 2026-10-29 02:42:30 UTC
    private val t = 1_793_241_750_000L

    @Test fun `minute precision with the numeric offset`() {
        assertEquals("2026-10-29 10:42 +08:00", UserMessageTime.stamp(t, ZoneId.of("Asia/Shanghai")))
        assertEquals("2026-10-29 02:42 +00:00", UserMessageTime.stamp(t, ZoneId.of("UTC")))
        assertEquals("2026-10-28 22:42 -04:00", UserMessageTime.stamp(t, ZoneId.of("America/New_York")))
    }

    @Test fun `the note is appended after a blank line, the same every time`() {
        val s = "2026-10-29 10:42 +08:00"
        assertEquals("[Current time: 2026-10-29 10:42 +08:00]", UserMessageTime.note(s))
        assertEquals("hello\n\n[Current time: 2026-10-29 10:42 +08:00]", UserMessageTime.appending("hello", s))
        assertEquals("[Current time: 2026-10-29 10:42 +08:00]", UserMessageTime.appending("", s))
        assertEquals(UserMessageTime.appending("hi", s), UserMessageTime.appending("hi", s))
    }

    @Test fun `a person's prompt is stamped, a sub agent's callback is not`() {
        assertTrue(UserMessageTime.stamps("what time is it"))
        assertFalse(UserMessageTime.stamps(
            "<agent_callback kind=\"finished\" job=\"ab12cd34\" title=\"t\" status=\"done\">\n<result>r</result>\n</agent_callback>"))
        assertFalse(UserMessageTime.stamps("<agent_callback>"))
    }

    // ---- [PAR-261107-01] a scheduled fire is stamped like a person's prompt (GH #201) ----

    private val fire = com.openminis.app.scheduled.ScheduledTaskMarker(
        taskId = "t1", label = "daily", nextFireAtMs = null, prompt = "check the news").xml

    @Test fun `a scheduled fire is eligible, in every envelope shape`() {
        assertTrue(UserMessageTime.stamps("<scheduled_task id=\"x\" label=\"probe\" trigger=\"once(+60s)\">\ncheck\n</scheduled_task>"))
        assertTrue(UserMessageTime.stamps("<scheduled_task>check</scheduled_task>"))
        assertTrue("leading whitespace changes nothing", UserMessageTime.stamps("\n  <scheduled_task id=\"x\">check</scheduled_task>"))
        assertTrue("the real fire envelope", UserMessageTime.stamps(fire))
    }

    @Test fun `every agent_callback kind stays unstamped`() {
        for (kind in listOf("finished", "progress", "expiring", "interrupted", "scheduled", "unknown")) {
            assertFalse(kind, UserMessageTime.stamps(
                "<agent_callback kind=\"$kind\" job=\"ab12cd34\" title=\"t\" status=\"running\">\n<result>r</result>\n</agent_callback>"))
        }
    }

    @Test fun `hasText is asked about the task's own prompt`() {
        assertEquals("check the news", UserMessageTime.stampText(fire))
        assertEquals("check", UserMessageTime.stampText("<scheduled_task>check</scheduled_task>"))
        val empty = com.openminis.app.scheduled.ScheduledTaskMarker(taskId = "t1", label = "l", nextFireAtMs = null, prompt = "").xml
        assertFalse("a fire with no task prompt has no text", UserMessageTime.hasText(UserMessageTime.stampText(empty)))
        val prefilled = com.openminis.app.scheduled.ScheduledTaskMarker(taskId = "t1", label = "l", nextFireAtMs = null,
            prompt = "", prefilledTool = "shell").xml
        assertFalse("the prefill note is app-written, not task text", UserMessageTime.hasText(UserMessageTime.stampText(prefilled)))
        val inserted = com.openminis.app.scheduled.ScheduledTaskMarker(taskId = "t1", label = "l", nextFireAtMs = null,
            prompt = "summarise", insertedMidTask = true).xml
        assertEquals("the insertion reminder is app-written", "summarise", UserMessageTime.stampText(inserted))
        assertEquals("a person's prompt is its own text", "  hi \n", UserMessageTime.stampText("  hi \n"))
    }

    /** What userPromptSentTime decides, with the clock at [minute] past 10:00. */
    private fun sentTime(text: String, minute: Int, last: String?, helper: Boolean = false): String? {
        if (helper || !UserMessageTime.hasText(UserMessageTime.stampText(text)) || !UserMessageTime.stamps(text)) return null
        val now = ten + minute * 60_000L
        return if (UserMessageTime.isDue(now, last)) UserMessageTime.stamp(now, sh) else null
    }

    @Test fun `a scheduled fire follows the 15-minute rule with the delivery time`() {
        assertEquals("no stamp in the session yet", tenStamp, sentTime(fire, 0, null))
        assertNull("10 minutes after the last stamp", sentTime(fire, 10, tenStamp))
        assertNull("exactly 15 minutes after", sentTime(fire, 15, tenStamp))
        assertEquals("16 minutes after: the delivery time", UserMessageTime.stamp(ten + 16 * 60_000L, sh), sentTime(fire, 16, tenStamp))
        assertNull("a sub agent's session", sentTime(fire, 30, tenStamp, helper = true))
        assertNull("no task text", sentTime(
            com.openminis.app.scheduled.ScheduledTaskMarker(taskId = "t1", label = "l", nextFireAtMs = null, prompt = " ").xml, 30, tenStamp))
        assertNull("a sub agent's report, even when due", sentTime(
            "<agent_callback kind=\"finished\" job=\"ab12cd34\" title=\"t\" status=\"done\">\n<result>r</result>\n</agent_callback>", 30, tenStamp))
        assertNotNull("a person's text, as before", sentTime("hi", 16, tenStamp))
        assertNull("a person's text within 15 minutes, as before", sentTime("hi", 10, tenStamp))
    }

    @Test fun `a scheduled fire keeps the prompt sentence's promise`() {
        // "a user message without it was sent at most 15 minutes after the
        // latest stamp before it": a loop firing every minute, a person's
        // prompt now and then. Every unstamped message is within 15 minutes.
        var last: String? = null
        val stamped = mutableListOf<Int>()
        for (minute in 0..40) {
            val text = if (minute % 7 == 3) "how is it going?" else fire
            val st = sentTime(text, minute, last)
            if (st != null) { stamped += minute; last = st }
            else assertTrue("minute $minute", ten + minute * 60_000L - UserMessageTime.epochMillis(last!!)!! <= UserMessageTime.RESTAMP_INTERVAL_MS)
        }
        assertEquals("a fire every minute is stamped about every 16 minutes", listOf(0, 16, 32), stamped)
        assertTrue(UserMessageTime.PROMPT_SENTENCE.contains("so a user message without it was sent at most 15 minutes after the latest stamp before it."))
    }

    @Test fun `text only mentioning the envelope is a person's prompt`() {
        assertTrue(UserMessageTime.stamps("what does <scheduled_task> mean?"))
        assertTrue(UserMessageTime.stamps("<scheduled_tasks are confusing"))
        assertTrue(UserMessageTime.stamps("see <agent_callback> in the log"))
    }

    @Test fun `the eligibility rule leaves the other gates alone`() {
        assertFalse("attachments alone stay unstamped", UserMessageTime.hasText(""))
        assertTrue("stamps() alone does not decide", UserMessageTime.stamps(""))
        assertFalse("15:00 exactly is still not due", due(15 * 60))
        assertTrue("15:01 is due", due(15 * 60 + 1))
    }

    @Test fun `the time travels through backup under the iOS key`() {
        val m = MessageEntity(
            id = "m1", sessionId = "s1", role = "user", partsJson = "[]", createdAt = t, sortOrder = 0,
            sentTime = "2026-10-29 10:42 +08:00",
        )
        val rec = BackupExporter.messageRecord(m).jsonObject
        assertEquals("2026-10-29 10:42 +08:00", rec["sentTime"]?.jsonPrimitive?.content)
        assertEquals("2026-10-29 10:42 +08:00", BackupRecordMapper.message(rec)?.sentTime)
        assertNull(BackupExporter.messageRecord(m.copy(sentTime = null)).jsonObject["sentTime"])
        assertTrue("iOS RawMessage names the field sentTime",
            IosSources.declaring("struct RawMessage: ").contains("var sentTime: String? = nil"))
    }

    @Test fun `the note rides on the request copy, the same for the live turn and a rebuild`() {
        val s = "2026-10-29 10:42 +08:00"
        val plain = LLMMessage(role = LLMMessage.Role.USER, content = "hi")
        val live = UserMessageTime.withNote(plain, s)
        assertEquals("hi\n\n[Current time: 2026-10-29 10:42 +08:00]", live.content)
        val parts = LLMMessage(role = LLMMessage.Role.USER, content = "hi",
            contentParts = listOf(AgentContentPart.Text("hi")))
        val withParts = UserMessageTime.withNote(parts, s)
        // On the last text part after a blank line (a part of its own was
        // joined to the text with no separator on the wire).
        assertEquals(listOf(AgentContentPart.Text("hi\n\n[Current time: 2026-10-29 10:42 +08:00]")),
            withParts.contentParts)
        val image = AgentContentPart.ImageData(byteArrayOf(1, 2), "image/png")
        val imageOnly = LLMMessage(role = LLMMessage.Role.USER, content = "", contentParts = listOf(image))
        assertEquals(listOf(image, AgentContentPart.Text("[Current time: 2026-10-29 10:42 +08:00]")),
            UserMessageTime.withNote(imageOnly, s).contentParts)
        val textThenImage = LLMMessage(role = LLMMessage.Role.USER, content = "look",
            contentParts = listOf(AgentContentPart.Text("look"), image))
        assertEquals(listOf(AgentContentPart.Text("look\n\n[Current time: 2026-10-29 10:42 +08:00]"), image),
            UserMessageTime.withNote(textThenImage, s).contentParts)
        assertEquals(withParts, UserMessageTime.withNote(parts, s))
        assertEquals(plain, UserMessageTime.withNote(plain, null))
    }

    @Test fun `wiring - stored at the three prompt sites, re-sent from the row, no date in the system prompt`() {
        val vm = java.io.File(com.openminis.app.ProductionSources.mainRoot(), "ui/chat/ChatViewModel.kt").readText()
        assertTrue(vm.contains("chatRepository.appendMessage(activeSessionId, \"user\", userPartsJson, sentTime = sentTime)"))
        assertTrue(vm.contains("chatRepository.appendMessage(sid, \"user\", userPartsJson, sentTime = queuedSentTime)"))
        assertTrue(vm.contains("chatRepository.appendMessage(sid, \"user\", userPartsJson, sentTime = drainSentTime)"))
        assertTrue(vm.contains("return if (r == LLMMessage.Role.USER) UserMessageTime.withNote(msg, sentTime) else msg"))
        assertTrue(vm.contains("if (isHelper || !UserMessageTime.hasText(UserMessageTime.stampText(promptText)) || !UserMessageTime.stamps(promptText)) return null"))
        assertFalse(vm.contains("append(\"- Current date: \")"))
    }

    // ---- [FIX-261029-22] every 15 minutes, not every prompt ----

    private val sh = ZoneId.of("Asia/Shanghai")
    // 2026-10-29 10:00:00 +08:00
    private val ten = 1_793_239_200_000L
    private val tenStamp = "2026-10-29 10:00 +08:00"
    private fun due(seconds: Long, last: String? = tenStamp) = UserMessageTime.isDue(ten + seconds * 1000, last)

    @Test fun `the stamp round-trips to its minute`() {
        assertEquals(tenStamp, UserMessageTime.stamp(ten, sh))
        assertEquals(ten, UserMessageTime.epochMillis(tenStamp))
        assertEquals(15 * 60 * 1000L, UserMessageTime.RESTAMP_INTERVAL_MS)
    }

    @Test fun `boundaries - 0, 14-59 and 15-00 are not stamped, 15-01 is`() {
        assertFalse(due(0))
        assertFalse(due(14 * 60 + 59))
        assertFalse(due(15 * 60))
        assertTrue(due(15 * 60 + 1))
        assertTrue(due(3600))
        assertFalse(UserMessageTime.isDue(ten + 60_000, tenStamp, intervalMs = 120_000))
        assertTrue(UserMessageTime.isDue(ten + 121_000, tenStamp, intervalMs = 120_000))
    }

    @Test fun `no stamp yet, an unparseable stamp or a clock behind it - stamp`() {
        assertTrue(due(10, null))
        assertTrue(due(10, "garbage"))
        assertTrue(due(10, ""))
        assertTrue(due(10, "2026-10-29 10:00"))
        assertTrue(due(-60))
    }

    @Test fun `a time zone change compares absolute time, not the strings`() {
        val tokyoNow = UserMessageTime.stamp(ten + 10 * 60_000, ZoneId.of("Asia/Tokyo"))
        assertEquals("2026-10-29 11:10 +09:00", tokyoNow)
        assertEquals(ten + 10 * 60_000, UserMessageTime.epochMillis(tokyoNow))
        assertFalse(due(10 * 60))
        assertTrue(UserMessageTime.isDue(ten + 16 * 60_000, UserMessageTime.stamp(ten, ZoneId.of("America/New_York"))))
        // Sent at 10:00:50, stamped "10:00": measured from the minute the model reads.
        assertTrue(due(15 * 60 + 30, UserMessageTime.stamp(ten + 50_000, sh)))
    }

    // ---- [FIX-261029-23] no user text, no stamp ----

    @Test fun `an image or file alone has no text, an image with text has`() {
        assertFalse("image / file alone: no typed text", UserMessageTime.hasText(""))
        assertFalse("spaces and line breaks count as none", UserMessageTime.hasText(" \n\t \r\n"))
        assertTrue(UserMessageTime.hasText("what is this?"))
        assertTrue(UserMessageTime.hasText("  look \n"))
    }

    @Test fun `a message stamped before FIX-261029-23 without a text part still gets its note as its own part`() {
        // Option A: the stored sentTime goes out as it did, same bytes.
        val image = AgentContentPart.ImageData(byteArrayOf(1, 2), "image/png")
        val legacy = LLMMessage(role = LLMMessage.Role.USER, content = "", contentParts = listOf(image))
        val once = UserMessageTime.withNote(legacy, tenStamp)
        assertEquals(listOf(image, AgentContentPart.Text("[Current time: 2026-10-29 10:00 +08:00]")), once.contentParts)
        assertEquals(once, UserMessageTime.withNote(legacy, tenStamp))
    }

    @Test fun `wiring - one decision for every path, the prompt sentence`() {
        val vm = java.io.File(com.openminis.app.ProductionSources.mainRoot(), "ui/chat/ChatViewModel.kt").readText()
        assertTrue(vm.contains("return if (UserMessageTime.isDue(now, chatRepository.lastSentTime(sessionId))) UserMessageTime.stamp(now) else null"))
        assertTrue(vm.contains("val queuedSentTime = userPromptSentTime(sid, userText)"))
        assertTrue(vm.contains("val drainSentTime = userPromptSentTime(sid, userText)"))
        assertTrue(vm.contains("val sentTime = userPromptSentTime(activeSessionId, trimmed)"))
        assertEquals("only userPromptSentTime stamps", 1, vm.split("UserMessageTime.stamp(").size - 1)
        assertTrue(vm.contains("append(\"- \").append(UserMessageTime.PROMPT_SENTENCE).append(\"\\n\")"))
        assertFalse(vm.contains("Each user message ends with"))
        assertEquals(
            "A user message may end with [Current time: YYYY-MM-DD HH:MM ±HH:MM], the time it was sent. " +
                "It is added only when more than 15 minutes have passed since the previous one, " +
                "so a user message without it was sent at most 15 minutes after the latest stamp before it. " +
                "For the exact time now, run `date`.",
            UserMessageTime.PROMPT_SENTENCE,
        )
    }

    @Test fun `the database moved to 15 with a no-op downgrade`() {
        // FEAT-261104-02 moved it on to 16; 15 stays a handled downgrade target.
        assertTrue(DatabaseVersionGuard.CODE_DB_VERSION >= 15)
    }
}
