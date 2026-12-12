package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.provider.openai.ResponsesToolPairing
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-47] A Responses request must carry every tool output right after
 * the run of calls it answers. Port of iOS ResponsesToolPositionTests
 * (f482976dd, FIX-261114-15).
 *
 * Field report (2026-11-07): DeepSeek-V4.1-Flash, then the fallback
 * DeepSeek-V4-Pro, answered
 *     [400] No tool output found for tool call call_00_kzCG16VwEb9lcxHkKhiU8595.
 * on every request.
 *
 * Measured by the iOS session against api.deepseek.com/responses
 * (deepseek-flash, 2026-11-14), one tiny request per shape:
 *     call A, call B, out A, out B                      200
 *     call A, out A, call B, out B                      200
 *     call A, call B, out B, out A                      200
 *     call A, call B, out A, out B, assistant text      200
 *     call A, call B, out A              (B unanswered) 400 No tool output found ... B
 *     call A, call B, out A, USER, out B                400 No tool output found ... B
 *     call A, USER, out A                               400 No tool output found ... A
 *     call A, ASSISTANT TEXT, out A                     400 No tool output found ... A
 *     call A, ASSISTANT TEXT, call B, out A, out B      400 No tool output found ... A
 *     call A, user, assistant, out A (a later turn)     400 No tool output found ... A
 *     call A                             (request ends) 400 No tool output found ... A
 *     call A, out A, call A                             400 Duplicate 'call_id'
 *
 * [refusal] is a model of that rule, not the endpoint: these tests do not
 * call DeepSeek.
 */
class ResponsesToolPositionTest {

    private fun fc(id: String) =
        JSONObject().put("type", "function_call").put("call_id", id).put("name", "echo").put("arguments", "{}")
    private fun out(id: String, text: String = "ok") =
        JSONObject().put("type", "function_call_output").put("call_id", id).put("output", text)
    private fun user(t: String) = JSONObject().put("role", "user").put("content", t)
    private fun asst(t: String) = JSONObject().put("role", "assistant").put("content", t)
    private val rs get() = JSONObject().put("type", "reasoning").put("summary", JSONArray())
    private fun arr(vararg items: JSONObject) = JSONArray().apply { items.forEach { put(it) } }

    private fun list(items: JSONArray) = (0 until items.length()).map { items.getJSONObject(it) }

    /** One token per item, to compare orders at a glance. */
    private fun shape(items: JSONArray): String = list(items).joinToString(" ") { i ->
        val id = i.optString("call_id")
        when (i.optString("type")) {
            "function_call" -> "c$id"
            "function_call_output" ->
                (if (i.optString("output") == ResponsesToolPairing.PLACEHOLDER_OUTPUT) "p" else "o") + id
            "reasoning" -> "r"
            else -> if (i.optString("role") == "user") "U" else "A"
        }
    }

    /** What the measured endpoint refuses, in its own words. null = accepted. */
    private fun refusal(array: JSONArray): String? {
        val items = list(array)
        fun type(i: Int) = items[i].optString("type")
        val seenCalls = HashSet<String>()
        var i = 0
        while (i < items.size) {
            if (type(i) != "function_call") {
                if (type(i) == "function_call_output") {
                    return "No tool call found for function call output with call_id ${items[i].optString("call_id")}"
                }
                i++
                continue
            }
            val runIds = mutableListOf<String>()
            while (i < items.size && type(i) == "function_call") {
                val id = items[i].optString("call_id")
                if (!seenCalls.add(id)) return "Duplicate 'call_id': $id"
                runIds += id
                i++
            }
            val answered = HashSet<String>()
            while (i < items.size && type(i) == "function_call_output") {
                val id = items[i].optString("call_id")
                if (id !in runIds || !answered.add(id)) {
                    return "No tool call found for function call output with call_id $id"
                }
                i++
            }
            runIds.firstOrNull { it !in answered }?.let { return "No tool output found for tool call $it" }
        }
        return null
    }

    /** Refused as built with [refusedWith], accepted after the pass with [expected]. */
    private fun repaired(refusedWith: String, expected: String, vararg items: JSONObject): ResponsesToolPairing.Result {
        val input = arr(*items)
        val before = refusal(input)
        assertTrue("as built: $before", before != null && before.startsWith(refusedWith))
        val r = ResponsesToolPairing.sanitize(input)
        assertNull(refusal(r.items))
        assertEquals(expected, shape(r.items))
        assertTrue(r.changed)
        return r
    }

    private fun firstOutput(r: ResponsesToolPairing.Result) =
        list(r.items).first { it.optString("type") == "function_call_output" }.optString("output")

    @Test
    fun `a well formed request is returned as built`() {
        // The same array: a healthy chat keeps its prompt cache prefix.
        val healthy = listOf(
            arr(user("hi"), rs, fc("A"), fc("B"), out("A"), out("B"), user("next")),
            arr(user("hi"), rs, fc("A"), out("A"), rs, fc("B"), out("B"), asst("done")),
            arr(user("hi"), asst("let me look"), rs, fc("A"), out("A"), asst("done"), user("thanks")),
            arr(user("hi"), rs, fc("A"), fc("B"), out("B"), out("A"), user("next")),
        )
        for (input in healthy) {
            assertNull(refusal(input))
            val r = ResponsesToolPairing.sanitize(input)
            assertSame(shape(input), input, r.items)
            assertFalse(r.changed)
        }
    }

