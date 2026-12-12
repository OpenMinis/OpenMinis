package com.openminis.app.agent

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * JVM unit tests for ToolLoopDetector. Each strategy gets its own isolated
 * detector instance so warning-bucket / history state doesn't bleed across
 * test methods.
 *
 * Notes on `expectedRecordWarnings`: the detector emits warnings via
 * `record()` once per `warningThreshold` call (i.e. at counts 10, 20, 30…).
 * Tests assert against that bucketed cadence, not on every call past
 * threshold, to mirror the real LLM-facing behavior.
 */
class ToolLoopDetectorTest {

    // ─── 1. generic_repeat ────────────────────────────────────────────────────

    @Test
    fun `generic_repeat does not warn under threshold`() {
        val detector = ToolLoopDetector()
        repeat(9) { i ->
            val pre = detector.check("file_read", mapOf("path" to "/foo"))
            assertEquals("call ${i + 1} should not be flagged pre-execution", Level.NONE, pre.level)
            val post = detector.record("file_read", mapOf("path" to "/foo"),
                result = "ok-$i", errorMessage = null)
            assertEquals("call ${i + 1} should not warn", Level.NONE, post.level)
        }
    }

    @Test
    fun `generic_repeat warns at threshold and uses bucketed throttle`() {
        val detector = ToolLoopDetector()
        var warnings = 0
        repeat(20) {
            detector.check("file_read", mapOf("path" to "/foo"))
            val post = detector.record("file_read", mapOf("path" to "/foo"),
                result = "ok", errorMessage = null)
            if (post.level == Level.WARNING) warnings++
        }
        // Expect warnings exactly at bucket boundaries: count 10, count 20 → 2.
        assertEquals("should emit exactly two warnings (buckets 10 and 20)", 2, warnings)
    }

    @Test
    fun `generic_repeat ignores poll tools`() {
        val detector = ToolLoopDetector()
        repeat(15) {
            val post = detector.record("command_status", mapOf("id" to "job-1"),
                result = "running", errorMessage = null)
            // Poll tool should follow the poll path; record() emits at >= warning
            // threshold, but the warning text must reference polling, not generic.
            if (post.level == Level.WARNING) {
                assertTrue("poll-path warning expected, got: ${post.message}",
                    post.message?.contains("Stop polling") == true)
            }
        }
    }

    @Test
    fun `generic_repeat is order-stable across param key reordering`() {
        // Two different Map iteration orders, same logical params → same hash,
        // so 5 of one + 5 of the other should land in the same bucket and warn.
        val a: Map<String, Any?> = linkedMapOf("a" to 1, "b" to 2)
        val b: Map<String, Any?> = linkedMapOf("b" to 2, "a" to 1)
        var warnings = 0
        val detector = ToolLoopDetector()
        repeat(5) {
            val r = detector.record("custom_tool", a, "ok", null)
            if (r.level == Level.WARNING) warnings++
        }
        repeat(5) {
            val r = detector.record("custom_tool", b, "ok", null)
            if (r.level == Level.WARNING) warnings++
        }
        assertEquals("identical-hash params should yield exactly one warning at count 10",
            1, warnings)
    }

    @Test
    fun `argsHash ignores tool_title counter suffix`() {
        // Repro of the DeepSeek V4 Flash live failure: every call carried a
        // `tool_title` like "Read /etc/hostname #1", "#2", … with the model's
        // own counter. Without filtering tool_title, each call's argsHash
        // differed, so 30 logically-identical reads produced zero warnings or
        // blocks. The fix excludes tool_title from argsHashFor.
        val detector = ToolLoopDetector()
        repeat(10) { i ->
            detector.record(
                toolName = "file_read",
                params = mapOf(
                    "path" to "/etc/hostname",
                    "tool_title" to "Read /etc/hostname #${i + 1}",
                ),
                result = "localhost",
                errorMessage = null,
            )
        }
        val pre = detector.check(
            "file_read",
            mapOf(
                "path" to "/etc/hostname",
                "tool_title" to "Read /etc/hostname #11",
            ),
        )
        assertTrue(
            "tool_title variation must NOT defeat repeat detection (got ${pre.level})",
            pre.level != Level.NONE,
        )
    }

