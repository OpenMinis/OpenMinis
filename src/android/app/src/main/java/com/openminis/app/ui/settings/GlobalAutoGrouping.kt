package com.openminis.app.ui.settings

import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext

/**
 * [FIX-261108-02] The global auto-grouping switch ([KEY_AUTO_GROUPING]) as
 * observed Compose state.
 *
 * Settings > Appearance and the group picker's first Groups row both read it
 * through here, and minis-config `chat.autoGrouping` writes the same
 * SharedPreferences key, so a change made in any one of the three shows in
 * the others at once (the iOS side gets the same from @AppStorage). Writes go
 * through [setAutoGroupingEnabled]; the listener then updates this state.
 */
@Composable
fun rememberGlobalAutoGrouping(): State<Boolean> {
    val context = LocalContext.current
    val prefs = remember(context) { getAppearancePrefs(context) }
    val state = remember(prefs) { mutableStateOf(prefs.getBoolean(KEY_AUTO_GROUPING, AUTO_GROUPING_DEFAULT)) }
    DisposableEffect(prefs) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { p, key ->
            if (key == KEY_AUTO_GROUPING || key == null) {
                state.value = p.getBoolean(KEY_AUTO_GROUPING, AUTO_GROUPING_DEFAULT)
            }
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        // A write that landed between the first read and registration.
        state.value = prefs.getBoolean(KEY_AUTO_GROUPING, AUTO_GROUPING_DEFAULT)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    return state
}
