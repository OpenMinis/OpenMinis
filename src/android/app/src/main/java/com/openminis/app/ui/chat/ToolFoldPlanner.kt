package com.openminis.app.ui.chat

/**
 * [T-port-fold-tools] Decides which runs of consecutive tool calls in one
 * assistant message the chat list folds into a single "Ran N tools · 9s" row.
 * Pure: it sees only a compact description of each block, so the rule is
 * unit-tested without the list. Port of iOS `ToolFoldPlanner` (b42f64364,
 * 55a66303b, 1b5d69c60, fe1500201, e5651c84f, 2f59b72ee), final state.
 *
 * A run starts at the first tool block and continues through
 * - more finished tool blocks (counted),
 * - thinking blocks (folded along, not counted),
 * - empty text blocks (a text block that has not received content yet),
 * - one-line remarks between tool calls ([Input.NOTE], see [markingNotes]):
 *   folded along, not counted.
 *
 * It ends at a non-empty text block, an info block, a sub agent / user_ask
 * block, or a tool that has not finished. Only a run of at least
 * [MINIMUM_TOOL_COUNT] tools that ends at a NON-EMPTY text block folds. A fold
 * covers the first tool through the last tool (or note) of the run.
 *
 * Thinking right before the run's first tool (only empty text between them)
 * folds with the run too. Thinking after the last member stays outside, next
 * to the reply it leads into.
 *
 * A note is also a soft end: when the run is then cut by an unfinished tool, a
 * barrier or the end of the message, the part up to its latest note still
 * folds.
 *
 * [FEAT-261105-07] The reply rule and the soft end hold only while the turn
 * runs. Once it is over (`turnEnded`), every run of at least
 * [MINIMUM_TOOL_COUNT] finished tools folds whole, whatever ends it: reply
 * text, a barrier (sub agent, user_ask, info), an unfinished or cancelled
 * call, or the end of the message (iOS FEAT-261105-06).
 *
 * [PAR-261117-01] The message its task is still writing into is planned by
 * [planLive] instead: runs fold as the task goes (iOS FEAT-261116-12).
 */
object ToolFoldPlanner {
    /** The minimum number of tool blocks in a run before it folds. */
    const val MINIMUM_TOOL_COUNT = 2

    /**
     * The fewest lines a request's reply needs for the end of that request to
     * fold the tool runs before it.
     */
    const val SEPARATOR_MINIMUM_LINES = 2

    enum class ToolOutcome { UNFINISHED, SUCCEEDED, FAILED, CANCELLED }

    /** What the planner needs to know about one block. */
    sealed class Input {
        data class Tool(val outcome: ToolOutcome) : Input()
        object Thinking : Input() { override fun toString() = "Thinking" }
        data class Text(val isEmpty: Boolean) : Input()
        /** A one-line text with a tool call after it - a remark, not the reply. */
        object Note : Input() { override fun toString() = "Note" }
        /** Always visible and ends a run: info rows, sub agent and user_ask blocks. */
        object Barrier : Input() { override fun toString() = "Barrier" }
        /**
         * [PAR-261117-01] Text of under two lines after the message's last
         * tool call, while its task runs: not known yet to be the reply (a
         * tool call after it makes it a note, a second line makes it the
         * reply). Only [liveInputs] produces it; see [planLive].
         */
        object Remark : Input() { override fun toString() = "Remark" }
    }

    data class Group(
        /** Indices of the folded blocks, first member through last member. */
        val range: IntRange,
        val toolCount: Int,
        val failedCount: Int,
        val cancelledCount: Int,
    )