    // ─── 2. unknown_tool_repeat ──────────────────────────────────────────────

    @Test
    fun `unknown_tool_repeat blocks at threshold`() {
        val detector = ToolLoopDetector()
        // 9 unknown-tool records: under threshold, the 10th check() must allow.
        repeat(9) {
            detector.record("foobar", emptyMap(),
                result = null, errorMessage = "Error: unknown tool: foobar")
        }
        val preUnder = detector.check("foobar", emptyMap())
        assertEquals("9 unknown records → still allowed", Level.NONE, preUnder.level)
        // Add the 10th unknown-tool record; next check() must block.
        detector.record("foobar", emptyMap(),
            result = null, errorMessage = "Error: unknown tool: foobar")
        val pre = detector.check("foobar", emptyMap())
        assertEquals(Level.CRITICAL, pre.level)
        assertTrue("message should mention foobar",
            pre.message?.contains("foobar") == true)
        assertTrue("message should mention block",
            pre.message?.contains("LOOP BLOCKED") == true)
    }

    @Test
    fun `unknown_tool_repeat resets on different tool name`() {
        val detector = ToolLoopDetector()
        repeat(10) {
            detector.record("foobar", emptyMap(),
                result = null, errorMessage = "unknown tool: foobar")
        }
        // 10 streaks of foobar, then one of bazquux → unknown-streak for foobar
        // is broken (the new tail entry has a different unknownToolName), so
        // check() must NOT escalate to CRITICAL via unknown_tool_repeat. A
        // generic_repeat warning may still fire from the prior identical args.
        detector.record("bazquux", emptyMap(),
            result = null, errorMessage = "unknown tool: bazquux")
        val preFoobar = detector.check("foobar", emptyMap())
        assertTrue("foobar streak interrupted; must not be CRITICAL",
            preFoobar.level != Level.CRITICAL)
    }

    @Test
    fun `unknown_tool_repeat parses tool not found wording`() {
        val detector = ToolLoopDetector()
        repeat(10) {
            detector.record("ghost", emptyMap(),
                result = null, errorMessage = "tool 'ghost' not found in registry")
        }
        val pre = detector.check("ghost", emptyMap())
        assertEquals(Level.CRITICAL, pre.level)
    }

    @Test
    fun `unknown_tool_repeat does not match unrelated error`() {
        val detector = ToolLoopDetector()
        repeat(10) {
            detector.record("file_read", mapOf("path" to "/x"),
                result = null, errorMessage = "Error: file not found: /x")
        }
        val pre = detector.check("file_read", mapOf("path" to "/x"))
        // generic_repeat would have warned, but no CRITICAL for unknown_tool here.
        assertNull("unrelated error must not be parsed as unknown-tool",
            pre.message?.takeIf { it.contains("unavailable tool") })
    }

    // ─── 3. known_poll_no_progress ───────────────────────────────────────────

    @Test
    fun `known_poll_no_progress warns at threshold`() {
        val detector = ToolLoopDetector()
        repeat(9) {
            detector.record("command_status", mapOf("id" to "job-1"),
                result = "running", errorMessage = null)
        }
        val preBefore = detector.check("command_status", mapOf("id" to "job-1"))
        assertEquals("9 prior records, streak=9, no warn yet",
            Level.NONE, preBefore.level)
        val post = detector.record("command_status", mapOf("id" to "job-1"),
            result = "running", errorMessage = null)
        assertEquals("10th record triggers WARNING", Level.WARNING, post.level)
        assertTrue(post.message?.contains("Stop polling") == true)
    }

    @Test
    fun `known_poll_no_progress blocks at critical threshold`() {
        val detector = ToolLoopDetector()
        repeat(20) {
            detector.record("command_status", mapOf("id" to "job-1"),
                result = "running", errorMessage = null)
        }
        // After 20 records the streak is 20; next check must block as CRITICAL.
        val pre = detector.check("command_status", mapOf("id" to "job-1"))
        assertEquals(Level.CRITICAL, pre.level)
        assertTrue(pre.message?.contains("Session execution blocked") == true)
    }

