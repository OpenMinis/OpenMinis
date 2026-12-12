package com.openminis.app.agent.jobs

import com.openminis.app.data.db.MessageEntity
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.logging.AppLogger
import org.json.JSONArray
import org.json.JSONObject

// [T-subagent-termination] How a sub agent run ended, recorded on the CHILD
// session so it can be read back after the fact. Port of iOS
// Agent/Jobs/SubAgentTermination.swift (76b9b0428), same semantics and the
// same snake_case wire fields.
//
// Before this, the reason a run ended lived only in the in-memory
// AgentJobRegistry (gone after a restart) and in the parent's tool_result
// JSON. The child session carried nothing, and every abnormal ending - an
// empty model reply, a request that failed after its retries, a cancel from
// the parent, the budget cut, the app being killed - left the same transcript:
// the last message is a tool result. Field report 2026-10-04 (iOS bundle):
// 10 of 72 sub agent sessions "ended on a tool result" with no way to tell why.
//
// One record per child session, device-local JSON (not synced: it describes
// a run on this device). Written `running` when the run starts and finalised
// when it ends; a record still `running` whose run is no longer alive is
// reported as `interrupted` - the app-killed case, which has no ending path to
// write from.

data class SubAgentTermination(
    val sessionId: String,
    val jobId: String,
    val parentSessionId: String?,
    val reason: Reason,
    val detail: String? = null,
    /** `name "title"` of the child's last tool call. */
    val lastTool: String? = null,
    /** success | failed | cancelled | running */
    val lastToolStatus: String? = null,
    val lastToolSummary: String? = null,
    /** No final answer, but the agent did write something before it ended. */
    val partialOutputAvailable: Boolean = false,
    /** The one-shot closing request was sent (see the agent loop). */
    val closingAttempted: Boolean = false,
    val delivery: Delivery? = null,
    val deliveryDetail: String? = null,
    val startedAtMs: Long,
    val endedAtMs: Long? = null,
    /**
     * [FEAT-261028-04] The run's original `max_minutes`, so a resume after the
     * app was killed runs on the budget it was delegated with. Null for a
     * record written before this field existed.
     */
    val budgetMinutes: Int? = null,
    /**
     * [FEAT-261028-04] When the parent was told this run was cut off (the
     * `interrupted` callback after a restart). Set once; a resumed run gets a
     * fresh record, so a second kill is reported again.
     */
    val interruptNotifiedAtMs: Long? = null,
    /**
     * [FIX-261102-14] The run reached the end of its time budget, whether or
     * not its wrap-up answered, so the parent may carry it on.
     */
    val timeBudgetEnded: Boolean = false,
    /**
     * [FIX-261102-14] Minutes of budget this child has had in all its runs,
     * extensions included, against the 60 minute total.
     */
    val spentMinutes: Int = 0,
    /** [FEAT-261102-05] What the runs before this one used of the total. */
    val priorMinutes: Int = 0,
) {
    /**
     * [FIX-261102-14] Of the 60 minute total. A record from before [spentMinutes] has its budget.
     * [FEAT-261102-05] A run that answered inside its time counts the time it
     * took: a child given 60 min that answered in two could otherwise never go
     * on. Any other run counts what it was given.
     */
    fun usedMinutes(): Int {
        if (reason == Reason.COMPLETED && !timeBudgetEnded && endedAtMs != null) {
            return priorMinutes + SubAgentResume.minutesUsed(endedAtMs - startedAtMs)
        }
        return maxOf(spentMinutes, budgetMinutes ?: 0)
    }

    fun minutesLeft(): Int = (SubAgentBudgetClock.MAX_TOTAL_MINUTES - usedMinutes()).coerceAtLeast(0)

    enum class Reason(val wire: String) {
        RUNNING("running"),
        /** Ended with a final answer. */
        COMPLETED("completed"),
        /** The time budget ran out without a final answer. */
        TIMEOUT("timeout"),
        /** Ended with no answer right after a failed tool call. */
        TOOL_ERROR("tool_error"),
        /** Stopped by the user, the parent, or the parent's Stop. */
        CANCELLED("cancelled"),
        /** Still recorded as running, but the run is gone (app killed). */
        INTERRUPTED("interrupted"),
        /** The model request failed, or the model returned no text. */
        MODEL_ERROR("model_error"),
        /**
         * [PAR-261111-04] The model's stream went silent mid-request (the stall
         * watchdog cut it) and the retries ran out. Told apart from
         * [MODEL_ERROR], which reported it as "the model returned no text"
         * (iOS cc7bae0a8 / FIX-261107-22, Windows 47d9d7a73).
         */
        STALLED("stalled"),
        /**
         * [FIX-261119-03] The run's last reply reached the model's output token
         * limit (finish_reason `length` / `max_tokens`) and was cut off. Told
         * apart from [MODEL_ERROR]: nothing failed, the text written up to the
         * cut is handed to the parent, and the way on is to resume the child so
         * it finishes the reply.
         */
        OUTPUT_TRUNCATED("output_truncated"),
        ;

        companion object {
            fun fromWire(v: String?): Reason? = entries.firstOrNull { it.wire == v }
        }
    }

    /** How the result reached the parent. */
    enum class Delivery(val wire: String) {
        /** Wait mode: the result was the delegation call's own return value. */
        INLINE("inline"),
        /** Background mode: finished, the callback has not reached the parent yet. */
        PENDING("pending"),
        /** Background mode: the callback started a turn in the parent. */
        DELIVERED("delivered"),
        /** Background mode: accepted into the parent's prompt queue. */
        QUEUED("queued"),
        /** Background mode: the callback could not be delivered. */
        FAILED("failed"),
        ;

        companion object {
            fun fromWire(v: String?): Delivery? = entries.firstOrNull { it.wire == v }
        }
    }

    val isTerminal: Boolean get() = reason != Reason.RUNNING

    /**
     * The snake_case fields shared by `minis-sessions-cli status` and the
     * parent's delegation payload. Byte-compatible key names with iOS.
     */
    fun payload(): JSONObject = JSONObject().also { o -> putPayload(o) }

    /** Merge [payload] into [into]. */
    fun putPayload(into: JSONObject): JSONObject {
        into.put("termination_reason", reason.wire)
        into.put("partial_output_available", partialOutputAvailable)
        into.put("closing_attempted", closingAttempted)
        detail?.let { into.put("termination_detail", it) }
        lastTool?.let { into.put("last_tool_name", it) }
        lastToolStatus?.let { into.put("last_tool_status", it) }
        lastToolSummary?.let { into.put("last_tool_result", it) }
        delivery?.let { into.put("delivery_state", it.wire) }
        deliveryDetail?.let { into.put("delivery_detail", it) }
        endedAtMs?.let { into.put("ended_at", iso8601(it)) }
        if (timeBudgetEnded) into.put("time_budget_ended", true)
        return into
    }

    /** Storage form (camelCase, like iOS's Codable record). */
    fun toJson(): JSONObject = JSONObject()
        .put("sessionId", sessionId)
        .put("jobId", jobId)
        .put("reason", reason.wire)
        .put("partialOutputAvailable", partialOutputAvailable)
        .put("closingAttempted", closingAttempted)
        .put("startedAt", startedAtMs)
        .also { o ->
            parentSessionId?.let { o.put("parentSessionId", it) }
            detail?.let { o.put("detail", it) }
            lastTool?.let { o.put("lastTool", it) }
            lastToolStatus?.let { o.put("lastToolStatus", it) }
            lastToolSummary?.let { o.put("lastToolSummary", it) }
            delivery?.let { o.put("delivery", it.wire) }
            deliveryDetail?.let { o.put("deliveryDetail", it) }
            endedAtMs?.let { o.put("endedAt", it) }
            budgetMinutes?.let { o.put("budgetMinutes", it) }
            interruptNotifiedAtMs?.let { o.put("interruptNotifiedAt", it) }
            if (timeBudgetEnded) o.put("timeBudgetEnded", true)
            if (spentMinutes > 0) o.put("spentMinutes", spentMinutes)
            if (priorMinutes > 0) o.put("priorMinutes", priorMinutes)
        }

    companion object {
        fun fromJson(o: JSONObject): SubAgentTermination? {
            val sid = o.optString("sessionId").ifEmpty { return null }
            val reason = Reason.fromWire(o.optString("reason")) ?: return null
            fun opt(k: String): String? = if (o.has(k) && !o.isNull(k)) o.optString(k) else null
            return SubAgentTermination(
                sessionId = sid,
                jobId = o.optString("jobId"),
                parentSessionId = opt("parentSessionId"),
                reason = reason,
                detail = opt("detail"),
                lastTool = opt("lastTool"),
                lastToolStatus = opt("lastToolStatus"),
                lastToolSummary = opt("lastToolSummary"),
                partialOutputAvailable = o.optBoolean("partialOutputAvailable", false),
                closingAttempted = o.optBoolean("closingAttempted", false),
                delivery = Delivery.fromWire(opt("delivery")),
                deliveryDetail = opt("deliveryDetail"),
                startedAtMs = o.optLong("startedAt", 0L),
                endedAtMs = if (o.has("endedAt")) o.optLong("endedAt") else null,
                budgetMinutes = if (o.has("budgetMinutes")) o.optInt("budgetMinutes") else null,
                interruptNotifiedAtMs = if (o.has("interruptNotifiedAt")) o.optLong("interruptNotifiedAt") else null,
                timeBudgetEnded = o.optBoolean("timeBudgetEnded", false),
                spentMinutes = o.optInt("spentMinutes", 0),
                priorMinutes = o.optInt("priorMinutes", 0),
            )
        }

        fun iso8601(ms: Long): String {
            val f = java.text.SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", java.util.Locale.US)
            f.timeZone = java.util.TimeZone.getTimeZone("UTC")
            return f.format(java.util.Date(ms))
        }
    }
}

