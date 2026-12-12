package com.openminis.app.provider.openai

import org.json.JSONArray
import org.json.JSONObject

/**
 * [T-android-responses-orphan-tool-output] Last gate before a Responses
 * request goes out: every `function_call_output` must answer a
 * `function_call` with the same `call_id` in the array, at most once, and every
 * `function_call` must be answered, right after its run of calls. Port of iOS
 * `sanitizeResponsesToolPairing` (bc142f750, first-output-wins from ffbed35ca).
 *
 * Why it is needed: the Responses builder emitted `function_call_output`
 * unconditionally. An upstream answers a stranded one with
 *     No tool call found for function call output with call_id call_… .
 * and, because the request is rebuilt from the same history every time, the
 * 400 repeated on every retry and every fallback model until the chat was
 * cleared (the iOS field report). ChatViewModel's history repair catches most
 * orphans one layer up, but it works on stored ids while this sees exactly the
 * ids the request carries (split on "|" and capped), and it cannot see every
 * source of a stranded or duplicated result (a retry, resume or restore that
 * left an extra result row).
 *
 * [FIX-261114-47] The pass also repairs POSITION (port of iOS f482976dd,
 * FIX-261114-15). It used to compare sets of ids only, so an output that
 * existed but did not directly follow its calls went out as built. Measured
 * against DeepSeek's Responses endpoint (2026-11-14): it accepts
 * `call xN, output xN` (outputs in any order, and call/output pairs one after
 * another) and refuses, with `No tool output found for tool call ...`,
 *  - a user or assistant item between a run of calls and its outputs, or
 *    between two outputs of one run (a queued message, a note stored with the
 *    results, text the model wrote after its calls);
 *  - an output stored in a later turn;
 *  - a request that ENDS on calls;
 * and a call_id used by two calls with `Duplicate 'call_id'`.
 *
 * Repair (the outputs are taken out and put back by id), same rules as iOS:
 *  - each run of `function_call` items is followed at once by one output per
 *    call: the first output found for that id, wherever it was, else a
 *    placeholder. Deleting the call instead would silently discard the
 *    assistant's own turn. Real outputs keep the order they were built in,
 *    then the placeholders in call order;
 *  - assistant text between the calls of one run is kept, after the run's
 *    outputs, so the calls stay one run under their reasoning head;
 *  - a second function_call with the same call_id is DROPPED - the first one
 *    wins (#512). A scheduled task's prefilled call (call_sched_*) was stored
 *    on two consecutive assistant turns, and DeepSeek answered every later
 *    request with `400 Duplicate 'call_id'`. Renaming the copy does not work:
 *    it never had an output of its own, so the upstream then says
 *    `No tool output found for tool call <id>-2` (measured, issue #512 §2).
 *    A reasoning item left with nothing to head is dropped with it. The Chat
 *    Completions path renames instead, which is valid there because
 *    ChatCompletionsToolPairing then answers the renamed call in place;
 *  - outputs left over are DROPPED: a second output for a call_id (the first
 *    one wins, as in the Chat Completions path) and an output whose call is
 *    not in the request - nothing can reconstruct the call;
 *  - the trailing run of calls is no longer exempt: the endpoint refuses a
 *    request that ends on calls, so a placeholder there turns a certain 400
 *    into a request that works.
 *
 * Calls that follow an output start a new run, so `call A, out A, call B,
 * out B` with no reasoning item between the turns stays two runs (the iOS pass
 * merges them into one; that is accepted by the endpoint but changes a healthy
 * request).
 *
 * Nothing else moves. A request that is already well formed is returned as
 * built (the same array), so healthy chats keep their prompt cache prefix.
 * Tool-image carriers ([T-android-responses-toolresult-image-split]) are user
 * items: they close a run like any other, and so land after its outputs.
 */
internal object ResponsesToolPairing {

    const val PLACEHOLDER_OUTPUT =
        "Tool execution result is unavailable (history was truncated or interrupted)."

    class Result(
        val items: JSONArray,
        val droppedOrphanOutputs: List<String>,
        val droppedDuplicateOutputs: List<String>,
        val placeholderCalls: List<String>,
        /** Ids of a function_call repeated later in the array; the copies are dropped. */
        val droppedDuplicateCalls: List<String> = emptyList(),
        /** Outputs that were kept but no longer follow the item they followed. */
        val movedOutputs: Int = 0,
        /** True when [items] is not the array that came in. */
        val changed: Boolean = false,
    )

