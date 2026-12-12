package com.openminis.app.ui.settings

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.AltRoute
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Diamond
import androidx.compose.material.icons.filled.FlashOn
import androidx.compose.material.icons.filled.Hub
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.filled.Key
import androidx.compose.material.icons.outlined.GraphicEq
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.res.stringResource
import com.openminis.app.auth.OpenAIOAuthManager
import com.openminis.app.auth.OpenRouterOAuthManager
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.repository.ProviderRepository
import com.openminis.app.R
import com.openminis.app.ui.components.SecretKeyboardOptions
import kotlinx.coroutines.launch
import java.util.UUID
import com.openminis.app.ui.components.MinisButton
import com.openminis.app.ui.components.RowLabel
import com.openminis.app.ui.components.SectionTextField

private enum class AddProviderStep {
    CHOOSE_TYPE,
    CHOOSE_CREDENTIAL,
    CONFIGURE,
}

@Composable
fun AddProviderScreen(
    providerRepository: ProviderRepository,
    onBack: () -> Unit,
    onSaved: () -> Unit,
) {
    var step by remember { mutableStateOf(AddProviderStep.CHOOSE_TYPE) }
    var selectedType by remember { mutableStateOf<ProviderType?>(null) }
    var selectedCredential by remember { mutableStateOf<ProviderCredential?>(null) }
    // [T-android-provider-voice] Non-null when the flow was entered from a
    // Voice Chat Provider template row — preseeds type/base URL/label/appendV1
    // on the configure step (mirrors iOS applyVoiceTemplate).
    var selectedVoiceTemplate by remember {
        mutableStateOf<com.openminis.app.data.model.VoiceProviderTemplate?>(null)
    }

    // Unified back handler: reuse each step's onBack so predictive-back gesture
    // and the top-bar arrow behave identically (go back to prior step, not exit).
    val handleBack: () -> Unit = {
        when (step) {
            AddProviderStep.CHOOSE_TYPE -> onBack()
            AddProviderStep.CHOOSE_CREDENTIAL -> {
                step = AddProviderStep.CHOOSE_TYPE
                selectedType = null
            }
            AddProviderStep.CONFIGURE -> {
                // Voice-template entry skipped the credential step entirely —
                // back returns straight to the type/template list.
                if (selectedVoiceTemplate != null) {
                    step = AddProviderStep.CHOOSE_TYPE
                    selectedType = null
                    selectedVoiceTemplate = null
                } else {
                    val creds = availableCredentials(selectedType!!)
                    if (creds.size == 1) {
                        step = AddProviderStep.CHOOSE_TYPE
                        selectedType = null
                    } else {
                        step = AddProviderStep.CHOOSE_CREDENTIAL
                    }
                }
                selectedCredential = null
            }
        }
    }

    // Intercept system back on inner steps; let outer handler pop the route on step 0.
    BackHandler(enabled = step != AddProviderStep.CHOOSE_TYPE) { handleBack() }

    when (step) {
        AddProviderStep.CHOOSE_TYPE -> ChooseProviderScreen(
            onBack = handleBack,
            onSelect = { type ->
                selectedType = type
                val creds = availableCredentials(type)
                if (creds.size == 1) {
                    // Skip credential picker if only one option
                    selectedCredential = creds.first()
                    step = AddProviderStep.CONFIGURE
                } else {
                    step = AddProviderStep.CHOOSE_CREDENTIAL
                }
            },
            onSelectVoiceTemplate = { template ->
                // Mirror iOS applyVoiceTemplate: pick the underlying protocol,
                // force API-key credential, jump straight to configure.
                selectedVoiceTemplate = template
                selectedType = template.providerType
                selectedCredential = ProviderCredential.apiKey
                step = AddProviderStep.CONFIGURE
            },
        )
        AddProviderStep.CHOOSE_CREDENTIAL -> ChooseCredentialScreen(
            providerType = selectedType!!,
            onBack = handleBack,
            onSelect = { credential ->
                selectedCredential = credential
                step = AddProviderStep.CONFIGURE
            },
        )
        AddProviderStep.CONFIGURE -> ConfigureProviderScreen(
            providerType = selectedType!!,
            credentialType = selectedCredential!!,
            providerRepository = providerRepository,
            voiceTemplate = selectedVoiceTemplate,
            onBack = handleBack,
            onSaved = onSaved,
        )
    }
}

/** Display order matching iOS. */
private val providerDisplayOrder = listOf(
    ProviderType.openAI,
    ProviderType.anthropic,
    ProviderType.gemini,
    ProviderType.xAI,
    ProviderType.kimiCode,
    ProviderType.openRouter,
)

// [T-copilot-provider] Copilot is appended to `providerDisplayOrder` at the
// call site, gated on CopilotFeatureFlag. Gating the LIST rather than the enum
// is what makes the kill switch cheap: an instance a user already created keeps
// decoding, rendering and running — flipping the flag off stops new sign-ups
// without stranding anyone mid-conversation or making their saved provider
// un-decodable.

/** Icon and color per provider type, matching iOS SF Symbols. */
// internal: the home-screen widgets draw a provider with the same icon (widget/WidgetProviderIcons).
internal fun providerIcon(type: ProviderType): Pair<ImageVector, Color> = when (type) {
    ProviderType.openAI -> Icons.Default.Hub to Color(0xFF4CAF50)           // green
    ProviderType.anthropic -> Icons.Default.AutoAwesome to Color(0xFFAB47BC) // purple
    ProviderType.gemini -> Icons.Default.Diamond to Color(0xFF42A5F5)        // blue
    ProviderType.openRouter -> Icons.Default.AltRoute to Color(0xFF00BCD4)    // cyan
    ProviderType.xAI -> Icons.Default.FlashOn to Color(0xFFFF7043)           // orange — Grok visual cue
    // [T-kimi-oauth] Indigo — matches iOS's Kimi accent.
    ProviderType.kimiCode -> Icons.Default.Terminal to Color(0xFF5C6BC0)
    // [T-copilot-provider] GitHub purple.
    ProviderType.githubCopilot -> Icons.Default.Terminal to Color(0xFF6E5494)
    // [T-android-provider-type-parity] Types that arrive only from an iOS
    // package / newer build; never offered in addableProviderTypes, but the
    // icon helper is also used to render an already-restored instance.
    ProviderType.openAIResponses -> Icons.Default.Hub to Color(0xFF4CAF50)
    ProviderType.antigravity,
    ProviderType.unsupported -> Icons.Default.Cloud to Color(0xFF9E9E9E)
}