/** What the runner knows when a run ends - the inputs to [SubAgentTerminationRules.classify]. */
data class SubAgentRunEnd(
    /** The loop state the runner observed: completed | cancelled | timeout. */
    val loopStatus: String,
    val userCancelled: Boolean = false,
    /** The time budget ran out (wrap-up requested) at some point in the run. */
    val budgetExpired: Boolean = false,
    /** The child's request error, if its last request failed. */
    val errorText: String? = null,
    /** The run ended on a final answer (see [SubAgentTerminationRules.endsWithFinalTurn]). */
    val hasFinalAnswer: Boolean,
    val lastToolStatus: String? = null,
    /** [PAR-261111-04] Stream stalls in this run (the watchdog cut the request). */
    val stallCount: Int = 0,
    /** [PAR-261111-04] The silence that counted as a stall, in seconds (iOS default 120). */
    val stallSeconds: Int = 120,
    /** [FIX-261119-03] The run's last reply was cut off at the output token limit. */
    val outputTruncated: Boolean = false,
)

/** One tool call of the child, reduced to what the termination record keeps. */
data class SubAgentToolSnapshot(val name: String, val status: String, val summary: String)

object SubAgentTerminationRules {
    /**
     * The label [HelperRunner.childRunFacts] puts in front of an earlier line
     * when the run left no final answer. Recognised by [isFinalAnswer], so such
     * a run is not reported as `completed` just because the fallback text is
     * non-empty. Byte-identical to iOS `AgentJobRegistry.noFinalAnswerLabel`.
     */
    const val NO_FINAL_ANSWER_LABEL =
        "(The agent did not write a final answer; this is its last message before the run ended.)"