    @Test
    fun `known_poll_no_progress resets when result changes`() {
        val detector = ToolLoopDetector()
        repeat(9) {
            detector.record("command_status", mapOf("id" to "job-1"),
                result = "running", errorMessage = null)
        }
        // Result changed → progress observed; streak should break.
        detector.record("command_status", mapOf("id" to "job-1"),
            result = "completed", errorMessage = null)
        // Now even with the same args, no-progress streak = 1 (just the latest).
        val pre = detector.check("command_status", mapOf("id" to "job-1"))
        assertEquals("progress resets streak", Level.NONE, pre.level)
    }

    @Test
    fun `known_poll_no_progress recognizes process action poll`() {
        val detector = ToolLoopDetector()
        repeat(10) {
            detector.record("process",
                mapOf("action" to "poll", "id" to "p1"),
                result = "still_running", errorMessage = null)
        }
        // Streak now 10 → next check on the same poll args yields a WARNING.
        val pre = detector.check("process", mapOf("action" to "poll", "id" to "p1"))
        assertEquals(Level.WARNING, pre.level)
    }

    // ─── 4. global_circuit_breaker ───────────────────────────────────────────

    @Test
    fun `global_circuit_breaker blocks any tool at 30`() {
        val detector = ToolLoopDetector()
        // Use a non-poll tool to make sure the breaker — not the poll path —
        // is the one tripping. With identical args+results it'd otherwise
        // trip generic_repeat warnings only (warnings != block).
        repeat(30) {
            detector.record("custom_widget", mapOf("k" to "v"),
                result = "no-progress", errorMessage = null)
        }
        val pre = detector.check("custom_widget", mapOf("k" to "v"))
        assertEquals(Level.CRITICAL, pre.level)
        assertTrue("breaker message expected, got: ${pre.message}",
            pre.message?.contains("global circuit breaker") == true)
    }

    @Test
    fun `global_circuit_breaker does not trip when results vary`() {
        val detector = ToolLoopDetector()
        repeat(30) { i ->
            detector.record("custom_widget", mapOf("k" to "v"),
                result = "result-$i", errorMessage = null)
        }
        val pre = detector.check("custom_widget", mapOf("k" to "v"))
        // Each result distinct → no-progress streak = 1 → no breaker.
        assertTrue("breaker must not fire on varying results",
            pre.level != Level.CRITICAL ||
                pre.message?.contains("global circuit breaker") != true)
    }

    // ─── config / reset / hygiene ────────────────────────────────────────────

    @Test
    fun `reset clears history and warning buckets`() {
        val detector = ToolLoopDetector()
        repeat(10) {
            detector.record("file_read", mapOf("path" to "/foo"),
                result = "ok", errorMessage = null)
        }
        detector.reset()
        assertEquals(0, detector.historySnapshot().size)
        // After reset, 10 more identical calls should warn anew (buckets cleared).
        var warnings = 0
        repeat(10) {
            val r = detector.record("file_read", mapOf("path" to "/foo"),
                result = "ok", errorMessage = null)
            if (r.level == Level.WARNING) warnings++
        }
        assertEquals("first bucket should warn once after reset", 1, warnings)
    }

    @Test(expected = IllegalArgumentException::class)
    fun `config rejects warning gte critical`() {
        ToolLoopConfig(warningThreshold = 10, criticalThreshold = 10)
    }

    @Test(expected = IllegalArgumentException::class)
    fun `config rejects critical gte breaker`() {
        ToolLoopConfig(criticalThreshold = 30, globalCircuitBreakerThreshold = 30)
    }

    // [T-tool-title-reminder] Missing-title soft reminder: counted here, next to
    // the loop warnings, and due on the 1st, 11th, 21st… missing-title call.
    // Mirrors iOS ToolTitleReminderTests' cadence section.

