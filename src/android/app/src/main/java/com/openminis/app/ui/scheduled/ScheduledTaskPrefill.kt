package com.openminis.app.ui.scheduled

import com.openminis.app.R
import java.net.URLEncoder

/**
 * [FEAT-261126-02] How a scheduled task's run is delivered, as the editor's
 * segmented control shows it. Public so the home list's long-press Schedule
 * submenu can name the mode it opens the editor in.
 *
 * [routeValue] is the navigation query value; it is a stable, lowercase token
 * independent of the enum constant's name.
 */
enum class ScheduledTargetKind(val routeValue: String) {
    NEW("new"),
    FOLLOW_UP("follow_up"),
    RERUN("rerun"),
    AGENT("agent"),
    ;

    companion object {
        /**
         * Decodes a route value. Accepts the route token or the constant name,
         * case-insensitively; anything else (null, blank, unknown) falls back
         * to [NEW], the mode the editor opens in from the "+" button.
         */
        fun fromRoute(value: String?): ScheduledTargetKind {
            val v = value?.trim()?.takeIf { it.isNotEmpty() } ?: return NEW
            return entries.firstOrNull {
                it.routeValue.equals(v, ignoreCase = true) || it.name.equals(v, ignoreCase = true)
            } ?: NEW
        }
    }
}

/**
 * [FEAT-261126-02] Pure logic behind "Schedule" in the home list's long-press
 * menu: the submenu's items, the editor route that carries the chosen mode and
 * chat, and what the editor preselects from it.
 */
object ScheduledTaskPrefill {

    /** The submenu, in display order, with each item's label. */
    val menuItems: List<Pair<ScheduledTargetKind, Int>> = listOf(
        ScheduledTargetKind.FOLLOW_UP to R.string.sessionlist_schedule_followup,
        ScheduledTargetKind.RERUN to R.string.sessionlist_schedule_rerun,
        ScheduledTargetKind.AGENT to R.string.sessionlist_schedule_agent,
        ScheduledTargetKind.NEW to R.string.sessionlist_schedule_new,
    )

    /**
     * The editor route for a new task opened in [kind] for [sessionId].
     * Same path as `Routes.scheduledTaskEdit(null)`; the extra query
     * arguments are optional, so every existing route keeps working.
     */
    fun newTaskRoute(kind: ScheduledTargetKind, sessionId: String?): String {
        val sid = sessionId?.takeIf { it.isNotBlank() }
        val query = buildList {
            add("targetKind=${kind.routeValue}")
            if (sid != null) add("sessionId=${encode(sid)}")
        }
        return "scheduled_tasks/edit?" + query.joinToString("&")
    }

    /** What the editor preselects for a new task. */
    data class Prefill(val kind: ScheduledTargetKind, val sessionId: String?)

    /**
     * Resolves the editor's prefill. Null when editing an existing task
     * ([taskId] non-null): the stored task wins and the arguments are ignored.
     * A new-chat task has no target chat, so the session is dropped for [NEW].
     */
    fun resolve(taskId: String?, kind: ScheduledTargetKind, sessionId: String?): Prefill? {
        if (taskId != null) return null
        if (kind == ScheduledTargetKind.NEW) return Prefill(kind, null)
        return Prefill(kind, sessionId?.takeIf { it.isNotBlank() })
    }

    /**
     * The message a Re-run task opened from a chat starts on: the chat's latest
     * user message (latest `createdAt`; on a tie, the later one in the list).
     * Null when the chat has no user message, which leaves the task unsavable
     * until the user picks another chat.
     */
    fun defaultRerunMessage(
        messages: List<ScheduledTasksViewModel.MessageOption>,
    ): ScheduledTasksViewModel.MessageOption? =
        messages.withIndex()
            .maxWithOrNull(compareBy({ it.value.createdAt }, { it.index }))
            ?.value

    /** Query-value encoding Navigation decodes back (space as %20, not +). */
    private fun encode(value: String): String =
        URLEncoder.encode(value, "UTF-8").replace("+", "%20")
}