    /** How [noAnswerNote] starts (byte-identical to iOS). */
    const val NO_ANSWER_NOTE_PREFIX = "(the agent ended without a final answer"

    /** How [HelperRunner.emptyResultNote] starts. */
    private const val EMPTY_RESULT_NOTE_PREFIX = "(the agent ended with status "

    /** One transcript row, reduced to what decides "did it end on an answer". */
    data class TurnShape(val isAssistant: Boolean, val hasText: Boolean, val hasToolUse: Boolean)

    /**
     * A run has a final answer only when its LAST row is an assistant turn
     * with text and no tool call. Text written alongside a tool call is
     * narration ("let me check X"); a run that stops after it - cancelled,
     * failed, an empty reply - ended mid-task, not on an answer.
     */
    fun endsWithFinalTurn(turns: List<TurnShape>): Boolean {
        val last = turns.lastOrNull() ?: return false
        return last.isAssistant && last.hasText && !last.hasToolUse
    }

    /** The child's in-memory history as turn shapes. */
    fun shapesOf(history: List<LLMMessage>): List<TurnShape> = history.map { m ->
        val parts = m.contentParts
        TurnShape(
            isAssistant = m.role == LLMMessage.Role.ASSISTANT,
            hasText = if (parts.isEmpty()) m.content.isNotBlank()
            else parts.any { it is AgentContentPart.Text && it.text.isNotBlank() },
            hasToolUse = parts.any { it is AgentContentPart.ToolUse },
        )
    }