    /** [turnEnded]: the message is not the one the running turn writes into. */
    fun plan(blocks: List<Input>, enabled: Boolean, turnEnded: Boolean): List<Group> {
        if (!enabled) return emptyList()
        val groups = mutableListOf<Group>()
        var start: Int? = null
        var leadThinking: Int? = null
        var lastMember = 0
        var tools = 0
        var failed = 0
        var cancelled = 0
        var softEnd: Group? = null

        fun reset() {
            start = null
            tools = 0; failed = 0; cancelled = 0
            softEnd = null
        }
        fun closeAtSoftEnd() {
            softEnd?.let { if (it.toolCount >= MINIMUM_TOOL_COUNT) groups.add(it) }
        }
        // The run was cut without a reply: after the turn the whole run
        // folds; while it runs, only up to the soft end.
        fun closeCut() {
            val s = start
            if (!turnEnded || s == null || tools < MINIMUM_TOOL_COUNT) return closeAtSoftEnd()
            groups.add(Group(s..lastMember, tools, failed, cancelled))
        }

        for ((i, block) in blocks.withIndex()) {
            when (block) {
                is Input.Barrier -> {
                    closeCut(); reset(); leadThinking = null
                }
                is Input.Tool -> {
                    // [PAR-261101-04] A cancelled call is not a member either:
                    // one that was running when the app died is restored as
                    // cancelled, and "Ran N tools" counted calls that never
                    // ran. It ends the run the way an unfinished one does, and
                    // stays visible (iOS a2c36a657).
                    if (block.outcome == ToolOutcome.UNFINISHED || block.outcome == ToolOutcome.CANCELLED) {
                        closeCut(); reset(); leadThinking = null
                        continue
                    }
                    if (start == null) start = leadThinking ?: i
                    leadThinking = null
                    lastMember = i
                    tools += 1
                    if (block.outcome == ToolOutcome.FAILED) failed += 1
                }
                is Input.Note -> {
                    // Only after a tool: a remark before the first call is not
                    // part of any run, and it separates thinking before it
                    // from the call after it.
                    val s = start
                    if (s == null) {
                        leadThinking = null
                        continue
                    }
                    lastMember = i
                    softEnd = Group(s..i, tools, failed, cancelled)
                }
                is Input.Thinking -> if (start == null && leadThinking == null) leadThinking = i
                // Only a live plan has remarks; here it is what it was, text.
                is Input.Remark, is Input.Text -> {
                    if (block is Input.Text && block.isEmpty) continue
                    val s = start
                    if (s != null && tools >= MINIMUM_TOOL_COUNT) {
                        groups.add(Group(s..lastMember, tools, failed, cancelled))
                    }
                    reset()
                    leadThinking = null
                }
            }
        }
        // A run still open here has no reply after it: while the turn runs
        // only its part up to the latest note folds; after it, all of it.
        closeCut()
        return groups
    }

    // --- While the task runs [PAR-261117-01] --------------------------------

    /** How many of a live run's latest finished tools stay as rows. */
    const val LIVE_TAIL_COUNT = 3

    /**
     * The folds of the message its task is still writing into (iOS
     * `planLive`, b4365b85a).
     *
     * It used to fold only at the end of a request whose reply had two lines
     * or more, so a model that says one line between calls - or nothing, only
     * thinking - piled every capsule up until the task ended. Now:
     * - A run that is over folds whole and at once (two tools or more): one
     *   followed by the reply (text of two lines or more - from the moment it
     *   has them, not when its request ends), by a barrier (sub agent card,
     *   user_ask, info row) or by a cancelled call.
     * - The run still going - the last one, with at most unfinished calls,
     *   thinking, empty text or a [Input.Remark] after it - folds its earlier
     *   part and keeps its latest [LIVE_TAIL_COUNT] finished tools as rows.
     *   The folded part grows as tools finish, always from the front, so a
     *   row never opens again. It needs [MINIMUM_TOOL_COUNT] tools of its
     *   own: the first fold comes with the fifth finished tool.
     * - An unfinished call is never folded.
     * - A one-line remark does not fold the run before it (it would open
     *   again with the next call).
     * When the task ends the message is planned with `plan(turnEnded = true)`
     * as before: every run folds whole.
     */
    fun planLive(blocks: List<Input>, enabled: Boolean): List<Group> {
        if (!enabled) return emptyList()
        // After this index nothing ends a run for good: a call still running
        // there belongs to the run that is going.
        var liveFrom = 0
        for ((i, block) in blocks.withIndex()) {
            if (endsRunForGood(block)) liveFrom = i + 1
        }
        val groups = mutableListOf<Group>()
        var start: Int? = null
        var leadThinking: Int? = null
        // The run's tools and notes, in order: index to failed, null for a note.
        val members = ArrayList<Pair<Int, Boolean?>>()

        fun group(count: Int): Group? {
            val s = start ?: return null
            if (count < MINIMUM_TOOL_COUNT) return null
            var seen = 0
            var failed = 0
            var last = s
            for ((index, memberFailed) in members) {
                if (memberFailed != null) {
                    if (seen == count) break
                    seen += 1
                    if (memberFailed) failed += 1
                }
                last = index
            }
            return Group(s..last, count, failed, 0)
        }
        fun toolCount() = members.count { it.second != null }
        fun closeWhole() { group(toolCount())?.let(groups::add) }
        fun closeLive() { group(toolCount() - LIVE_TAIL_COUNT)?.let(groups::add) }
        fun reset() { start = null; members.clear(); leadThinking = null }

        for ((i, block) in blocks.withIndex()) {
            when {
                block is Input.Tool && block.outcome == ToolOutcome.UNFINISHED -> {
                    if (i >= liveFrom) closeLive() else closeWhole()
                    reset()
                }
                endsRunForGood(block) -> { closeWhole(); reset() }
                block is Input.Tool -> {
                    if (start == null) start = leadThinking ?: i
                    leadThinking = null
                    members.add(i to (block.outcome == ToolOutcome.FAILED))
                }
                block is Input.Note -> {
                    if (start == null) leadThinking = null else members.add(i to null)
                }
                block is Input.Thinking -> if (start == null && leadThinking == null) leadThinking = i
                // Empty text and remarks neither join nor end the run.
                else -> Unit
            }
        }
        closeLive()
        return groups
    }