    @Test
    fun `tool title reminder fires on 1st 11th 21st missing call only`() {
        val detector = ToolLoopDetector()
        val fired = mutableListOf<Int>()
        var missing = 0
        for (i in 1..40) {
            val titled = i % 4 == 0          // has a title → not counted
            val declared = i % 5 != 0        // MCP-style tool without tool_title → not counted
            val args = org.json.JSONObject().put("command", "ls")
            if (titled) args.put("tool_title", "Step $i")
            if (declared && !titled) missing++
            if (detector.recordToolTitle(args, declared) != null) fired.add(missing)
        }
        assertEquals(listOf(1, 11, 21), fired)
        assertEquals(24, missing)
    }

    @Test
    fun `tool title reminder returns the shared text and restarts after reset`() {
        val detector = ToolLoopDetector()
        val first = detector.recordToolTitle(org.json.JSONObject(), true)
        assertEquals(com.openminis.app.ui.chat.ToolTitleReminder.TEXT, first)
        assertNull(detector.recordToolTitle(org.json.JSONObject(), true))
        detector.reset()
        assertEquals(com.openminis.app.ui.chat.ToolTitleReminder.TEXT,
            detector.recordToolTitle(org.json.JSONObject(), true))
    }

    /** [FIX-261031-16] A title under `title` gets the wrong-key note every time. */
    @Test
    fun `tool title under the wrong key gets its own note on every call`() {
        val detector = ToolLoopDetector()
        val wrong = org.json.JSONObject().put("title", "T").put("command", "ls")
        repeat(5) {
            assertEquals(com.openminis.app.ui.chat.ToolTitleReminder.WRONG_KEY_TEXT, detector.recordToolTitle(wrong, true))
        }
        // Not counted as missing: the first really missing title still fires.
        assertEquals(com.openminis.app.ui.chat.ToolTitleReminder.TEXT,
            detector.recordToolTitle(org.json.JSONObject(), true))
        assertNull(detector.recordToolTitle(wrong, false))
    }

    @Test
    fun `tool title reminder period is configurable`() {
        val detector = ToolLoopDetector(ToolLoopConfig(toolTitleReminderEvery = 3))
        val fired = (1..7).filter { detector.recordToolTitle(org.json.JSONObject(), true) != null }
        assertEquals(listOf(1, 4, 7), fired)
    }

    @Test
    fun `tool title counting does not disturb loop warnings`() {
        val detector = ToolLoopDetector()
        var warned = false
        repeat(10) {
            detector.recordToolTitle(org.json.JSONObject(), true)
            val r = detector.record("file_read", mapOf("path" to "/foo"), result = "ok", errorMessage = null)
            if (r.level == Level.WARNING) warned = true
        }
        assertTrue(warned)
    }

    // ─── [FIX-261030-17] regression 4: repeated validation error ─────────────
    // GH #493: user_ask kept rejecting a confirm's filler `options` and the
    // model kept rephrasing the payload. Each retry differed a little, so
    // generic_repeat (identical args, 10 calls) never fired. The same
    // validation error three times in a row from one tool now gets a stop
    // warning appended; the existing thresholds are untouched.

    private val confirmTakesNoOptions = "Error: questions[0] is a confirm: it takes no `options` (the card shows " +
        "Cancel / Allow). Put the exact action in `question` and the consequence in `impact`."

    private fun confirmArgs(i: Int): Map<String, Any?> = mapOf(
        "questions" to listOf(mapOf(
            "type" to "confirm", "question" to "Delete build output (attempt $i)?",
            "options" to listOf(mapOf("label" to "Allow"), mapOf("label" to "Cancel")),
        )),
    )