    /** The child's persisted rows as turn shapes (error-carrier rows are assistant rows with no text). */
    fun shapesOfRows(rows: List<MessageEntity>): List<TurnShape> = rows.map { r ->
        var text = false
        var tool = false
        runCatching {
            val arr = JSONArray(r.partsJson)
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                when (o.optString("type")) {
                    "text" -> if (o.optString("value").isNotBlank()) text = true
                    "toolUse" -> tool = true
                }
            }
        }
        TurnShape(isAssistant = r.role == "assistant", hasText = text, hasToolUse = tool)
    }

    /**
     * The one place a finished run is named. Order matters: an explicit stop
     * or cut-off outranks what the transcript looks like, and a final answer
     * outranks everything that happened before it.
     */
    fun classify(end: SubAgentRunEnd): Pair<SubAgentTermination.Reason, String?> {
        if (end.loopStatus == "cancelled" || end.userCancelled) {
            return SubAgentTermination.Reason.CANCELLED to "stopped before it finished"
        }
        if (end.loopStatus == "timeout") {
            return SubAgentTermination.Reason.TIMEOUT to "the time budget and the wrap-up grace ran out"
        }
        // [FIX-261119-03] Before the final-answer check: a reply cut off at the
        // output token limit ends on an assistant text turn, which reads as an
        // answer, and its "truncated" notice is an error text, which reads as
        // a failed request. It is neither. A cut wrap-up turn stays a timeout
        // (below), so the parent is still told about the time budget.
        if (end.outputTruncated && !end.budgetExpired) {
            return SubAgentTermination.Reason.OUTPUT_TRUNCATED to
                if (end.hasFinalAnswer) OUTPUT_TRUNCATED_WITH_TEXT else OUTPUT_TRUNCATED_NO_TEXT
        }
        if (end.hasFinalAnswer && !end.outputTruncated) return SubAgentTermination.Reason.COMPLETED to null
        if (end.budgetExpired) {
            if (end.outputTruncated) {
                return SubAgentTermination.Reason.TIMEOUT to
                    "the time budget ran out and the wrap-up reply was cut off at the model's output token limit"
            }
            return SubAgentTermination.Reason.TIMEOUT to "the time budget ran out and the wrap-up turn produced no answer"
        }
        val err = end.errorText?.trim().orEmpty()
        // [PAR-261111-04] Before the error text: the run's last request often
        // ends with no error recorded, and stalls then read "the model returned
        // no text". A different error after the stalls still wins.
        if (end.stallCount > 0 && (err.isEmpty() || isStallError(err))) {
            val times = if (end.stallCount == 1) "once" else "${end.stallCount} times"
            return SubAgentTermination.Reason.STALLED to
                "the model's stream stalled $times (no data for ${end.stallSeconds} s, so the request was cut off) and the retries ran out"
        }
        if (err.isNotEmpty()) return SubAgentTermination.Reason.MODEL_ERROR to err.take(300)
        if (end.lastToolStatus == "failed") {
            return SubAgentTermination.Reason.TOOL_ERROR to "the last tool call failed and the model wrote no answer after it"
        }
        return SubAgentTermination.Reason.MODEL_ERROR to "the model returned no text"
    }

    /** [FIX-261119-03] The two `output_truncated` details: the cut came inside the reply, or before any of it. */
    const val OUTPUT_TRUNCATED_WITH_TEXT =
        "the reply reached the model's output token limit and was cut off before it was finished"
    const val OUTPUT_TRUNCATED_NO_TEXT =
        "the reply reached the model's output token limit before any answer text was written"

    /**
     * [PAR-261111-04] The stall watchdog's error texts
     * ([com.openminis.app.provider.openai.StreamSilenceWatch.message]: "No
     * response from the server for 120 seconds ..." / "... 600 seconds after
     * the request ..."). iOS `isStallError`.
     */
    fun isStallError(text: String): Boolean = text.contains("No response from the server")

    /** [PAR-261111-04] The seconds a stall error names, if any. */
    fun stallSecondsOf(text: String): Int? {
        val at = text.indexOf("No response from the server")
        if (at < 0) return null
        return Regex("\\d+").find(text, at)?.value?.toIntOrNull()
    }

    /**
     * [PAR-261111-04] Request-only note before a sub agent re-sends a request
     * whose stream stalled (once per run). Verbatim iOS `helperStallRetryNotice`:
     * children that stalled writing a whole file in one file_write finished
     * once told to write in parts.
     */
    const val STALL_RETRY_NOTICE =
        "[Note from the app: your last request was cut off because the model sent nothing for a long time, and it is being sent again. " +
            "This usually happens while a very large tool input is being written, such as a whole file or a long script in one call. " +
            "Keep every tool call small: write a large file in parts of about 4 KB (file_write with append=true), or generate it with a short script, then carry on.]"

    /** One line for a tool result: whitespace collapsed, capped. */
    fun summarize(text: String, limit: Int = 300): String {
        val collapsed = text.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
        return if (collapsed.length > limit) collapsed.take(limit) + "…" else collapsed
    }

    /**
     * True when [text] can be the agent's own final answer: not empty, and not
     * one of the app's "there is no answer" texts.
     */
    fun isFinalAnswer(text: String): Boolean {
        val t = text.trim()
        if (t.startsWith(PROGRESS_REPORT_HEADER)) return false
        if (t.isEmpty()) return false
        return listOf(NO_FINAL_ANSWER_LABEL, NO_ANSWER_NOTE_PREFIX, EMPTY_RESULT_NOTE_PREFIX).none { t.startsWith(it) }
    }

    /**
     * What the parent reads in `result` when the run left no final answer.
     * Names the reason and the last tool, so the parent can act on it without
     * opening the transcript. Byte-identical to iOS `noAnswerNote`.
     */
    fun noAnswerNote(t: SubAgentTermination): String {
        val s = StringBuilder(NO_ANSWER_NOTE_PREFIX).append(" - termination_reason=").append(t.reason.wire)
        t.detail?.takeIf { it.isNotEmpty() }?.let { s.append(": ").append(it) }
        s.append(".")
        t.lastTool?.let { tool ->
            s.append(" Last tool: ").append(tool).append(" → ").append(t.lastToolStatus ?: "unknown")
            t.lastToolSummary?.takeIf { it.isNotEmpty() }?.let { s.append(": ").append(it) }
            s.append(".")
        }
        if (t.partialOutputAvailable) s.append(partialSentence(t))
        s.append(" ").append(nextStepAdvice(t)).append(")")
        return s.toString()
    }

    /**
     * [PAR-261111-04] iOS `nextStepAdvice` (FIX-261107-22), word for word: the
     * parent's way on from a run with no answer, by how it ended. A child that
     * ran for many turns has gathered material a fresh delegation would have
     * to gather again, so every ending that can go on recommends resume, with
     * the correction the ending calls for; re-delegating is left to the cases
     * where the same child cannot or should not go on. It used to end every
     * note with "Re-delegate with a narrower task ...".
     */
    fun nextStepAdvice(t: SubAgentTermination): String {
        // A timeout keeps continueAdvice's wording, which covers a used-up
        // total too (as Windows next_step_advice; iOS checks the total first).
        if (t.reason == SubAgentTermination.Reason.TIMEOUT) return SubAgentResume.continueAdvice(t)
        val total = SubAgentBudgetClock.MAX_TOTAL_MINUTES
        val left = t.minutesLeft()
        if (left <= 0) {
            return "It cannot be resumed: its $total min total budget is used up. If work remains, delegate only what is left as a new, narrower task and pass on the progress below. Do not repeat what it already did."
        }
        val call = "call subagent_task with action=\"resume\", child_session_id=\"${t.sessionId}\""
        val budget = "optionally minutes (up to $left left of its $total min total)"
        val keep = "It goes on in the same session with all its context; do not delegate the same work again from scratch."
        return when (t.reason) {
            SubAgentTermination.Reason.TIMEOUT -> SubAgentResume.continueAdvice(t)   // handled above
            SubAgentTermination.Reason.STALLED ->
                "Recommended: resume it with a correction. Its requests stalled while the model was writing, most often a very large tool input such as a whole file in one file_write. $call, $budget, and a message telling it to keep every tool call small (write a large file in parts of about 4 KB with file_write append=true, or generate it with a short script) and to carry on from where it stopped. $keep"
            SubAgentTermination.Reason.OUTPUT_TRUNCATED ->
                "Recommended: resume it so it finishes the reply. Nothing failed: the model's output token limit cut the reply off, and its context and everything it read are kept. $call, $budget, and a message telling it to continue from exactly where its text stops without repeating it, and to deliver long output in parts: write it to a file with file_write (append=true, about 4 KB a call) and reply with the path and a short summary. $keep"
            SubAgentTermination.Reason.MODEL_ERROR ->
                "Recommended: resume it. The model request failed; its work so far is kept. $call, a message (what to do next) and $budget. If the same failure comes back (provider down, key rejected, model removed), delegate what is left with another model_choice instead. $keep"
            SubAgentTermination.Reason.TOOL_ERROR ->
                "Recommended: resume it with a correction. Its last tool call failed (above) and it wrote nothing after it. $call, $budget, and a message saying how to fix or avoid that call. Re-delegate only if the task itself was wrong. $keep"
            SubAgentTermination.Reason.INTERRUPTED ->
                "Recommended: resume it as it is: the app was closed or killed under it. $call (a message is optional) and $budget. $keep"
            SubAgentTermination.Reason.CANCELLED ->
                "It was stopped on purpose. If its work is still needed, $call with a message (what to do now) and $budget; its context is kept."
            SubAgentTermination.Reason.RUNNING, SubAgentTermination.Reason.COMPLETED ->
                "Re-delegate with a narrower task or a larger budget rather than reading its transcript."
        }
    }

    /** The parent's `result`: the answer itself, or the note followed by any partial text. */
    fun helperResultText(resultText: String, t: SubAgentTermination): String {
        if (t.reason == SubAgentTermination.Reason.COMPLETED) return resultText
        val partial = resultText.trim()
        // [PAR-261111-04] The way on is nextStepAdvice's for every ending (a
        // timeout keeps continueAdvice's wording), no longer swapped in here.
        val note = noAnswerNote(t).let {
            if (partial.startsWith(PROGRESS_REPORT_HEADER)) it.replace(partialSentence(t), PROGRESS_REPORT_SENTENCE) else it
        }
        return if (partial.isEmpty()) note else note + "\n" + partial
    }

    // ── [FIX-261114-21] What `subagent_task action=status` shows for an ended job

    /** A plain answer in a status row is a reminder of what already came back. */
    const val STATUS_RESULT_CHARS = 2000

    /** A run that ended without an answer is read in full: the note, the way on and the digest. */
    const val STATUS_PROGRESS_CHARS = 8000

    /**
     * The `result` of one ended job in `subagent_task action=status` (iOS
     * `statusResult`, d29bf28c1).
     *
     * A job the parent or the user cancelled is closed with no result text
     * (AgentJobRegistry.cancel), and status showed `result` only when there
     * was one: after a cancel the row said nothing, though the run's
     * transcript was on record. The row now carries what the finished
     * callback carries for every other ending without an answer
     * ([helperResultText]): the termination note, how to resume, and the
     * app's progress digest. After a silent stop (the user pressed Stop) no
     * callback is sent on purpose, so this is the only place the parent can
     * read them - and status is something the model asks for, so nothing is
     * pushed at a conversation that was stopped.
     *
     * [termination] is the child's record; one that belongs to another job (a
     * later resume of the same child) or that is still running is ignored.
     * [progress] assembles the digest (HelperRunner.progressReport) and is
     * only called when the run left no text of its own.
     */
    fun statusResult(
        state: String,
        resultText: String?,
        jobId: String,
        termination: SubAgentTermination?,
        progress: () -> String,
    ): String? {
        if (state == "running" || state == "pending") return null
        if (termination != null && termination.jobId == jobId && termination.isTerminal &&
            termination.reason != SubAgentTermination.Reason.COMPLETED
        ) {
            val left = resultText.orEmpty().trim()
            if (left.isNotEmpty()) return helperResultText(left, termination).take(STATUS_PROGRESS_CHARS)
            val digest = progress().trim()
            // The record was written with no text, so its note does not say
            // that anything follows; with a digest attached it has to.
            val t = if (digest.isEmpty()) termination else termination.copy(partialOutputAvailable = true)
            return helperResultText(digest, t).take(STATUS_PROGRESS_CHARS)
        }
        return resultText?.take(STATUS_RESULT_CHARS)
    }

    private const val PARTIAL_NOTES_SENTENCE = " It wrote partial notes before ending; they follow below."
    /** [FIX-261119-03] A cut-off reply is the answer's first part, not notes. */
    private const val TRUNCATED_REPLY_SENTENCE = " The reply as far as it got follows below; it is incomplete and stops where it was cut."
    private fun partialSentence(t: SubAgentTermination): String =
        if (t.reason == SubAgentTermination.Reason.OUTPUT_TRUNCATED) TRUNCATED_REPLY_SENTENCE else PARTIAL_NOTES_SENTENCE
    private const val PROGRESS_REPORT_SENTENCE = " Its progress up to that point follows below."

    /**
     * Opens the app's own account of a run that ended without an answer; never
     * the agent's answer. [PAR-261111-04] "up to the cut-off" (as iOS), not
     * "the time limit": it now follows every ending without an answer.
     */
    const val PROGRESS_REPORT_HEADER = "[Progress up to the cut-off, assembled by the app. The agent did not write this and it is not a finished answer.]"

    /**
     * [FIX-261102-12] What a turn or tool stopped for time says. The user did
     * nothing, and the parent reads this. The user's wording stays for a real Stop.
     */
    const val BUDGET_CUT_RESPONSE_MARKER =
        "<system-reminder>The time budget ran out and the app cut this response off. Content may be incomplete.</system-reminder>"
    const val BUDGET_CUT_TOOL_MARKER =
        "<system-reminder>The time budget ran out and the app stopped this operation. The returned result may be incomplete.</system-reminder>"

    /** [FIX-261102-12] Answers a call that came back after the deadline. Read by the model. */
    const val BUDGET_TOOL_NOT_STARTED =
        "[Not run] The time budget is over, so this tool call was not started. Finish with what you already have."

    /** Status word of one stored tool result. */
    fun toolResultStatus(output: String, success: Boolean): String = when {
        output.startsWith(CANCELLED_MARKER_PREFIX) || output.startsWith(BUDGET_CUT_TOOL_MARKER) -> "cancelled"
        success -> "success"
        else -> "failed"
    }

    /** ChatViewModel.CANCELLED_MARKER's opening (kept here so this file needs no ui import). */
    private const val CANCELLED_MARKER_PREFIX = "<system-reminder>The user cancelled this operation."

    /**
     * Last assistant text and last tool call of a STORED transcript. Tool
     * results travel in user rows (their name is on the result, the title on
     * the assistant row that called them). Port of iOS
     * `SessionsOffloadBridge.lastActivity`.
     */
    fun lastActivity(rows: List<MessageEntity>): Pair<String, SubAgentToolSnapshot?> {
        var message = ""
        for (r in rows.asReversed()) {
            if (r.role != "assistant") continue
            val text = runCatching {
                val arr = JSONArray(r.partsJson)
                (0 until arr.length()).mapNotNull { i ->
                    arr.optJSONObject(i)?.takeIf { it.optString("type") == "text" }?.optString("value")
                }.joinToString("\n").trim()
            }.getOrDefault("")
            if (text.isNotEmpty()) { message = text; break }
        }
        val titles = HashMap<String, String>()
        val names = HashMap<String, String>()
        for (r in rows) {
            if (r.role != "assistant") continue
            runCatching {
                val arr = JSONArray(r.partsJson)
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i) ?: continue
                    if (o.optString("type") != "toolUse") continue
                    val v = o.optJSONObject("value") ?: continue
                    val id = v.optString("toolUseId")
                    names[id] = v.optString("name")
                    v.optString("description").takeIf { it.isNotBlank() }?.let { titles[id] = it }
                }
            }
        }
        for (r in rows.asReversed()) {
            val tr = runCatching {
                val arr = JSONArray(r.partsJson)
                (arr.length() - 1 downTo 0).mapNotNull { i ->
                    arr.optJSONObject(i)?.takeIf { it.optString("type") == "toolResult" }?.optJSONObject("value")
                }.firstOrNull()
            }.getOrNull() ?: continue
            val id = tr.optString("toolUseId")
            val output = tr.optString("output")
            var name = tr.optString("name").ifEmpty { names[id].orEmpty() }.ifEmpty { "tool" }
            titles[id]?.let { name += " \"" + summarize(it, 80) + "\"" }
            return message to SubAgentToolSnapshot(name, toolResultStatus(output, tr.optBoolean("success", true)), summarize(output))
        }
        return message to null
    }
}