    /** A barrier, a cancelled call or reply text: the run before it is over. */
    private fun endsRunForGood(block: Input): Boolean = when (block) {
        is Input.Barrier -> true
        is Input.Tool -> block.outcome == ToolOutcome.CANCELLED
        is Input.Text -> !block.isEmpty
        else -> false
    }

    /**
     * [markingNotes] first; then the text after the message's last tool call
     * is a [Input.Remark] while it has under [SEPARATOR_MINIMUM_LINES] lines
     * in all ([textLines]: the non-empty lines of the text block at an index;
     * two one-line blocks count as two lines).
     */
    fun markingRemarks(inputs: List<Input>, textLines: (Int) -> Int): List<Input> {
        val lastTool = inputs.indexOfLast { it is Input.Tool }
        if (lastTool < 0) return inputs
        val trailing = (lastTool + 1 until inputs.size).filter { inputs[it] == Input.Text(isEmpty = false) }
        if (trailing.isEmpty()) return inputs
        var lines = 0
        for (i in trailing) {
            lines += textLines(i)
            if (lines >= SEPARATOR_MINIMUM_LINES) return inputs
        }
        val out = inputs.toMutableList()
        for (i in trailing) out[i] = Input.Remark
        return out
    }

    /**
     * The same care as [holdsBack] for a fold that is already on the list
     * and would take in more rows (a live run's fold grows as tools finish):
     * while the user is scrolled up it stays as it is shown, and grows on the
     * next plan after they return to the bottom.
     */
    fun holdsGrowth(browsing: Boolean, shownMembers: Int?, plannedMembers: Int): Boolean =
        browsing && shownMembers != null && plannedMembers > shownMembers

    /**
     * Marks the one-line remarks a model writes between tool calls as
     * [Input.NOTE]: a non-empty text is a note when [isSingleLine] holds AND a
     * tool call comes after it. Everything after the last tool call is the
     * reply and is never a note.
     */
    fun markingNotes(inputs: List<Input>, isSingleLine: (Int) -> Boolean): List<Input> {
        val lastTool = inputs.indexOfLast { it is Input.Tool }
        if (lastTool < 0) return inputs
        val out = inputs.toMutableList()
        for (i in 0 until lastTool) {
            if (out[i] == Input.Text(isEmpty = false) && isSingleLine(i)) out[i] = Input.Note
        }
        return out
    }

    /** One line by line BREAKS: no newline between the first and last visible character. */
    fun isSingleLine(text: String): Boolean {
        val first = text.indexOfFirst { !it.isWhitespace() }
        if (first < 0) return true
        val last = text.indexOfLast { !it.isWhitespace() }
        for (i in first..last) if (text[i] == '\n' || text[i] == '\r') return false
        return true
    }

    private fun lines(text: String): Sequence<String> = text.splitToSequence("\r\n", "\n", "\r")

    /** Lines with at least one visible character. */
    fun nonEmptyLineCount(text: String): Int = lines(text).count { line -> line.any { !it.isWhitespace() } }

    /**
     * Whether a request whose reply text (all its text blocks, joined) is
     * [requestText] folds the runs before it when it ends.
     */
    fun isFoldSeparator(requestText: String): Boolean {
        var n = 0
        for (line in lines(requestText)) {
            if (line.any { !it.isWhitespace() }) {
                n += 1
                if (n >= SEPARATOR_MINIMUM_LINES) return true
            }
        }
        return false
    }

    /**
     * For a message whose task is still running: how many leading blocks may
     * be planned - through the last block of the latest separator request; 0
     * before the first one. Ids no longer in the message are ignored.
     */
    fun <ID> foldHorizon(blockIds: List<ID>, separators: Set<ID>): Int {
        if (separators.isEmpty()) return 0
        val last = blockIds.indexOfLast { it in separators }
        return if (last < 0) 0 else last + 1
    }

