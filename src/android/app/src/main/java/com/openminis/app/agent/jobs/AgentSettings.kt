package com.openminis.app.agent.jobs

import android.content.Context

/**
 * [T-p2-agent-settings] Settings › Agents. One switch, on by default — the
 * zero-configuration experience is the product (design v4 §9); the page
 * exists for the user who wants to turn delegation OFF, not to configure it.
 * Mirrors iOS HelperSettingsView / AIChatViewModel.helpersEnabled: the same
 * preference key, the same default.
 */
object AgentSettings {
    const val PREFS = "agent_settings"
    const val KEY_ENABLED = "agent.helpers.enabled"

    /**
     * [T-android-subagent-parallel-setting] Maximum active sub-agent jobs
     * across all parent conversations in this app process. Stored in the same
     * prefs file as the delegation switch and applied to the shared scheduler.
     */
    const val KEY_MAX_PARALLEL = "agent.helpers.maxParallel"
    const val DEFAULT_MAX_PARALLEL = 3
    const val MIN_MAX_PARALLEL = 1
    const val MAX_MAX_PARALLEL = 999

    /** Parsed + clamped, [DEFAULT_MAX_PARALLEL] when unset or unparseable. */
    fun maxParallel(context: Context): Int {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_MAX_PARALLEL, null) ?: return DEFAULT_MAX_PARALLEL
        val parsed = raw.trim().toIntOrNull() ?: return DEFAULT_MAX_PARALLEL
        return parsed.coerceIn(MIN_MAX_PARALLEL, MAX_MAX_PARALLEL)
    }

    /** Persists the clamped value; returns what was actually stored. */
    fun setMaxParallel(context: Context, value: Int): Int {
        val clamped = value.coerceIn(MIN_MAX_PARALLEL, MAX_MAX_PARALLEL)
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY_MAX_PARALLEL, clamped.toString()).apply()
        return clamped
    }

    /**
     * [T-tools-granular-switches] Delegates to
     * [com.openminis.app.tools.AgentToolSwitch.AGENTS], which is now the single
     * source of truth for "may the assistant delegate".
     *
     * Settings > Agents and Settings > Tools both present this choice, and two
     * independent keys would let them disagree: a user turning delegation off
     * on one page would still see it on, and still get the tool, from the
     * other. [KEY_ENABLED] is kept only so the one-time migration can read a
     * pre-split value.
     */
    fun isEnabled(context: Context): Boolean =
        com.openminis.app.tools.AgentToolSwitch.AGENTS.isEnabled(context)

    fun setEnabled(context: Context, enabled: Boolean) {
        com.openminis.app.tools.AgentToolSwitch.AGENTS.setEnabled(context, enabled)
    }
}
