package com.openminis.app.data

import android.content.Context
import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * App-level persisted "auto-compact on threshold" toggle.
 *
 * Mirrors iOS `AIChatViewModel.autoCompactEnabled`, whose backing store is the
 * UserDefaults key `autoCompactOnThreshold` (AIChatViewModel.swift:853). The
 * key name is reused verbatim so the two platforms stay greppable as one
 * feature.
 *
 * Semantics, matching iOS:
 *   - false (the default — iOS uses a bare `UserDefaults.bool`, which is false
 *     when unset): crossing the compact threshold before a send PROMPTS the
 *     user.
 *   - true: the same crossing compacts silently and then sends.
 *
 * Global rather than per-session on purpose: iOS persists it so "future
 * conversations inherit it", which is the whole point of the one-tap opt-in
 * offered on the prompt.
 */
object AutoCompactPrefs {
    /** [PAR-261111-04] Also the backing store of minis-config `chat.autoCompact`. */
    const val PREFS = "minis_auto_compact_prefs"
    const val KEY_ENABLED = "autoCompactOnThreshold"

    @Volatile
    private var appContext: Context? = null

    /**
     * [PAR-261111-04] The live value. Settings › Appearance › Context, the
     * chat menu and minis-config all change it, and each open chat's menu
     * follows it - a per-chat copy taken at open went stale after a change
     * made elsewhere.
     */
    private val _enabled = MutableStateFlow(false)
    val enabled: StateFlow<Boolean> = _enabled.asStateFlow()

    /**
     * Picks up a write made straight to the prefs file (minis-config's
     * PrefsBoolField). Held here: SharedPreferences keeps listeners weakly.
     */
    private val listener = SharedPreferences.OnSharedPreferenceChangeListener { p, key ->
        if (key == KEY_ENABLED) _enabled.value = p.getBoolean(KEY_ENABLED, false)
    }

    fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * Capture the app context and warm the cache. Called from MinisApp.onCreate,
     * so [isEnabled] is safe from call sites that have no Context — the same
     * arrangement [FastModePrefs] uses.
     */
    fun prime(context: Context) {
        appContext = context.applicationContext
        val p = prefs(context)
        _enabled.value = p.getBoolean(KEY_ENABLED, false)
        p.registerOnSharedPreferenceChangeListener(listener)
    }

    /** Context-free read. False before [prime] runs, matching a fresh install. */
    fun isEnabled(): Boolean = _enabled.value

    fun setEnabled(context: Context, enabled: Boolean) {
        _enabled.value = enabled
        prefs(context).edit().putBoolean(KEY_ENABLED, enabled).apply()
    }

    /**
     * Context-free write for the in-chat one-tap opt-in ("Compact & always
     * auto-compact"), which runs from the ViewModel where no Activity context
     * is at hand. No-ops the persist step if [prime] never ran, but still
     * updates the cache so the current process behaves as asked.
     */
    fun setEnabled(enabled: Boolean) {
        _enabled.value = enabled
        appContext?.let { prefs(it).edit().putBoolean(KEY_ENABLED, enabled).apply() }
    }
}