    /**
     * Whether a run that is due to fold is held back for now because folding
     * it would move what the user is reading: only while they are scrolled up,
     * never for a run already folded once, and only when it belongs to the
     * running message or its blocks are on the list as separate rows right
     * now. [shownAsRows] is only called when the cheaper conditions leave the
     * answer open.
     */
    fun holdsBack(
        browsing: Boolean,
        alreadyFolded: Boolean,
        inRunningMessage: Boolean,
        shownAsRows: () -> Boolean,
    ): Boolean {
        if (!browsing || alreadyFolded) return false
        return inRunningMessage || shownAsRows()
    }

    // --- AssistantBlock adapters ---------------------------------------------

    /** The planner's view of one block. */
    fun input(block: AssistantBlock): Input = when (block.kind) {
        "text" -> Input.Text(isEmpty = block.content.none { !it.isWhitespace() })
        "thinking" -> Input.Thinking
        "info" -> Input.Barrier
        else -> when {
            // iOS: delegate and user_ask blocks are never folded.
            com.openminis.app.agent.jobs.HelperRunner.isSubAgentToolName(block.toolName) -> Input.Barrier
            block.toolName == com.openminis.app.agent.userask.UserAskPromptText.TOOL_NAME -> Input.Barrier
            else -> when (block.toolStatus) {
                ToolBlockStatus.SUCCESS -> Input.Tool(ToolOutcome.SUCCEEDED)
                // A timed-out call ended in failure; the capsule shows it as such.
                ToolBlockStatus.FAILED, ToolBlockStatus.TIMEOUT -> Input.Tool(ToolOutcome.FAILED)
                ToolBlockStatus.CANCELLED -> Input.Tool(ToolOutcome.CANCELLED)
                ToolBlockStatus.STREAMING, ToolBlockStatus.PENDING, ToolBlockStatus.RUNNING, null ->
                    Input.Tool(ToolOutcome.UNFINISHED)
            }
        }
    }

    /** The planner's view of a message's blocks, remarks marked as notes. */
    fun inputs(blocks: List<AssistantBlock>): List<Input> =
        markingNotes(blocks.map(::input)) { isSingleLine(blocks[it].content) }

    /** [PAR-261117-01] [inputs] for the message its task is writing into: trailing short text is a remark. */
    fun liveInputs(blocks: List<AssistantBlock>): List<Input> =
        markingRemarks(inputs(blocks)) { minOf(nonEmptyLineCount(blocks[it].content), SEPARATOR_MINIMUM_LINES) }

    /** One folded run, as the list draws it. */
    data class FoldedRun(
        /**
         * Expanded-state key: the first TOOL's [callIdentity], numbered by
         * [numbered] across the conversation ("#2", "#3"). [PAR-261101-04] Not
         * the provider's tool_use id any more: a re-run sends the same call
         * under a new id, so the group the user had opened closed again (iOS
         * a2c36a657). The first TOOL, not a leading thinking block's.
         */
        val key: String,
        /** The first tool's block id: its row's key, for the hold-back. */
        val firstToolId: String,
        val firstBlockId: String,
        val memberIds: List<String>,
        val group: Group,
        /** Summed execution time of the folded calls; null when none recorded one. */
        val durationMs: Long?,
    )

    fun foldedRuns(blocks: List<AssistantBlock>, turnEnded: Boolean): List<FoldedRun> =
        foldedRuns(blocks, plan(inputs(blocks), enabled = true, turnEnded = turnEnded))

    /** [PAR-261117-01] The folds of the message its task is still writing into ([planLive]). */
    fun liveFoldedRuns(blocks: List<AssistantBlock>): List<FoldedRun> =
        foldedRuns(blocks, planLive(liveInputs(blocks), enabled = true))

    private fun foldedRuns(blocks: List<AssistantBlock>, groups: List<Group>): List<FoldedRun> =
        groups.map { g ->
            val members = blocks.subList(g.range.first, g.range.last + 1)
            val firstTool = members.firstOrNull { it.kind == "tool_use" } ?: members.first()
            val durations = members.filter { it.kind == "tool_use" && it.durationMs > 0 }.map { it.durationMs }
            FoldedRun(
                key = callIdentity(firstTool.toolName, firstTool.toolArgs),
                firstToolId = firstTool.id,
                firstBlockId = members.first().id,
                memberIds = members.map { it.id },
                group = g,
                durationMs = if (durations.isEmpty()) null else durations.sum(),
            )
        }

