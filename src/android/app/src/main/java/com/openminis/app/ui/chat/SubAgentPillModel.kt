package com.openminis.app.ui.chat

/**
 * [PAR-261117-01] The sub agent pill at the top of a chat (iOS
 * FEAT-261116-10: b7a581bde, 2a8fb368a, f0b3d9ffe - final state). Pure.
 *
 * While sub agents run for a chat, a violet pill stands beside the scheduled
 * task's countdown pill: the running time of the most recently active one
 * and, with several, how many run. One sub agent's pill shows its running
 * time and its turn side by side ("00:45  Turn 3"). A tap scrolls to that
 * sub agent's card; with several it opens a list to pick from.
 *
 * [UI-261119-05] Summary numbers only (iOS UI-261119-04): the pill never
 * names the tool being run. It used to turn between the clock and
 * "Turn 3 · shell_execute", so its width jumped out and back every few
 * seconds as tool names came and went.
 */
object SubAgentPillModel {
    /** [PERF-261119-04] One breath of the pill's ring: out and back in 2.2 s. */
    const val RING_PERIOD_MS = 2200

    /**
     * [PERF-261119-04] The ring's alpha at [nanos] of the decorative clock:
     * 0.25 to 0.9 and back, eased at both ends. Null (animations off) is still.
     */
    fun ringAlpha(nanos: Long?): Float {
        if (nanos == null) return 0.6f
        val x = com.openminis.app.ui.components.decorativePingPong(
            com.openminis.app.ui.components.decorativePhase(nanos, RING_PERIOD_MS),
        )
        val eased = x * x * (3f - 2f * x)
        return 0.25f + 0.65f * eased
    }

    /** One running sub agent, as the pill and the list need it. */
    data class Agent(
        val jobId: String,
        val title: String,
        val startedAtMs: Long,
        /** When its turn or tool last changed, as far as the pill saw. */
        val lastActivityMs: Long,
        val turn: Int = 0,
        val tool: String? = null,
    )

    /** Most recently active first; a tie goes to the one started later, then the id. */
    fun ordered(agents: List<Agent>): List<Agent> = agents.sortedWith(
        compareByDescending<Agent> { it.lastActivityMs }.thenByDescending { it.startedAtMs }.thenBy { it.jobId },
    )

    /** The countdown pill's clock style: "00:07", "12:45", then "1h 5m". */
    fun clock(elapsedMs: Long): String {
        val s = maxOf(0L, elapsedMs) / 1000
        return if (s < 3600) "%02d:%02d".format(s / 60, s % 60) else "${s / 3600}h ${(s % 3600) / 60}m"
    }

    /**
     * "Turn 3 · shell_execute", either part alone, or null. A turn of 0 and
     * the pseudo tool "thinking" are left out. [turnLabel] words the turn.
     * For the list of several sub agents, not the pill.
     */
    fun stepText(turn: Int, tool: String?, turnLabel: (Int) -> String): String? {
        val parts = listOfNotNull(
            if (turn > 0) turnLabel(turn) else null,
            tool?.trim()?.takeIf { it.isNotEmpty() && !it.equals("thinking", ignoreCase = true) },
        )
        return parts.takeIf { it.isNotEmpty() }?.joinToString(" · ")
    }

    /**
     * The turn beside the pill's clock ("Turn 3"): with one sub agent, once
     * it has a turn. With several the count stands there, and the lead
     * changes too often for one agent's turn to mean anything.
     */
    fun summaryTurn(count: Int, turn: Int, turnLabel: (Int) -> String): String? =
        if (count == 1 && turn > 0) turnLabel(turn) else null

    /**
     * The room the turn text holds: every digit as "0", a lone digit as
     * "00", so "Turn 9" -> "Turn 10" does not move the pill's edge (the
     * digits are tabular). Three digits widen it once, at turn 100.
     */
    fun turnWidthTemplate(text: String): String {
        val single = text.count { it.isDigit() } == 1
        return buildString { for (ch in text) append(if (ch.isDigit()) (if (single) "00" else "0") else ch.toString()) }
    }

    /** Shown beside the clock only with more than one. */
    fun countBadge(count: Int): String? = if (count > 1) count.toString() else null

    sealed class Tap {
        object Nothing : Tap()
        data class Jump(val jobId: String) : Tap()
        object List : Tap()
    }

    /** One sub agent: scroll to its card. Several: the list. */
    fun tapAction(ordered: List<Agent>): Tap = when (ordered.size) {
        0 -> Tap.Nothing
        1 -> Tap.Jump(ordered.single().jobId)
        else -> Tap.List
    }
}

/** [PAR-261117-01] Where a tap on the pill lands in the chat. Pure. */
internal object SubAgentJump {
    /**
     * The row of [rows] for the sub agent [jobId]: its newest progress card,
     * else its delegate block ([parentToolUseId]), else its newest callback of
     * any kind. Null when the chat shows none of them (yet).
     */
    fun targetKey(rows: List<FlatChatItem>, jobId: String, parentToolUseId: String?): String? {
        val callbacks = rows.filterIsInstance<FlatChatItem.AgentCallbackCard>().filter { it.callback.jobId == jobId }
        callbacks.lastOrNull { it.callback.kind == com.openminis.app.agent.jobs.AgentCallback.Kind.PROGRESS }?.let { return it.key }
        if (parentToolUseId != null) {
            rows.lastOrNull { it is FlatChatItem.AssistantToolUse && it.block.id == parentToolUseId }?.let { return it.key }
        }
        return callbacks.lastOrNull()?.key
    }
}

/**
 * [PAR-261117-01] A sub agent sending progress reports adds a card each time
 * ("running 3m · Turn 8", then "4m · Turn 11"...), which floods the chat
 * (iOS `ProgressFoldRules`). Shown, the reports of one job fold: the newest
 * of a run stands for the earlier ones, which are left out of the list until
 * unfolded. A run is the job's progress reports up to its final callback
 * (finished / interrupted), which always shows. Display only: the messages,
 * what the model is sent, export and search keep every report. Pure.
 */
object ProgressFoldRules {
    data class Row(
        val id: String,
        /** The job of a progress report. */
        val progressJob: String? = null,
        /** The job a final callback (finished / interrupted) ends. */
        val endsJob: String? = null,
    )

    data class Fold(
        val job: String,
        /** Earlier reports it stands for. */
        val earlier: Int,
        val expanded: Boolean,
    )

    data class Plan(
        /** Rows left out of the list. */
        val hidden: Set<String>,
        /** The newest report of each folded run, by row id. */
        val folds: Map<String, Fold>,
    )

    fun plan(rows: List<Row>, expanded: Set<String>): Plan {
        val hidden = HashSet<String>()
        val folds = HashMap<String, Fold>()
        val runs = LinkedHashMap<String, MutableList<String>>()
        fun close(job: String) {
            val ids = runs.remove(job) ?: return
            if (ids.size < 2) return
            val older = ids.dropLast(1)
            val open = job in expanded
            if (!open) hidden.addAll(older)
            folds[ids.last()] = Fold(job, older.size, open)
        }
        for (row in rows) {
            if (row.progressJob != null) runs.getOrPut(row.progressJob) { ArrayList() }.add(row.id)
            else if (row.endsJob != null) close(row.endsJob)
        }
        for (job in runs.keys.toList()) close(job)
        return Plan(hidden, folds)
    }
}