/** Returns available credential types per provider. */
private fun availableCredentials(type: ProviderType): List<ProviderCredential> {
    return when (type) {
        ProviderType.openRouter -> listOf(ProviderCredential.apiKey, ProviderCredential.oauth)
        ProviderType.anthropic,
        ProviderType.openAI -> listOf(ProviderCredential.apiKey, ProviderCredential.oauth)
        ProviderType.gemini -> listOf(ProviderCredential.apiKey)
        // xAI Grok primarily targets SuperGrok / X Premium+ OAuth, but also
        // offers a plain API key path (api.x.ai). Mirror OpenAI's pattern
        // of exposing both so users on tiers without OAuth API access can
        // still configure manually.
        ProviderType.xAI -> listOf(ProviderCredential.oauth, ProviderCredential.apiKey)
        // [T-kimi-oauth] Primary target is the Coding Plan device-code
        // sign-in; a manual Moonshot API key remains available.
        ProviderType.kimiCode -> listOf(ProviderCredential.oauth, ProviderCredential.apiKey)
        // [T-copilot-provider] OAuth ONLY. There is no user-obtainable API key
        // for the Copilot chat endpoint — offering a key field would invite
        // people to paste a GitHub PAT, which the endpoint rejects.
        ProviderType.githubCopilot -> listOf(ProviderCredential.oauth)
        // [T-android-provider-type-parity] Responses API instances authenticate
        // exactly like OpenAI ones (API key, or a Codex OAuth login).
        ProviderType.openAIResponses -> listOf(ProviderCredential.apiKey, ProviderCredential.oauth)
        // Undrivable types: an API key is the only thing worth showing, and the
        // screen never offers them for creation anyway.
        ProviderType.antigravity,
        ProviderType.unsupported -> listOf(ProviderCredential.apiKey)
    }
}

// -- Step 1: Choose Provider Type --

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ChooseProviderScreen(
    onBack: () -> Unit,
    onSelect: (ProviderType) -> Unit,
    onSelectVoiceTemplate: (com.openminis.app.data.model.VoiceProviderTemplate) -> Unit = {},
) {
    SettingsScaffold(
        title = stringResource(R.string.provider_list_add_provider),
        onBack = onBack,
    ) {
        // [T-android-copilot-row-consent-only] Copilot is a plain row here, like
        // every other OAuth provider (xAI, Kimi Code): tap it and the sign-in
        // flow opens on its risk notice, which must be accepted before any
        // network call is made.
        //
        // It used to be hidden behind a `copilotProviderEnabled` switch in its
        // own section below. That was removed for the reason iOS removed the
        // same construct: the switch and the notice carried the SAME warning,
        // so the user read it twice and acted twice to reach one result, and
        // the switch's section occupied a permanent titled block of this screen
        // — subtitle and footer both restating the risk — to control the
        // visibility of a single row. The row's own subtitle states the
        // unofficial status, and the disclaimer dialog is the gate that
        // actually matters, since it stands between the user and the first
        // request.
        val context = LocalContext.current
        val offeredTypes = providerDisplayOrder + ProviderType.githubCopilot
        SettingsSection(
            header = stringResource(R.string.add_provider_choose_provider),
            footer = stringResource(R.string.add_provider_you_can_add_multiple_instances_of_the_sa),
        ) {
            offeredTypes.forEachIndexed { index, type ->
                val displayTitle = when (type) {
                    ProviderType.openAI -> "OpenAI / Compatible API"
                    ProviderType.anthropic -> "Anthropic / Compatible API"
                    ProviderType.gemini -> "Google Gemini"
                    ProviderType.openRouter -> "OpenRouter"
                    ProviderType.xAI -> "xAI (Grok)"
                    ProviderType.kimiCode -> "Kimi Code"
                    ProviderType.githubCopilot -> "GitHub Copilot"
                    // [T-android-provider-type-parity] Fall back to the enum's
                    // own display name for types this screen doesn't curate.
                    ProviderType.openAIResponses,
                    ProviderType.antigravity,
                    ProviderType.unsupported -> type.displayName
                }
                // Describe which vendors each protocol supports, rather than a
                // raw built-in model count.
                val subtitleRes = when (type) {
                    ProviderType.openAI -> R.string.add_provider_subtitle_openai
                    ProviderType.anthropic -> R.string.add_provider_subtitle_anthropic
                    ProviderType.gemini -> R.string.add_provider_subtitle_gemini
                    ProviderType.openRouter -> R.string.add_provider_subtitle_openrouter
                    ProviderType.xAI -> R.string.add_provider_subtitle_xai
                    ProviderType.kimiCode -> R.string.add_provider_subtitle_kimi
                    ProviderType.githubCopilot -> R.string.add_provider_subtitle_copilot
                    // [T-android-provider-type-parity] Not offered for
                    // creation; reuse the OpenAI copy for the Responses API and
                    // a generic line for the undrivable types.
                    ProviderType.openAIResponses -> R.string.add_provider_subtitle_openai
                    ProviderType.antigravity,
                    ProviderType.unsupported -> R.string.add_provider_subtitle_openai
                }
                val (icon, iconColor) = providerIcon(type)
                SettingsRow(
                    title = displayTitle,
                    subtitle = stringResource(subtitleRes),
                    icon = icon,
                    iconColor = iconColor,
                    onClick = { onSelect(type) },
                    showDivider = index < offeredTypes.size - 1,
                )
            }
        }

        // [T-android-provider-voice] Voice Chat Providers — one row per voice
        // vendor template. Tapping prefills the underlying protocol + base URL
        // and jumps to configure (mirrors iOS voiceProviderSection).
        val templates = com.openminis.app.data.model.VoiceProviderTemplate.all
        val templateNotes = templates.mapNotNull { it.note }
        SettingsSection(
            header = stringResource(R.string.add_provider_voice_chat_providers),
            footer = (
                listOf(stringResource(R.string.add_provider_voice_templates_footer)) + templateNotes
                ).joinToString("\n"),
        ) {
            templates.forEachIndexed { index, template ->
                val capabilityRes = when (template.capability) {
                    com.openminis.app.data.model.VoiceProviderTemplate.Capability.TTS ->
                        R.string.add_provider_voice_capability_tts
                    com.openminis.app.data.model.VoiceProviderTemplate.Capability.ASR ->
                        R.string.add_provider_voice_capability_asr
                    com.openminis.app.data.model.VoiceProviderTemplate.Capability.BOTH ->
                        R.string.add_provider_voice_capability_both
                }
                SettingsRow(
                    title = template.name,
                    subtitle = stringResource(capabilityRes),
                    icon = Icons.Outlined.GraphicEq,
                    onClick = { onSelectVoiceTemplate(template) },
                    showDivider = index < templates.size - 1,
                )
            }
        }
        Spacer(Modifier.height(24.dp))
    }
}

