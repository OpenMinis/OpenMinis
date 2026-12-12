package com.openminis.app.ui.settings

import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.res.stringResource
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.repository.ProviderRepository
import com.openminis.app.ui.components.RowLabel
import com.openminis.app.ui.components.SectionTextField
import com.openminis.app.R
import com.openminis.app.ui.components.MinisButton
import com.openminis.app.provider.voice.CustomVoiceEntry
import com.openminis.app.provider.voice.CustomVoiceProtocols
import com.openminis.app.provider.voice.VoiceProviderFactory

/**
 * Add Custom Model — adopts the SettingsScaffold/SettingsSection toolkit
 * (T78). Single Identity section grouping the Model ID + Display Name
 * fields, with a footer caption explaining what the fields are for.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AddCustomModelScreen(
    instanceId: String,
    providerRepository: ProviderRepository,
    onBack: () -> Unit,
    /**
     * [PAR-261111-03] "Add Custom Voice" (Voice Services): the same form for a
     * voice id - vendor example as placeholder, Audio Output fixed on. Every
     * other caller stays Add Custom Model.
     */
    voiceMode: Boolean = false,
) {
    val instance = providerRepository.instance(instanceId)

    if (instance == null) {
        onBack()
        return
    }

    var modelId by remember { mutableStateOf("") }
    var displayName by remember { mutableStateOf("") }
    // [PAR-261112-02] "Test Voice": Quick Test on an unsaved copy of the voice.
    var auditionEntry by remember { mutableStateOf<ModelEntry?>(null) }
    // [FEAT-261104-05] A speech vendor's custom-voice hint (same routing as
    // read-aloud) and the MiniMax voice_id naming check - a hint only, saving
    // is never refused.
    val voiceVendor = remember(instanceId) { VoiceProviderFactory.customVoiceVendor(instance) }
    val customVoiceHint = voiceVendor?.let { stringResource(customVoiceHintRes(it)) }
    val trimmedId = modelId.trim()
    val showMiniMaxWarning = voiceVendor == CustomVoiceProtocols.Vendor.MINIMAX && trimmedId.isNotEmpty() &&
        !CustomVoiceProtocols.miniMaxIsModelId(trimmedId) && !CustomVoiceProtocols.miniMaxVoiceIdLooksValid(trimmedId)

    SettingsScaffold(
        title = stringResource(if (voiceMode) R.string.custom_voice_add else R.string.provider_detail_add_custom_model),
        onBack = onBack,
    ) {
        SettingsSection(
            header = stringResource(R.string.add_provider_identity),
            footer = if (voiceMode) stringResource(R.string.custom_voice_display_name_footer)
                else stringResource(R.string.add_custom_model_id_footer, instance.providerType.displayName),
        ) {
            SettingsCardBlock {
                RowLabel(text = stringResource(if (voiceMode) R.string.custom_voice_voice_id else R.string.add_custom_model_model_id))
                SectionTextField(
                    value = modelId,
                    onValueChange = { modelId = it },
                    placeholder = if (voiceMode) CustomVoiceEntry.placeholder(voiceVendor) ?: ""
                        else stringResource(R.string.add_custom_model_eg_id_placeholder),
                    singleLine = true,
                    textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                )
                Spacer(Modifier.height(12.dp))
                RowLabel(text = stringResource(R.string.add_custom_model_display_name_optional))
                SectionTextField(
                    value = displayName,
                    onValueChange = { displayName = it },
                    singleLine = true,
                )
            }
        }
        if (customVoiceHint != null) {
            Text(
                text = customVoiceHint,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 32.dp, vertical = 4.dp),
            )
        }
        if (showMiniMaxWarning) {
            Text(
                text = stringResource(R.string.custom_voice_minimax_id_warning),
                style = MaterialTheme.typography.bodySmall,
                color = androidx.compose.ui.graphics.Color(0xFFE67E22),
                modifier = Modifier.padding(horizontal = 32.dp, vertical = 4.dp),
            )
        }

        // [PAR-261112-02] Listen before saving (iOS d330dba8e). The test
        // shows the vendor's own error and never blocks Save.
        if (voiceMode) {
            SettingsSection(footer = stringResource(R.string.custom_voice_test_footer)) {
                val canTest = modelId.isNotBlank()
                SettingsRow(
                    title = stringResource(R.string.custom_voice_test),
                    icon = Icons.Outlined.PlayCircle,
                    onClick = if (canTest) {
                        { auditionEntry = CustomVoiceEntry.auditionEntry(instanceId, modelId, displayName, instance.providerType.displayName) }
                    } else null,
                    showChevron = false,
                    showDivider = false,
                    titleColor = if (canTest) MaterialTheme.colorScheme.primary
                        else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f),
                    iconColor = if (canTest) MaterialTheme.colorScheme.primary
                        else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f),
                )
            }
        }

        Spacer(Modifier.height(20.dp))
        MinisButton(
            onClick = {
                val name = displayName.ifBlank { modelId }
                val model = if (voiceMode) {
                    CustomVoiceEntry.model(modelId, displayName, instance.providerType.displayName)
                } else {
                    LLMModel(
                        id = modelId.trim(),
                        displayName = name.trim(),
                        provider = instance.providerType.displayName,
                    )
                }
                val entry = ModelEntry(
                    providerInstanceId = instanceId,
                    baseModel = model,
                    isCustom = true,
                )
                providerRepository.addEntry(entry)
                onBack()
            },
            enabled = modelId.isNotBlank(),
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp),
        ) {
            Text(stringResource(R.string.common_save))
        }
        Spacer(Modifier.height(20.dp))
    }

    auditionEntry?.let { entry ->
        com.openminis.app.ui.components.QuickTestSheet(
            entry = entry,
            providerRepository = providerRepository,
            onDismiss = { auditionEntry = null },
        )
    }
}

/** [FEAT-261104-05] Where a voice vendor's custom voice ID comes from and what to type. */
internal fun customVoiceHintRes(vendor: CustomVoiceProtocols.Vendor): Int = when (vendor) {
    CustomVoiceProtocols.Vendor.ELEVENLABS -> R.string.custom_voice_hint_elevenlabs
    CustomVoiceProtocols.Vendor.MINIMAX -> R.string.custom_voice_hint_minimax
    CustomVoiceProtocols.Vendor.DOUBAO -> R.string.custom_voice_hint_doubao
    CustomVoiceProtocols.Vendor.ALIBABA -> R.string.custom_voice_hint_alibaba
    CustomVoiceProtocols.Vendor.ZHIPU -> R.string.custom_voice_hint_zhipu
    CustomVoiceProtocols.Vendor.XUNFEI -> R.string.custom_voice_hint_xunfei
    CustomVoiceProtocols.Vendor.FISHAUDIO -> R.string.custom_voice_hint_fishaudio
}