    @Test
    fun `a user message between two outputs - the outputs close up, the message follows`() {
        val r = repaired("No tool output found for tool call B", "U r cA cB oA oB U U",
            user("hi"), rs, fc("A"), fc("B"), out("A"), user("note"), out("B"), user("next"))
        assertEquals(1, r.movedOutputs)
    }

    @Test
    fun `a user message between a call and its output - the output moves up`() {
        repaired("No tool output found for tool call A", "U r cA oA U U",
            user("hi"), rs, fc("A"), user("note"), out("A"), user("next"))
    }

    @Test
    fun `assistant text between a call and its output - the output moves up`() {
        repaired("No tool output found", "U r cA oA A U",
            user("hi"), rs, fc("A"), asst("wait"), out("A"), user("next"))
    }

    @Test
    fun `assistant text between two calls of a turn - the calls stay one run, the text follows the outputs`() {
        repaired("No tool output found", "U r cA cB oA oB A U",
            user("hi"), rs, fc("A"), asst("and"), fc("B"), out("A"), out("B"), user("next"))
    }

    @Test
    fun `an output stored a turn later moves back to its call`() {
        repaired("No tool output found", "U r cA oA U A U",
            user("hi"), rs, fc("A"), user("next"), asst("ok"), out("A"), user("more"))
    }

    @Test
    fun `a request that ends on calls gets placeholders`() {
        val r = repaired("No tool output found", "U r cA cB pA pB", user("hi"), rs, fc("A"), fc("B"))
        assertEquals(listOf("A", "B"), r.placeholderCalls)
    }

    @Test
    fun `a request that ends on calls and a reasoning item gets placeholders too`() {
        repaired("No tool output found", "U r cA pA r", user("hi"), rs, fc("A"), rs)
    }

    @Test
    fun `an unanswered call inside a run is filled after the real outputs of the run`() {
        val r = repaired("No tool output found for tool call B", "U r cA cB oA pB U",
            user("hi"), rs, fc("A"), fc("B"), out("A"), user("next"))
        assertEquals(listOf("B"), r.placeholderCalls)
    }

    @Test
    fun `a call repeated later is dropped with the reasoning item that headed only it`() {
        val r = repaired("Duplicate 'call_id'", "U r cA oA U",
            user("hi"), rs, fc("A"), out("A"), rs, fc("A"), user("next"))
        assertEquals(listOf("A"), r.droppedDuplicateCalls)
    }

    @Test
    fun `a repeated call's own output is dropped with it, the first one wins`() {
        val r = repaired("Duplicate 'call_id'", "U r cA oA U",
            user("hi"), rs, fc("A"), out("A", "first"), rs, fc("A"), out("A", "second"), user("next"))
        assertEquals("first", firstOutput(r))
        assertEquals(listOf("A"), r.droppedDuplicateOutputs)
    }

    @Test
    fun `a second output for one call is dropped, the first one wins`() {
        val r = repaired("No tool call found", "U r cA oA U",
            user("hi"), rs, fc("A"), out("A", "first"), out("A", "second"), user("next"))
        assertEquals("first", firstOutput(r))
    }

    @Test
    fun `an output whose call is gone is dropped`() {
        val r = repaired("No tool call found", "U U", user("hi"), out("gone"), user("next"))
        assertEquals(listOf("gone"), r.droppedOrphanOutputs)
    }

    @Test
    fun `an output stored before its call moves behind it`() {
        repaired("No tool call found", "U r cA oA U", user("hi"), out("A"), rs, fc("A"), user("next"))
    }

    @Test
    fun `a reasoning item that still heads a call is kept when a duplicate beside it is dropped`() {
        // The duplicate is the first call under this head; the second call is new.
        repaired("Duplicate 'call_id'", "U r cA oA r cB oB U",
            user("hi"), rs, fc("A"), out("A"), rs, fc("A"), fc("B"), out("B"), user("next"))
    }

    @Test
    fun `two turns with no reasoning item between them stay two runs`() {
        // Healthy as built: returned untouched, not merged into cA cB oA oB.
        val healthy = arr(user("hi"), fc("A"), out("A"), fc("B"), out("B"), user("next"))
        assertSame(healthy, ResponsesToolPairing.sanitize(healthy).items)
        // ...and with a repair elsewhere in the request the turns still stay apart.
        repaired("Duplicate 'call_id'", "U cA oA cB oB U",
            user("hi"), fc("A"), out("A"), fc("A"), fc("B"), out("B"), user("next"))
    }

    @Test
    fun `a tool image carrier lands after the outputs of its run`() {
        // The carrier is a user item; it was stored between two outputs.
        repaired("No tool output found for tool call B", "U r cA cB oA oB U U",
            user("hi"), rs, fc("A"), fc("B"), out("A"), user("[image]"), out("B"), user("next"))
    }

    @Test
    fun `the request builder still ends in the pairing pass and no call is exempt for being last`() {
        val provider = ProductionSources.read("provider/openai/OpenAIProvider.kt")
        assertTrue(provider.contains("val paired = ResponsesToolPairing.sanitize(input)"))
        assertTrue(provider.contains("body.put(\"input\", paired.items)"))
        val code = ProductionSources.read("provider/openai/ResponsesToolPairing.kt")
            .lines().filterNot { it.trim().startsWith("*") || it.trim().startsWith("//") }.joinToString("\n")
        assertFalse(code.contains("trailing"))
    }
}
