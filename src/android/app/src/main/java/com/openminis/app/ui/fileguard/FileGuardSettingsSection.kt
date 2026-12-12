package com.openminis.app.ui.fileguard

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import android.content.SharedPreferences
import com.openminis.app.R
import com.openminis.app.fileguard.FileGuardSettings
import com.openminis.app.ui.settings.SettingsSection
import com.openminis.app.ui.settings.SettingsSwitchRow

/**
 * [FEAT-261121-06] Settings > Storage > Delete Protection: one switch per
 * folder (iOS FileGuardStorageSection). External folders have their own
 * switch on each folder's page. A change is picked up by FileGuardWiring
 * through the preferences listener; a running shell follows within seconds.
 */
@Composable
fun FileGuardSettingsSection() {
    val context = LocalContext.current
    val prefs = remember { FileGuardSettings.prefs(context) }
    var revision by remember { mutableStateOf(0) }
    DisposableEffect(prefs) {
        // Also changed from outside this page (minis-config), so observed.
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> revision++ }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    @Suppress("UNUSED_EXPRESSION") revision
    val rows = listOf(
        Triple(FileGuardSettings.KEY_SHARED, R.string.file_guard_settings_shared, null),
        Triple(FileGuardSettings.KEY_MEMORY, R.string.file_guard_settings_memory, null),
        Triple(FileGuardSettings.KEY_SKILLS, R.string.file_guard_settings_skills, null),
        Triple(FileGuardSettings.KEY_MCP_SERVERS, R.string.file_guard_settings_mcp_servers, null),
        Triple(FileGuardSettings.KEY_WORKSPACE, R.string.file_guard_settings_workspace, R.string.file_guard_settings_workspace_desc),
    )
    SettingsSection(
        header = stringResource(R.string.file_guard_settings_header),
        footer = stringResource(R.string.file_guard_settings_footer),
    ) {
        rows.forEachIndexed { index, (key, title, subtitle) ->
            SettingsSwitchRow(
                title = stringResource(title),
                subtitle = subtitle?.let { stringResource(it) },
                checked = FileGuardSettings.isOn(prefs, key),
                onCheckedChange = { prefs.edit().putBoolean(key, it).apply() },
                showDivider = index < rows.size - 1,
            )
        }
    }
}