    /**
     * [PAR-261101-04] [runs] with their keys numbered by how often each
     * identity already led a run. Pass one [occurrences] for the messages of a
     * conversation, in order. Done after the per-message plan cache, which
     * cannot know what came before.
     */
    fun numbered(runs: List<FoldedRun>, occurrences: MutableMap<String, Int>): List<FoldedRun> = runs.map { run ->
        val n = (occurrences[run.key] ?: 0) + 1
        occurrences[run.key] = n
        if (n <= 1) run else run.copy(key = "${run.key}#$n")
    }

    /** "shell_execute:<16 hex>": the tool and a hash of its input with object keys sorted. */
    fun callIdentity(toolName: String, inputJson: String): String = "$toolName:${normalizedInputHash(inputJson)}"

    /** Above this the raw text is hashed: a stored call and a live one are the same text anyway. */
    private const val MAX_NORMALIZED_INPUT_CHARS = 64 * 1024

    /**
     * 64-bit FNV-1a of the input, as JSON with sorted keys when it parses (the
     * raw text otherwise), in 16 hex digits. The live call (args in any key
     * order) and the reloaded one (the stored string) agree.
     */
    fun normalizedInputHash(inputJson: String): String {
        val text = if (inputJson.length > MAX_NORMALIZED_INPUT_CHARS) inputJson else runCatching {
            when (inputJson.trimStart().firstOrNull()) {
                '{' -> canonicalJson(org.json.JSONObject(inputJson))
                '[' -> canonicalJson(org.json.JSONArray(inputJson))
                else -> inputJson
            }
        }.getOrDefault(inputJson)
        var h = -0x340d631b7bdddcdbL // 0xcbf29ce484222325
        for (b in text.toByteArray(Charsets.UTF_8)) {
            h = (h xor (b.toLong() and 0xff)) * 0x100000001b3L
        }
        return java.lang.Long.toHexString(h).padStart(16, '0')
    }

    private fun canonicalJson(v: Any?): String = when (v) {
        is org.json.JSONObject -> v.keys().asSequence().toList().sorted()
            .joinToString(",", "{", "}") { "${org.json.JSONObject.quote(it)}:${canonicalJson(v.get(it))}" }
        is org.json.JSONArray -> (0 until v.length()).joinToString(",", "[", "]") { canonicalJson(v.get(it)) }
        is String -> org.json.JSONObject.quote(v)
        else -> v.toString()
    }

    /**
     * [T-port-fold-tools] The live message's fold horizon, from its blocks.
     *
     * iOS marks a request's end from inside the agent loop. Android derives it
     * from the blocks the loop has written, which carry the same information:
     * - a request is the stretch of blocks one LLM call produced. A new one
     *   starts at the first non-tool block after a tool block (the model
     *   speaks again only after the previous call's tools returned);
     * - a request has ended when a later request has started, or when it has
     *   tool calls and none of them is still streaming its arguments (the LLM
     *   stream is over; its tools may still be running). A request with no
     *   tool calls is the final reply, which ends with the task, and then the
     *   whole message is planned anyway;
     * - an ended request whose text has [SEPARATOR_MINIMUM_LINES]+ lines is a
     *   separator, and the horizon runs through its last block.
     * Text between parallel calls of one request counts as a new request here,
     * a small difference from iOS that can only make a separator come later.
     */
    fun liveHorizon(blocks: List<AssistantBlock>): Int {
        if (blocks.isEmpty()) return 0
        val separators = HashSet<String>()
        var start = 0
        var i = 0
        while (start < blocks.size) {
            // Extend through the non-tool lead-in, then the tool calls.
            i = start
            while (i < blocks.size && blocks[i].kind != "tool_use") i++
            while (i < blocks.size && blocks[i].kind == "tool_use") i++
            val end = i - 1 // inclusive
            val request = blocks.subList(start, end + 1)
            val isLast = i >= blocks.size
            val tools = request.filter { it.kind == "tool_use" }
            val ended = !isLast || (tools.isNotEmpty() && tools.none { it.toolStatus == ToolBlockStatus.STREAMING })
            if (ended) {
                val text = request.filter { it.kind == "text" }.joinToString("\n") { it.content }
                if (isFoldSeparator(text)) separators.add(blocks[end].id)
            }
            start = i
        }
        return foldHorizon(blocks.map { it.id }, separators)
    }

    /**
     * Runs to fold in [message]: as its task goes while it is running
     * ([planLive]), else all of it. [PAR-261117-01] The live horizon above is
     * no longer what plans a running message; it is left in place.
     */
    fun foldedRuns(message: ChatMessage): List<FoldedRun> {
        val blocks = message.toolBlocks
        if (blocks.isEmpty()) return emptyList()
        return if (message.isStreaming) liveFoldedRuns(blocks) else foldedRuns(blocks, turnEnded = true)
    }
}
