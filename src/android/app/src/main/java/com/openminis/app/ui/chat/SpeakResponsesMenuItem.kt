package com.openminis.app.ui.chat

import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.res.stringResource
import com.openminis.app.R
import com.openminis.app.speech.VoiceOutputState
import com.openminis.app.ui.components.MenuItemIcon
import com.openminis.app.ui.components.MenuSymbols
import com.openminis.app.ui.settings.SettingsSwitch

/**
 * [PAR-261104-01] "Speak Responses" switch in the chat's overflow menu, as on
 * iOS (ChatToolbarHost "Speak Responses" toggle). Before this the only way to
 * turn reply read-aloud on was the "Read replies" pill inside the voice input
 * panel. Both drive the same [VoiceOutputState.isEnabled], so they always agree.
 *
 * Checked while read-aloud is enabled, muted or not, as iOS shows
 * `speakEnabled`. Switching it on also lifts a mute, so the next reply is heard;
 * switching it off stops playback (handled by [VoiceOutputState.setEnabled]).
 * The menu stays open, like the other switches in it.
 *
 * Kept out of ChatScreen's body on purpose: that function is near the register
 * limit D8 can verify (see the ChatScreen VerifyError note).
 */
@Composable
internal fun SpeakResponsesMenuItem() {
    val enabled by VoiceOutputState.isEnabled.collectAsState()
    val set: (Boolean) -> Unit = { on ->
        if (on) VoiceOutputState.activateForExplicitReadAloud() else VoiceOutputState.setEnabled(false)
    }
    DropdownMenuItem(
        text = { Text(stringResource(R.string.chat_menu_speak_responses)) },
        onClick = { set(!enabled) },
        leadingIcon = { MenuItemIcon(MenuSymbols.VolumeUp) },
        trailingIcon = { SettingsSwitch(checked = enabled, onCheckedChange = set) },
    )
}