/**
 * Persisted records, keyed by child session id. Thread-safe; every write is
 * flushed to the JSON file (records are ~0.5 KB, writes happen a few times
 * per run).
 */
class SubAgentTerminationStore(private val file: java.io.File?) {
    private val records = LinkedHashMap<String, SubAgentTermination>()

    init {
        val f = file
        if (f != null && f.exists()) {
            runCatching {
                val o = JSONObject(f.readText())
                for (k in o.keys()) SubAgentTermination.fromJson(o.getJSONObject(k))?.let { records[k] = it }
            }.onFailure { AppLogger.warning(TAG, "could not read ${f.name}: ${it.message}") }
        }
    }

    @Synchronized fun record(sessionId: String): SubAgentTermination? = records[sessionId]

    /** A run started (or a resumed run restarted) in [sessionId]. */
    @Synchronized fun begin(
        sessionId: String, jobId: String, parentSessionId: String?,
        budgetMinutes: Int? = null, nowMs: Long = System.currentTimeMillis(),
    ) {
        val old = records[sessionId]
        if (old != null && old.jobId == jobId && old.reason == SubAgentTermination.Reason.RUNNING) return
        // [FEAT-261028-04] A resumed run keeps the original budget on record.
        records[sessionId] = SubAgentTermination(
            sessionId, jobId, parentSessionId, SubAgentTermination.Reason.RUNNING, startedAtMs = nowMs,
            budgetMinutes = budgetMinutes ?: old?.budgetMinutes,
            // [FEAT-261102-05] Read before this record replaces what says so.
            spentMinutes = old?.usedMinutes() ?: 0,
            priorMinutes = old?.usedMinutes() ?: 0,
        )
        save()
    }