// -- Step 2: Choose Credential Type --

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ChooseCredentialScreen(
    providerType: ProviderType,
    onBack: () -> Unit,
    onSelect: (ProviderCredential) -> Unit,
) {
    val credentials = availableCredentials(providerType)

    SettingsScaffold(
        title = stringResource(R.string.add_provider_auth_method),
        onBack = onBack,
    ) {
        SettingsSection(
            header = stringResource(R.string.add_provider_choose_authentication),
            footer = stringResource(R.string.add_provider_pick_the_auth_method_that_matches_your_a),
        ) {
            credentials.forEachIndexed { index, credential ->
                val (title, description, icon) = when (credential) {
                    ProviderCredential.apiKey -> Triple(
                        stringResource(R.string.provider_list_api_key),
                        apiKeyDescription(providerType),
                        Icons.Default.Key,
                    )
                    ProviderCredential.oauth -> Triple(
                        "OAuth",
                        oauthDescription(providerType),
                        Icons.Default.Person,
                    )
                }
                SettingsRow(
                    title = title,
                    subtitle = description,
                    icon = icon,
                    onClick = { onSelect(credential) },
                    showDivider = index < credentials.size - 1,
                )
            }
        }
        Spacer(Modifier.height(24.dp))
    }
}

@Composable
private fun apiKeyDescription(type: ProviderType): String = when (type) {
    ProviderType.openAI -> stringResource(R.string.auth_desc_api_key_openai)
    ProviderType.anthropic -> stringResource(R.string.auth_desc_api_key_account, "Anthropic")
    ProviderType.gemini -> stringResource(R.string.auth_desc_api_key_account, "Google Gemini")
    ProviderType.openRouter -> stringResource(R.string.auth_desc_api_key_account, "OpenRouter")
    ProviderType.xAI -> stringResource(R.string.auth_desc_api_key_xai)
    ProviderType.kimiCode -> stringResource(R.string.auth_desc_api_key_account, "Moonshot")
    // [T-copilot-provider] Never offered (availableCredentials returns OAuth
    // only); present because this helper is total over the enum.
    ProviderType.githubCopilot -> stringResource(R.string.auth_desc_copilot_requires_github)
    ProviderType.openAIResponses -> stringResource(R.string.auth_desc_api_key_responses)
    ProviderType.antigravity,
    ProviderType.unsupported -> stringResource(R.string.auth_desc_unsupported)
}

@Composable
private fun oauthDescription(type: ProviderType): String = when (type) {
    ProviderType.anthropic -> stringResource(R.string.auth_desc_oauth_claude)
    ProviderType.gemini -> stringResource(R.string.auth_desc_oauth_google)
    ProviderType.openAI -> stringResource(R.string.auth_desc_oauth_codex)
    ProviderType.xAI -> stringResource(R.string.auth_desc_oauth_xai)
    ProviderType.openRouter -> stringResource(R.string.auth_desc_oauth_openrouter)
    ProviderType.kimiCode -> stringResource(R.string.auth_desc_oauth_kimi)
    ProviderType.githubCopilot -> stringResource(R.string.auth_desc_oauth_github)
    ProviderType.openAIResponses -> stringResource(R.string.auth_desc_oauth_codex)
    ProviderType.antigravity,
    ProviderType.unsupported -> stringResource(R.string.auth_desc_unsupported)
}

