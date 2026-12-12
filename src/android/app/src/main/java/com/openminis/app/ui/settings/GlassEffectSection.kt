package com.openminis.app.ui.settings

import android.content.SharedPreferences
import android.os.Build
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import com.openminis.app.R
import com.openminis.app.ui.chat.GlassDevice
import com.openminis.app.ui.chat.GlassLevel
import com.openminis.app.ui.chat.GlassOption
import com.openminis.app.ui.chat.glassOption
import com.openminis.app.ui.chat.glassSettingShown
import com.openminis.app.ui.chat.glassShownLevel
import com.openminis.app.ui.chat.rememberGlassInputs

/**
 * [UI-261102-08] Settings > Appearance > Glass Effect. Not there below API 31: a
 * device with no glass has nothing to choose and keeps the plain look. A choice is
 * stored as it is and limited where it is read, so a row that cannot be chosen
 * here never rewrites what was stored.
 */
@Composable
internal fun GlassEffectSection(prefs: SharedPreferences) {
    if (!glassSettingShown(Build.VERSION.SDK_INT)) return
    val inputs = rememberGlassInputs()
    val tier = GlassDevice.tier
    val systemReduces = inputs.signals.reduces
    val shown = glassShownLevel(inputs.chosen, tier, systemReduces)
    SettingsSection(
        header = stringResource(R.string.appearance_section_glass),
        footer = stringResource(if (systemReduces) R.string.appearance_glass_following_system else R.string.appearance_glass_footer),
    ) {
        GlassLevel.entries.forEachIndexed { i, level ->
            val option = glassOption(level, Build.VERSION.SDK_INT, tier, systemReduces)
            SettingsChoiceRow(
                title = stringResource(glassLevelLabel(level)),
                subtitle = when (option) {
                    GlassOption.RequiresAndroid13 -> stringResource(R.string.appearance_glass_requires_13)
                    GlassOption.Unsupported -> stringResource(R.string.appearance_glass_unsupported)
                    GlassOption.Available, GlassOption.FollowingSystem -> null
                },
                selected = level == shown,
                enabled = option == GlassOption.Available,
                onSelect = { prefs.edit().putString(KEY_GLASS_STYLE, level.token).apply() },
                showDivider = i < GlassLevel.entries.lastIndex,
            )
        }
    }
}

private fun glassLevelLabel(level: GlassLevel): Int = when (level) {
    GlassLevel.OFF -> R.string.appearance_glass_off
    GlassLevel.SUBTLE -> R.string.appearance_glass_subtle
    GlassLevel.STANDARD -> R.string.appearance_glass_standard
    GlassLevel.STRONG -> R.string.appearance_glass_strong
}