    /**
     * Store a finished run. Keeps the start time and any delivery state an
     * earlier write already recorded for the same job.
     */
    @Synchronized fun end(t: SubAgentTermination) {
        var out = t
        val old = records[t.sessionId]
        if (old != null && out.budgetMinutes == null) out = out.copy(budgetMinutes = old.budgetMinutes)
        if (old != null && out.spentMinutes == 0) out = out.copy(spentMinutes = old.spentMinutes)
        if (old != null && old.jobId == t.jobId) {
            out = out.copy(startedAtMs = old.startedAtMs, priorMinutes = old.priorMinutes)
            if (out.delivery == null) out = out.copy(delivery = old.delivery, deliveryDetail = old.deliveryDetail)
        }
        records[t.sessionId] = out
        save()
    }

    /**
     * [FEAT-261028-04] Mark [sessionId]'s interrupted run as reported to its
     * parent. True only the first time, so the notice is sent once even if the
     * parent is loaded again before anyone acts on it.
     */
    @Synchronized fun markInterruptNotified(sessionId: String, nowMs: Long = System.currentTimeMillis()): Boolean {
        val t = records[sessionId] ?: return false
        if (t.reason != SubAgentTermination.Reason.INTERRUPTED || t.interruptNotifiedAtMs != null) return false
        records[sessionId] = t.copy(interruptNotifiedAtMs = nowMs)
        save()
        return true
    }