// -- Step 3: Configure & Save --

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ConfigureProviderScreen(
    providerType: ProviderType,
    credentialType: ProviderCredential,
    providerRepository: ProviderRepository,
    voiceTemplate: com.openminis.app.data.model.VoiceProviderTemplate? = null,
    onBack: () -> Unit,
    onSaved: () -> Unit,
) {
    // Compute default label with auto-increment (e.g. "OpenAI", "OpenAI 2", ...)
    // A voice template preseeds its vendor name instead of the protocol name.
    val config by providerRepository.config.collectAsState()
    val defaultLabel = remember(config) {
        val baseName = voiceTemplate?.name ?: providerType.displayName
        val existingLabels = config.instances.map { it.label }.toSet()
        if (baseName !in existingLabels) baseName
        else {
            var n = 2
            while ("$baseName $n" in existingLabels) n++
            "$baseName $n"
        }
    }

    var label by remember { mutableStateOf(defaultLabel) }
    // [T-provider-name-chinese, port iOS 7b283951] Flips true the
    // first time the user types into the label field. While `false`, the
    // LaunchedEffect below keeps `label` glued to the auto-incremented
    // default, so adding a second OpenAI instance picks up "OpenAI 2"
    // automatically. Once the user edits the label (even just to clear
    // it for typing — including non-ASCII like CJK / kana / emoji),
    // the seed is suppressed so further provider-list changes never
    // clobber what they typed. Without this gate the `remember(config)`
    // recomputation, combined with Compose tearing down + recreating
    // ConfigureProviderScreen on step navigation, makes the field
    // appear to reject Chinese — the iOS root cause a user
    // reported, with the same Android equivalent here.
    var labelEdited by remember { mutableStateOf(false) }
    androidx.compose.runtime.LaunchedEffect(defaultLabel, labelEdited) {
        if (!labelEdited) label = defaultLabel
    }
    var apiKey by remember { mutableStateOf("") }
    var customBaseURL by remember { mutableStateOf(voiceTemplate?.baseURL ?: "") }

    SettingsScaffold(
        // [PAR-261112-02] A voice vendor's form names the vendor ("Configure
        // ElevenLabs"), not the protocol it rides on ("Configure OpenAI").
        title = stringResource(R.string.add_provider_configure_provider, voiceTemplate?.name ?: providerType.displayName),
        onBack = onBack,
    ) {
        // Identity section — Label only. Each provider auto-suggests a
        // unique label so users don't have to type one for the common case.
        SettingsSection(
            header = stringResource(R.string.add_provider_identity),
            footer = stringResource(R.string.add_provider_the_label_is_shown_in_the_provider_list_),
        ) {
            SettingsCardBlock {
                RowLabel(text = stringResource(R.string.provider_detail_label))
                SectionTextField(
                    value = label,
                    onValueChange = {
                        label = it
                        labelEdited = true
                    },
                    placeholder = providerType.displayName,
                    singleLine = true,
                )
            }
        }

        when (credentialType) {
            ProviderCredential.apiKey -> ApiKeyConfigSection(
                providerType = providerType,
                label = label,
                apiKey = apiKey,
                onApiKeyChange = { apiKey = it },
                customBaseURL = customBaseURL,
                onCustomBaseURLChange = { customBaseURL = it },
                providerRepository = providerRepository,
                initialAppendV1 = voiceTemplate?.appendV1,
                keyGuide = voiceTemplate?.let { voiceKeyGuideRes(it.id) }?.let { stringResource(it) },
                keyApplyURL = voiceTemplate?.keyApplyURL,
                onSaved = onSaved,
            )
            ProviderCredential.oauth -> OAuthConfigSection(
                providerType = providerType,
                label = label,
                providerRepository = providerRepository,
                onSaved = onSaved,
            )
        }

        Spacer(Modifier.height(24.dp))
    }
}