    @Test
    fun `regression 4 - the same user_ask validation error 3 times in a row brings a stop warning`() {
        val detector = ToolLoopDetector()
        val results = (1..3).map { i ->
            assertEquals(Level.NONE, detector.check("user_ask", confirmArgs(i)).level)
            detector.record("user_ask", confirmArgs(i), result = null, errorMessage = confirmTakesNoOptions)
        }
        assertEquals("1st rejection: no warning", Level.NONE, results[0].level)
        assertEquals("2nd rejection: no warning", Level.NONE, results[1].level)
        assertEquals("3rd rejection: warning", Level.WARNING, results[2].level)
        assertEquals(
            "[LOOP WARNING] user_ask rejected the same field 3 times in a row; " +
                "stop rephrasing the payload and report the problem instead.",
            results[2].message,
        )
    }

    @Test
    fun `regression 4 - the warning repeats every third rejection and counts the same error at another index`() {
        val detector = ToolLoopDetector()
        val warnedAt = (1..7).filter { i ->
            val err = confirmTakesNoOptions.replace("questions[0]", "questions[${i % 2}]")
            detector.record("user_ask", confirmArgs(i), result = null, errorMessage = err).level == Level.WARNING
        }
        assertEquals(listOf(3, 6), warnedAt)
    }

    @Test
    fun `regression 4 - different errors, a success in between, or another tool's error reset the streak`() {
        val other = "Error: questions[0].options needs at least 2 genuinely different choices."
        val alternating = ToolLoopDetector()
        val alt = (1..6).map { i ->
            alternating.record("user_ask", confirmArgs(i), result = null,
                errorMessage = if (i % 2 == 0) other else confirmTakesNoOptions).level
        }
        assertTrue("different errors never form a streak: $alt", alt.all { it == Level.NONE })

        val withSuccess = ToolLoopDetector()
        withSuccess.record("user_ask", confirmArgs(1), result = null, errorMessage = confirmTakesNoOptions)
        withSuccess.record("user_ask", confirmArgs(2), result = null, errorMessage = confirmTakesNoOptions)
        withSuccess.record("user_ask", confirmArgs(3), result = "[{\"status\":\"approved\"}]", errorMessage = null)
        val afterSuccess = withSuccess.record("user_ask", confirmArgs(4), result = null, errorMessage = confirmTakesNoOptions)
        assertEquals("a success resets the streak", Level.NONE, afterSuccess.level)

        val otherTool = ToolLoopDetector()
        otherTool.record("user_ask", confirmArgs(1), result = null, errorMessage = confirmTakesNoOptions)
        otherTool.record("file_read", mapOf("path" to "/a"), result = "ok", errorMessage = null)
        otherTool.record("user_ask", confirmArgs(2), result = null, errorMessage = confirmTakesNoOptions)
        val third = otherTool.record("user_ask", confirmArgs(3), result = null, errorMessage = confirmTakesNoOptions)
        assertEquals("other tools' calls in between neither count nor reset", Level.WARNING, third.level)
    }

    @Test
    fun `regression 4 - offload invalid_args envelopes count, ordinary failures do not`() {
        val invalid = ToolLoopDetector()
        val envelope = { cmd: String ->
            "{\"action\":\"log\",\"error\":{\"code\":\"invalid_args\",\"message\":\"unknown option: --metadata. " +
                "log accepts --type, --value\"},\"ok\":false,\"tool\":\"apple-healthkit\"} ($cmd)"
        }
        val inv = (1..3).map { i ->
            invalid.record("shell_execute", mapOf("command" to "apple-healthkit log --metadata x$i"),
                result = envelope("try $i"), errorMessage = null).level
        }
        assertEquals(listOf(Level.NONE, Level.NONE, Level.WARNING), inv)

        val failing = ToolLoopDetector()
        val fails = (1..5).map { i ->
            failing.record("shell_execute", mapOf("command" to "grep -q needle$i file"),
                result = null, errorMessage = "Error: command exited with status 1").level
        }
        assertTrue("non-validation failures are not this warning: $fails", fails.all { it == Level.NONE })
    }

    @Test
    fun `regression 4 - existing thresholds are unchanged`() {
        val c = ToolLoopConfig()
        assertEquals(listOf(10, 10, 20, 30, 30), listOf(c.warningThreshold, c.unknownToolThreshold,
            c.criticalThreshold, c.globalCircuitBreakerThreshold, c.historySize))
    }
}