    /** Background callback progress. No-op for sessions without a record. */
    @Synchronized fun setDelivery(sessionId: String, delivery: SubAgentTermination.Delivery, detail: String? = null) {
        val t = records[sessionId] ?: return
        records[sessionId] = t.copy(delivery = delivery, deliveryDetail = detail)
        save()
    }

    /** [setDelivery] for the record written by job [jobId], wherever it lives. */
    @Synchronized fun setDeliveryForJob(jobId: String, delivery: SubAgentTermination.Delivery, detail: String? = null) {
        val t = records.values.firstOrNull { it.jobId == jobId } ?: return
        records[t.sessionId] = t.copy(delivery = delivery, deliveryDetail = detail)
        save()
    }

    /** The terminal record written by job [jobId], or null. */
    /** [FIX-261102-14] The child [jobId] (or its prefix) ran in, for a job the registry no longer has. */
    @Synchronized fun childOfJob(parentSessionId: String, jobId: String): String? =
        records.values.firstOrNull { it.parentSessionId == parentSessionId && it.jobId.startsWith(jobId) }?.sessionId

    @Synchronized fun terminalForJob(jobId: String): SubAgentTermination? =
        records.values.firstOrNull { it.jobId == jobId && it.isTerminal }

    /**
     * The record as it should be reported now. A record still `running` whose
     * run is not alive was cut off without an ending path - the app was killed
     * or the process died mid-run - and is rewritten as `interrupted`.
     */
    @Synchronized fun resolved(sessionId: String, isLive: Boolean, nowMs: Long = System.currentTimeMillis()): SubAgentTermination? {
        val t = records[sessionId] ?: return null
        if (t.reason == SubAgentTermination.Reason.RUNNING && !isLive) {
            val out = t.copy(
                reason = SubAgentTermination.Reason.INTERRUPTED,
                detail = "the run stopped without reaching an ending (app killed or suspended)",
                endedAtMs = nowMs,
            )
            records[sessionId] = out
            save()
            return out
        }
        return t
    }