@Composable
private fun ColumnScope.ApiKeyConfigSection(
    providerType: ProviderType,
    label: String,
    apiKey: String,
    onApiKeyChange: (String) -> Unit,
    customBaseURL: String,
    onCustomBaseURLChange: (String) -> Unit,
    providerRepository: ProviderRepository,
    // [T-android-provider-voice] Voice templates carry their own v1-suffix
    // policy (e.g. MiMo appends /v1, ElevenLabs must not). null = type default.
    initialAppendV1: Boolean? = null,
    // [PAR-261111-03] A voice template's "how to get a key" sentence and the
    // vendor's key page (iOS 1d8b2801b). Null for a plain protocol pick.
    keyGuide: String? = null,
    keyApplyURL: String? = null,
    onSaved: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var showApiKeyPlaintext by remember { mutableStateOf(false) }
    var appendV1Suffix by remember {
        mutableStateOf(initialAppendV1 ?: (providerType != ProviderType.gemini))
    }
    // OpenAI API Format: false = Chat Completions, true = Responses API
    var useResponsesAPI by remember { mutableStateOf(false) }

    // ── Credential ──────────────────────────────────────────────────────
    val keyPlaceholder = when (providerType) {
        ProviderType.anthropic -> "sk-ant-..."
        ProviderType.openAI -> "sk-..."
        ProviderType.gemini -> "Gemini API Key..."
        ProviderType.openRouter -> "sk-or-..."
        ProviderType.xAI -> "xai-..."
        ProviderType.kimiCode -> "sk-..."
        // Unreachable: Copilot offers no API-key credential.
        ProviderType.githubCopilot -> ""
        ProviderType.openAIResponses -> "sk-..."
        ProviderType.antigravity,
        ProviderType.unsupported -> "API Key..."
    }
    SettingsSection(
        header = stringResource(R.string.add_provider_credential),
        footer = stringResource(R.string.add_provider_your_key_is_stored_securely_in_encrypted),
    ) {
        SettingsCardBlock {
            RowLabel(text = stringResource(R.string.provider_list_api_key))
            SectionTextField(
                value = apiKey,
                onValueChange = onApiKeyChange,
                placeholder = keyPlaceholder,
                singleLine = true,
                keyboardOptions = SecretKeyboardOptions,
                visualTransformation = if (showApiKeyPlaintext) VisualTransformation.None else PasswordVisualTransformation(),
                trailingIcon = {
                    IconButton(onClick = { showApiKeyPlaintext = !showApiKeyPlaintext }) {
                        Icon(
                            if (showApiKeyPlaintext) Icons.Default.VisibilityOff else Icons.Default.Visibility,
                            contentDescription = if (showApiKeyPlaintext) "Hide" else "Show",
                        )
                    }
                },
            )
        }
    }
    if (keyGuide != null || keyApplyURL != null) {
        KeyGuideBlock(keyGuide, keyApplyURL)
    }

    // ── Endpoint (skip for OpenRouter — fixed base URL) ─────────────────
    if (providerType != ProviderType.openRouter) {
        val defaultUrl = when (providerType) {
            ProviderType.gemini -> "https://generativelanguage.googleapis.com/v1beta"
            ProviderType.anthropic -> "https://api.anthropic.com"
            ProviderType.openAI -> "https://api.openai.com"
            else -> "https://api.example.com"
        }
        // T-mimo-anthropic-endpoint-android: Anthropic third-party
        // compatible services (e.g. Mimo) frequently host the Anthropic
        // surface under a path suffix like "/anthropic" rather than at
        // the host root. Users routinely paste just the host
        // (https://token-plan-cn.xiaomimimo.com) and hit 404 because
        // /v1/messages then resolves to the wrong route. Surface a hint
        // on the Anthropic endpoint footer so this can be discovered
        // without scraping issue threads. Default Anthropic + other
        // provider types keep their original footer copy.
        val baseUrlFooter = if (providerType == ProviderType.gemini) {
            "Leave empty to use the default Google endpoint. Enter the full base URL including version path."
        } else if (providerType == ProviderType.anthropic) {
            stringResource(R.string.add_provider_endpoint_anthropic_hint)
        } else if (appendV1Suffix) {
            "Leave empty to use the default endpoint. \"/v1\" is appended automatically — enter the base host only."
        } else {
            "The URL is used verbatim. Include the full path up to (but not including) the endpoint."
        }
        SettingsSection(
            header = stringResource(R.string.add_provider_endpoint),
            footer = baseUrlFooter,
        ) {
            SettingsCardBlock {
                RowLabel(text = stringResource(R.string.add_provider_custom_api_base_optional))
                SectionTextField(
                    value = customBaseURL,
                    onValueChange = onCustomBaseURLChange,
                    placeholder = defaultUrl,
                    singleLine = true,
                )
            }
            // Auto Append "/v1" toggle (not for Gemini — Gemini uses full path)
            if (providerType != ProviderType.gemini) {
                SettingsSwitchRow(
                    title = stringResource(R.string.add_provider_auto_append_v1_quoted),
                    checked = appendV1Suffix,
                    onCheckedChange = { appendV1Suffix = it },
                    showDivider = false,
                )
            }
        }
    }

    // ── API Format (OpenAI only) ────────────────────────────────────────
    if (providerType == ProviderType.openAI) {
        SettingsSection(
            header = stringResource(R.string.provider_detail_api_format),
            footer = if (useResponsesAPI) {
                stringResource(R.string.provider_detail_api_format_footer_responses)
            } else {
                stringResource(R.string.provider_detail_api_format_footer_chat)
            },
        ) {
            SettingsCardBlock {
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    SegmentedButton(
                        selected = !useResponsesAPI,
                        onClick = { useResponsesAPI = false },
                        shape = SegmentedButtonDefaults.itemShape(index = 0, count = 2),
                    ) { Text(stringResource(R.string.provider_detail_chat_completions)) }
                    SegmentedButton(
                        selected = useResponsesAPI,
                        onClick = { useResponsesAPI = true },
                        shape = SegmentedButtonDefaults.itemShape(index = 1, count = 2),
                    ) { Text(stringResource(R.string.provider_detail_responses_api)) }
                }
            }
        }
    }

    // ── Save button (outside any section — terminal action) ────────────
    Spacer(Modifier.height(20.dp))
    val saveOnce = rememberSaveOnce()
    MinisButton(
        onClick = {
            if (!saveOnce.claim()) return@MinisButton
            val trimmedBase = customBaseURL.trim()
            val instance = ProviderInstance(
                id = UUID.randomUUID().toString(),
                label = label.ifBlank { providerType.displayName },
                providerType = providerType,
                credentialType = ProviderCredential.apiKey,
                customBaseURL = trimmedBase.ifEmpty { null },
                appendV1Suffix = appendV1Suffix,
                // Only OpenAI-family providers expose the Responses API toggle.
                useResponsesAPI = providerType == ProviderType.openAI && useResponsesAPI,
            )
            providerRepository.addInstance(instance)
            // [T-empty-key-compat-endpoints] Never persist an empty string as
            // the key — usableApiKey() treats absent as the keyless-valid case.
            if (apiKey.isNotBlank()) {
                providerRepository.saveApiKey(instance.id, apiKey.trim())
            }
            // Auto-refresh models (fetches from API or falls back to models.dev).
            // [T-provider-refresh-outlives-screen] (GH#265) On the repository's
            // scope: onSaved() pops this screen on the next line, which cancels
            // rememberCoroutineScope() and used to kill the fetch before it ran.
            providerRepository.triggerAsyncModelReconcile(instance.id)
            onSaved()
        },
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp),
        // [T-empty-key-compat-endpoints] An empty key is a valid input when
        // targeting a third-party OpenAI/Anthropic-compatible endpoint
        // (custom base URL filled in) — ollama / LM Studio / LiteLLM /
        // private relays need no key. Official endpoints and OAuth flows
        // keep requiring a credential. Mirrors iOS AddProviderView.
        // [PAR-261111-03] A hosted vendor's host (OpenCode, DeepSeek, a voice
        // template ...) always needs its key, however the URL is typed.
        enabled = apiKey.isNotBlank() || (
            customBaseURL.isNotBlank() &&
                (providerType == ProviderType.openAI || providerType == ProviderType.anthropic) &&
                !com.openminis.app.data.model.ProviderEndpointTraits.requiresApiKey(customBaseURL)
        ),
    ) {
        Text(stringResource(R.string.provider_list_add_provider))
    }
}