    /** What goes out: an item of the input ([index] >= 0), or a placeholder for [callId]. */
    private class Emit(val index: Int, val callId: String? = null)

    fun sanitize(items: JSONArray): Result {
        val n = items.length()
        fun obj(i: Int): JSONObject? = items.optJSONObject(i)
        fun type(i: Int): String = obj(i)?.optString("type").orEmpty()
        // The id of a call or an output; null for an item that carries none.
        fun callId(i: Int): String? = obj(i)?.takeIf { it.has("call_id") }?.optString("call_id")

        // The first output and the first call of every id.
        val outputIndex = HashMap<String, Int>()
        val firstCall = HashMap<String, Int>()
        val duplicateOutputs = mutableListOf<String>()
        for (i in 0 until n) {
            val id = callId(i) ?: continue
            when (type(i)) {
                "function_call" -> if (id !in firstCall) firstCall[id] = i
                "function_call_output" -> if (id !in outputIndex) outputIndex[id] = i else duplicateOutputs += id
            }
        }

        val plan = ArrayList<Emit>(n + 4)
        val run = mutableListOf<String>()      // call ids of the run being emitted
        val deferred = mutableListOf<Int>()    // assistant text met inside the run
        val placeholders = mutableListOf<String>()
        val duplicateCalls = mutableListOf<String>()
        // Plan position of a reasoning item whose only call was dropped as a duplicate.
        var headlessReasoning = -1
        // An output was met after the run's calls: the next call starts a new run.
        var runAnswered = false

        fun closeRun() {
            // Real outputs in the order they were built (the endpoint takes any
            // order, and a healthy request must not change), then the
            // placeholders in call order.
            val found = mutableListOf<Int>()
            val missing = mutableListOf<String>()
            for (id in run) outputIndex.remove(id)?.let { found += it } ?: run { missing += id }
            found.sorted().forEach { plan += Emit(it) }
            missing.forEach { plan += Emit(-1, it) }
            placeholders += missing
            run.clear()
            runAnswered = false
            deferred.forEach { plan += Emit(it) }
            deferred.clear()
        }
        fun dropHeadlessReasoning() {
            if (headlessReasoning >= 0 && headlessReasoning == plan.size - 1) plan.removeAt(plan.size - 1)
            headlessReasoning = -1
        }

        for (i in 0 until n) {
            val kind = type(i)
            val id = callId(i)
            if (kind == "function_call_output" && id != null) {
                if (run.isNotEmpty()) runAnswered = true
                continue
            }
            if (kind == "function_call" && id != null) {
                if (firstCall[id] != i) {
                    duplicateCalls += id
                    val last = plan.lastOrNull()
                    if (run.isEmpty() && last != null && last.index >= 0 && type(last.index) == "reasoning") {
                        headlessReasoning = plan.size - 1
                    }
                    continue
                }
                headlessReasoning = -1
                // `call A, out A, call B, out B` is two runs, as built. Without
                // this the pass would merge them into `A B, out A, out B`:
                // accepted, but a healthy request would change.
                if (runAnswered) closeRun()
                plan += Emit(i)
                run += id
                continue
            }
            val isAssistantText = kind != "reasoning" && obj(i)?.optString("role") == "assistant"
            if (isAssistantText && run.isNotEmpty()) {
                deferred += i
                continue
            }
            closeRun()
            if (isAssistantText) headlessReasoning = -1 else dropHeadlessReasoning()
            plan += Emit(i)
        }
        closeRun()
        dropHeadlessReasoning()

        // Already well formed: every item kept, in its place.
        if (plan.size == n && plan.indices.all { plan[it].index == it }) {
            return Result(items, emptyList(), emptyList(), emptyList())
        }

        // What is left in the map was never claimed by a call.
        val orphans = outputIndex.keys.filter { it !in firstCall }.sorted()
        val moved = plan.indices.count { at ->
            val i = plan[at].index
            i >= 0 && type(i) == "function_call_output" && (at == 0 || plan[at - 1].index != i - 1)
        }
        val out = JSONArray()
        for (emit in plan) {
            if (emit.index >= 0) {
                out.put(items.get(emit.index))
            } else {
                out.put(
                    JSONObject().apply {
                        put("type", "function_call_output")
                        put("call_id", emit.callId)
                        put("output", PLACEHOLDER_OUTPUT)
                    },
                )
            }
        }
        return Result(out, orphans, duplicateOutputs, placeholders, duplicateCalls, moved, changed = true)
    }
}