    @Synchronized fun count(): Int = records.size

    private fun save() {
        if (records.size > CAPACITY) {
            records.values.sortedBy { it.startedAtMs }.take(records.size - CAPACITY).forEach { records.remove(it.sessionId) }
        }
        val f = file ?: return
        runCatching {
            val o = JSONObject()
            for ((k, v) in records) o.put(k, v.toJson())
            val tmp = java.io.File(f.parentFile, f.name + ".tmp")
            tmp.writeText(o.toString())
            if (!tmp.renameTo(f)) { f.writeText(o.toString()); tmp.delete() }
        }.onFailure { AppLogger.warning(TAG, "could not write ${f.name}: ${it.message}") }
    }

    companion object {
        private const val TAG = "SubAgentTermination"

        /** Oldest records are dropped past this. */
        const val CAPACITY = 500

        const val FILE_NAME = "subagent_terminations.json"

        /** The app-wide store; in-memory until [install] points it at filesDir. */
        @Volatile var shared: SubAgentTerminationStore = SubAgentTerminationStore(null)
            private set

        fun install(filesDir: java.io.File) {
            shared = SubAgentTerminationStore(java.io.File(filesDir, FILE_NAME))
        }

        /** Test hook. */
        internal fun installForTest(store: SubAgentTerminationStore) { shared = store }
    }
}