@Composable
private fun ColumnScope.OAuthConfigSection(
    providerType: ProviderType,
    label: String,
    providerRepository: ProviderRepository,
    onSaved: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val pendingInstanceId = remember { UUID.randomUUID().toString() }
    var isAuthenticating by remember { mutableStateOf(false) }
    var isAuthenticated by remember { mutableStateOf(false) }
    var maskedToken by remember { mutableStateOf<String?>(null) }
    var errorMessage by remember { mutableStateOf<String?>(null) }

    // Manual OAuth token entry state
    var manualToken by remember { mutableStateOf("") }
    var customBaseURL by remember { mutableStateOf("") }
    var appendV1Suffix by remember { mutableStateOf(providerType != ProviderType.gemini) }

    val signInLabel = when (providerType) {
        ProviderType.anthropic -> "Sign in with Claude"
        ProviderType.gemini -> "Sign in with Google"
        ProviderType.openAI -> "Sign in with OpenAI"
        ProviderType.openRouter -> "Sign in with OpenRouter"
        ProviderType.xAI -> "Sign in with xAI"
        ProviderType.kimiCode -> "Sign in with Kimi Code"
        ProviderType.githubCopilot -> "Sign in with GitHub"
        ProviderType.openAIResponses -> "Sign in with OpenAI"
        ProviderType.antigravity,
        ProviderType.unsupported -> "Sign in"
    }

    // [T-kimi-oauth] Device-code dialog state: non-null while a Kimi login is
    // waiting for the user to authorize on auth.kimi.com. Set by the login
    // coroutine's onDeviceCode callback and RENDERED below — the iOS lesson
    // was a write-only state nobody displayed ("button does nothing").
    var kimiDeviceAuth by remember {
        mutableStateOf<com.openminis.app.auth.KimiDeviceFlow.DeviceAuthorization?>(null)
    }
    var kimiLoginJob by remember { mutableStateOf<kotlinx.coroutines.Job?>(null) }
    kimiDeviceAuth?.let { auth ->
        KimiDeviceLoginDialog(
            userCode = auth.userCode,
            verificationUrl = auth.openUrl,
            onCancel = {
                kimiLoginJob?.cancel()
                kimiDeviceAuth = null
            },
        )
    }

    // [T-copilot-provider] Same shape, separate state: both dialogs are driven
    // by the login coroutine's onDeviceCode callback, and sharing one variable
    // would make the type ambiguous.
    var copilotDeviceAuth by remember {
        mutableStateOf<com.openminis.app.auth.CopilotDeviceFlow.DeviceAuthorization?>(null)
    }
    // [T-copilot-disclaimer] Gate state for the pre-login notice. Declared
    // before the sign-in section so both the button and the sheet see it.
    var showCopilotDisclaimer by remember { mutableStateOf(false) }

    copilotDeviceAuth?.let { auth ->
        KimiDeviceLoginDialog(
            userCode = auth.userCode,
            verificationUrl = auth.verificationUri,
            onCancel = {
                kimiLoginJob?.cancel()
                copilotDeviceAuth = null
            },
            title = stringResource(R.string.copilot_login_title),
            instructions = stringResource(R.string.copilot_login_instructions),
            // [T-android-copilot-disclaimer-parity] No risk notice here, as on
            // iOS: this screen is reached only THROUGH the consent dialog, which
            // the user has just read and accepted. Restating it a third time on
            // the screen where they are entering a code is noise competing with
            // the instructions that actually matter.
        )
    }

    if (isAuthenticated) {
        // ── Authenticated state — Token + Save ─────────────────────────
        //
        // [T-android-copilot-no-post-signin-reminder] Copilot gets the SAME
        // post-sign-in footer as every other provider.
        //
        // It used to get a separate "unofficial — at your own risk" reminder
        // here. Removed to match iOS, where the equivalent notice was retired
        // with the reasoning that the disclosure now lives entirely in the
        // sign-in consent page: by the time this footer is on screen the user
        // has already read the full notice and pressed accept, so restating a
        // one-line version of it adds nothing they have not just agreed to —
        // and it displaced the genuinely useful line about where the token is
        // stored.
        SettingsSection(
            header = stringResource(R.string.add_provider_authentication),
            footer = stringResource(R.string.add_provider_sign_in_succeeded_the_token_is_stored_in),
        ) {
            SettingsCardBlock {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(
                        Icons.Default.CheckCircle,
                        contentDescription = null,
                        tint = Color(0xFF34C759),
                        modifier = Modifier.size(20.dp),
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.add_provider_authenticated), style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
                }
                if (maskedToken != null) {
                    Spacer(Modifier.height(8.dp))
                    Text(stringResource(R.string.add_provider_token), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text(
                        maskedToken!!,
                        style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
        Spacer(Modifier.height(20.dp))
        val saveOnce = rememberSaveOnce()
        MinisButton(
            onClick = {
                if (!saveOnce.claim()) return@MinisButton
                val instance = ProviderInstance(
                    id = pendingInstanceId,
                    label = label.ifBlank { providerType.displayName },
                    providerType = providerType,
                    credentialType = ProviderCredential.oauth,
                )
                providerRepository.addInstance(instance)
                // Auto-refresh models (fetches from API or falls back to models.dev).
                // [T-provider-refresh-outlives-screen] (GH#265) Not on this
                // screen's scope — onSaved() pops the screen and would cancel it,
                // leaving an OAuth provider on the stale built-in catalog.
                providerRepository.triggerAsyncModelReconcile(instance.id)
                onSaved()
            },
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp),
        ) {
            Text(stringResource(R.string.add_provider_save_provider))
        }
    } else {
        // ── Sign In ────────────────────────────────────────────────────
        SettingsSection(
            header = stringResource(R.string.provider_detail_sign_in),
            footer = stringResource(R.string.add_provider_opens_the_provider_s_web_sign_in_flow_af),
        ) {
            SettingsCardBlock {
                // [T-copilot-disclaimer] The Copilot sign-in is gated: tapping
                // the button opens the disclaimer instead of starting the
                // flow, and ONLY the sheet's accept action calls this. Written
                // as a named lambda so there is exactly one path that can
                // begin Device Flow — an inline onClick would leave the
                // ungated call site one edit away from coming back.
                val beginSignIn: () -> Unit = {
                    isAuthenticating = true
                    errorMessage = null
                    kimiLoginJob = scope.launch {
                            try {
                                when (providerType) {
                                    ProviderType.kimiCode -> {
                                        // [T-kimi-oauth] Device-code flow: the
                                        // onDeviceCode callback flips the dialog
                                        // state as soon as the code is issued;
                                        // login() keeps polling underneath and
                                        // returns once the user authorizes.
                                        val key = com.openminis.app.auth.KimiOAuthManager.login(
                                            context, pendingInstanceId, providerRepository,
                                            onDeviceCode = { auth -> kimiDeviceAuth = auth },
                                        )
                                        kimiDeviceAuth = null
                                        maskedToken = maskOAuthToken(key)
                                    }
                                    ProviderType.githubCopilot -> {
                                        // [T-copilot-provider] Same device-code
                                        // shape as Kimi. login() also performs
                                        // the first session-token exchange, so
                                        // an account without Copilot access
                                        // fails HERE rather than on first send.
                                        val key = com.openminis.app.auth.CopilotOAuthManager.login(
                                            context, pendingInstanceId,
                                            onDeviceCode = { auth -> copilotDeviceAuth = auth },
                                        )
                                        copilotDeviceAuth = null
                                        maskedToken = maskOAuthToken(key)
                                    }
                                    ProviderType.openRouter -> {
                                        val key = OpenRouterOAuthManager.login(context, pendingInstanceId, providerRepository)
                                        maskedToken = maskOAuthToken(key)
                                    }
                                    ProviderType.anthropic -> {
                                        val key = com.openminis.app.auth.ClaudeOAuthManager.login(context, pendingInstanceId, providerRepository)
                                        maskedToken = maskOAuthToken(key)
                                    }
                                    ProviderType.openAI -> {
                                        val key = OpenAIOAuthManager.login(context, pendingInstanceId, providerRepository)
                                        maskedToken = maskOAuthToken(key)
                                    }
                                    ProviderType.xAI -> {
                                        val key = com.openminis.app.auth.XAIOAuthManager.login(context, pendingInstanceId, providerRepository)
                                        maskedToken = maskOAuthToken(key)
                                    }
                                    else -> {
                                        throw Exception("OAuth not yet implemented for ${providerType.displayName}")
                                    }
                                }
                                isAuthenticated = true
                            } catch (e: kotlinx.coroutines.CancellationException) {
                                // [T-kimi-oauth] User dismissed the device-code
                                // dialog — not an error; just reset the button.
                                kimiDeviceAuth = null
                                copilotDeviceAuth = null
                                throw e
                            } catch (e: Exception) {
                                kimiDeviceAuth = null
                                copilotDeviceAuth = null
                                // T-android-codex-oauth-dns: surface a
                                // localized "check network / proxy" hint
                                // when the OAuth manager flags a DNS /
                                // socket-timeout failure. Other failures
                                // (4xx, token format) keep their raw
                                // message so we don't lose diagnostic
                                // signal.
                                // [T-android-oauth-failure-diagnostics] Log the
                                // exception before reducing it to a string. The
                                // fallback below renders a bare "Authentication
                                // failed" whenever `message` is null, which is
                                // exactly the case that tells the user nothing
                                // AND left no trace to diagnose — a Copilot
                                // sign-in that completed the device flow
                                // reported it with nothing in the log.
                                android.util.Log.e(
                                    "AddProviderOAuth",
                                    "OAuth sign-in failed for $providerType: " +
                                        "${e.javaClass.name}: ${e.message}",
                                    e,
                                )
                                errorMessage = if (e is com.openminis.app.auth.OAuthNetworkUnreachableException) {
                                    context.getString(R.string.add_provider_oauth_network_unreachable)
                                } else {
                                    e.message ?: "${e.javaClass.simpleName}: authentication failed"
                                }
                            } finally {
                                isAuthenticating = false
                            }
                    }
                }

                // [T-copilot-disclaimer] Mounted HERE, inside the section that
                // owns `beginSignIn`, so accept calls it directly. An earlier
                // draft hoisted the dialog and passed the action through a
                // nullable state — that made "accept does nothing" a
                // reachable state, which is exactly the bug this gate exists
                // to prevent the inverse of.
                if (showCopilotDisclaimer) {
                    CopilotDisclaimerDialog(
                        onAccept = {
                            // [T-android-copilot-consent-remembered] Record the
                            // acceptance so the notice is shown once rather than
                            // on every sign-in. A warning that appears every
                            // time is one the reader learns to tap past.
                            com.openminis.app.util.CopilotFeatureFlag.recordConsent(context)
                            showCopilotDisclaimer = false
                            beginSignIn()
                        },
                        onCancel = { showCopilotDisclaimer = false },
                    )
                }

                MinisButton(
                    onClick = {
                        // [T-copilot-disclaimer] Copilot: show the disclaimer
                        // and stop. Nothing reaches the network until the user
                        // taps accept. Every other provider is unchanged.
                        if (providerType == ProviderType.githubCopilot &&
                            !com.openminis.app.util.CopilotFeatureFlag.hasAcceptedConsent(context)
                        ) {
                            showCopilotDisclaimer = true
                        } else {
                            beginSignIn()
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = !isAuthenticating,
                ) {
                    if (isAuthenticating) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(18.dp),
                            color = MaterialTheme.colorScheme.onPrimary,
                            strokeWidth = 2.dp,
                        )
                        Spacer(Modifier.width(8.dp))
                        Text(stringResource(R.string.add_provider_signing_in))
                    } else {
                        Text(signInLabel)
                    }
                }
                if (errorMessage != null) {
                    Spacer(Modifier.height(8.dp))
                    Text(
                        errorMessage!!,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
            }
        }

        // ── Or Configure Manually ──────────────────────────────────────
        //
        // [T-android-copilot-oauth-only] Not for Copilot. Both fields in this
        // section are dead ends there: the manual token is saved as an API key
        // that `makeCopilotProvider` never reads (it wires `oauthTokenProvider`
        // to the session-token minter unconditionally), and a custom base URL
        // would break the fixed host the integration depends on — the editor
        // identity headers and the no-/v1 endpoint layout are a contract with
        // api.githubcopilot.com specifically. iOS reports Copilot as
        // `customBaseURLSupported = false` and excludes it from the manual
        // token entry for the same reasons. Showing fields that are stored,
        // displayed as configured, and then ignored is worse than showing none.
        if (providerType != ProviderType.githubCopilot) {
        val defaultUrl = when (providerType) {
            ProviderType.gemini -> "https://generativelanguage.googleapis.com/v1beta"
            ProviderType.anthropic -> "https://api.anthropic.com"
            ProviderType.openAI -> "https://api.openai.com"
            ProviderType.openRouter -> "https://openrouter.ai/api/v1"
            ProviderType.xAI -> "https://api.x.ai/v1"
            // [T-kimi-oauth] /v1 is load-bearing (…/coding/… 404s without it).
            ProviderType.kimiCode -> "https://api.kimi.com/coding/v1"
            // [T-copilot-provider] API root, no /v1 — /chat/completions and
            // /models both hang directly off it.
            ProviderType.githubCopilot -> com.openminis.app.auth.CopilotDeviceFlow.API_BASE
            ProviderType.openAIResponses -> "https://api.openai.com"
            ProviderType.antigravity,
            ProviderType.unsupported -> ""
        }
        SettingsSection(
            header = stringResource(R.string.add_provider_or_configure_manually),
            footer = stringResource(R.string.add_provider_for_third_party_coding_plans_e_g_minimax),
        ) {
            SettingsCardBlock {
                RowLabel(text = stringResource(R.string.add_provider_custom_api_base_optional))
                SectionTextField(
                    value = customBaseURL,
                    onValueChange = { customBaseURL = it },
                    placeholder = defaultUrl,
                    singleLine = true,
                )
                Spacer(Modifier.height(12.dp))
                RowLabel(text = stringResource(R.string.add_provider_bearer_token))
                SectionTextField(
                    value = manualToken,
                    onValueChange = { manualToken = it },
                    singleLine = true,
                    keyboardOptions = SecretKeyboardOptions,
                    visualTransformation = PasswordVisualTransformation(),
                )
            }
            if (providerType != ProviderType.gemini) {
                SettingsSwitchRow(
                    title = stringResource(R.string.add_provider_auto_append_v1_quoted),
                    checked = appendV1Suffix,
                    onCheckedChange = { appendV1Suffix = it },
                    showDivider = false,
                )
            }
        }

        Spacer(Modifier.height(20.dp))
        val saveOnce = rememberSaveOnce()
        MinisButton(
            onClick = {
                if (!saveOnce.claim()) return@MinisButton
                val trimmedBase = customBaseURL.trim()
                val instance = ProviderInstance(
                    id = UUID.randomUUID().toString(),
                    label = label.ifBlank { providerType.displayName },
                    providerType = providerType,
                    credentialType = ProviderCredential.oauth,
                    customBaseURL = trimmedBase.ifEmpty { null },
                    appendV1Suffix = appendV1Suffix,
                )
                providerRepository.addInstance(instance)
                // Store the manual token as API key — ProviderFactory uses loadApiKey() for all credential types
                providerRepository.saveApiKey(instance.id, manualToken.trim())
                // [T-provider-refresh-outlives-screen] (GH#265) Survives onSaved()'s pop.
                providerRepository.triggerAsyncModelReconcile(instance.id)
                onSaved()
            },
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp),
            enabled = manualToken.isNotBlank(),
        ) {
            Text(stringResource(R.string.provider_list_add_provider))
        }
        }  // end: manual configuration, hidden for Copilot
    }
}

private fun maskOAuthToken(token: String): String {
    if (token.length <= 4) return "*".repeat(token.length)
    val edge = minOf(10, token.length / 3)
    return token.take(edge) + "*".repeat(10) + token.takeLast(edge)
}

/**
 * One save per Add Provider screen. A fast double tap reached the button's
 * onClick twice before the screen popped: each made a new UUID and
 * addInstance'd it (two identical providers), and the second onSaved()
 * popped the provider list as well - several taps popped past it into a
 * blank screen (kilolonion, 10-19). The first tap claims the save; later
 * taps do nothing.
 */
internal class SaveOnce {
    private val claimed = java.util.concurrent.atomic.AtomicBoolean(false)
    fun claim(): Boolean = claimed.compareAndSet(false, true)
}

@Composable
private fun rememberSaveOnce(): SaveOnce = remember { SaveOnce() }

/**
 * [PAR-261111-03] Under a voice template's key field: where the key comes from,
 * and a link to the vendor's key page (iOS ProviderTemplate.KeyGuide,
 * 1d8b2801b). The texts are the shared ProviderTemplates.json keyGuide.
 */
@Composable
private fun KeyGuideBlock(guide: String?, url: String?) {
    val context = LocalContext.current
    androidx.compose.foundation.layout.Column(
        modifier = Modifier.padding(start = 32.dp, end = 32.dp, top = 8.dp),
    ) {
        if (guide != null) {
            Text(
                text = guide,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        if (url != null) {
            Text(
                text = stringResource(R.string.voice_key_get_api_key),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier
                    .padding(top = 6.dp)
                    .clickable {
                        runCatching {
                            context.startActivity(
                                android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse(url))
                                    .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK),
                            )
                        }.onFailure { com.openminis.app.logging.AppLogger.warning("AddProvider", "no app opens the key page") }
                    }
                    .padding(vertical = 4.dp),
            )
        }
    }
}

/** [PAR-261111-03] The key guide sentence of a voice template, by template id. */
internal fun voiceKeyGuideRes(templateId: String): Int? = when (templateId) {
    "elevenlabs" -> R.string.voice_key_guide_elevenlabs
    "fishaudio" -> R.string.voice_key_guide_fishaudio
    "deepgram" -> R.string.voice_key_guide_deepgram
    "azure-tts" -> R.string.voice_key_guide_azure_tts
    "minimax" -> R.string.voice_key_guide_minimax
    "alibaba" -> R.string.voice_key_guide_alibaba
    "doubao" -> R.string.voice_key_guide_doubao
    "xunfei" -> R.string.voice_key_guide_xunfei
    "mimo" -> R.string.voice_key_guide_mimo
    "deepseek" -> R.string.voice_key_guide_deepseek
    else -> null
}
