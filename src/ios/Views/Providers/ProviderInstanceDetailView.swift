import SwiftUI

/// Detail view for a single ProviderInstance.
/// Allows editing label, managing credential, viewing/hiding models, and deleting.
struct ProviderInstanceDetailView: View {
    let instanceId: String
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var editingLabel = ""
    @State private var showKimiLogin = false
    /// [T-copilot-provider] Same device-code shape as Kimi's.
    @State private var showCopilotLogin = false
    @State private var keyInputText = ""
    @State private var isFetchingModels = false
    /// [T-thinking-rules-ui-fix] Owned HERE, not inside ThinkingRulesSection: a .sheet on a
    /// Section inside a Form has no stable host and dismissed the whole settings stack.
    @State private var thinkingEditorRequest: ThinkingRuleEditorRequest?
    /// [T-quota-console-links] The vendor usage page opened from the quota section.
    @State private var quotaConsoleURL: URL?
    @State private var fetchError: String?
    /// [T-ios-model-refresh-visible] What the last tap on Refresh did.
    @State private var refreshOutcome: ModelRefreshOutcome?
    @State private var showDeleteConfirm = false
    @State private var showExportShare = false
    @State private var showAddCustomModel = false
    @State private var oauthRefreshTrigger = false
    @State private var editingCustomBaseURL = ""
    @State private var editingCustomUserAgent = ""
    // [T-sse-idle-timeout] Response idle timeout row (OpenAI-compatible only).
    @State private var responseIdleSeconds = ResponseIdleTimeoutSetting.defaultSeconds
    @State private var responseIdleIsCustom = false
    @State private var responseIdleCustomText = ""
    @State private var showManualTokenInput = false
    @State private var manualTokenInputText = ""
    @State private var editingModelEntry: ModelEntry?
    @State private var pendingDeleteModelEntry: ModelEntry?
    /// [T-hidden-models-group] Whether the "Hidden models (N)" group is open.
    @State private var showHiddenModels = false
    @State private var showKeyRevealed = false

    private var instance: ProviderInstance? {
        store.instance(for: instanceId)
    }

    var body: some View {
        Group {
            if let instance = instance {
                instanceContent(instance)
            } else {
                Text("Instance not found")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(instance?.label ?? "Provider")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showExportShare = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .sheet(item: $quotaConsoleURL) { url in
            MinisLinkPreviewView(url: url, browserPool: nil)
        }
        .sheet(item: $thinkingEditorRequest) { req in
            ThinkingRuleEditorView(
                instanceId: instanceId,
                existing: req.rule,
                createsNew: req.isNew,
                onSave: { rule in
                    Task {
                        let existing = await ProviderConfigStore.shared.thinkingRules(for: instanceId)
                        let order = existing.firstIndex(where: { $0.id == rule.id }) ?? existing.count
                        await ProviderConfigStore.shared.saveThinkingRule(rule, instanceId: instanceId, sortOrder: order)
                    }
                }
            )
        }
        .sheet(isPresented: $showAddCustomModel) {
            if let instance = instance {
                AddCustomModelSheet(instanceId: instance.id)
            }
        }
        .sheet(item: $editingModelEntry) { entry in
            ModelEntryDetailSheet(entry: entry)
        }
        .sheet(isPresented: $showCopilotLogin) {
            if let instance = instance {
                // [T-copilot-provider] Device-code sheet, same post-sign-in
                // model reconcile as Kimi — the catalog is empty until the
                // server has been asked, so this refresh is what populates it.
                CopilotDeviceLoginSheet(instanceId: instance.id) { success in
                    oauthRefreshTrigger.toggle()
                    if success, instance.providerType.oauthSupportsModelDiscovery {
                        Task { await store.refreshModels(for: instance) }
                    }
                }
            }
        }
        .sheet(isPresented: $showKimiLogin) {
            if let instance = instance {
                KimiDeviceLoginSheet(instanceId: instance.id) { success in
                    oauthRefreshTrigger.toggle()
                    // [T-provider-oauth-model-discovery] Kimi Code signs in
                    // through a device-code sheet rather than `oauthLogin`, so
                    // it needs the same post-sign-in reconcile — otherwise this
                    // one provider keeps the stale-catalog behaviour GH#265 is
                    // about. Gated on `success`: a cancelled or timed-out
                    // device flow leaves no usable token to fetch with.
                    if success, instance.providerType.oauthSupportsModelDiscovery {
                        Task { await store.refreshModels(for: instance) }
                    }
                }
            }
        }
        .sheet(isPresented: $showManualTokenInput) {
            NavigationStack {
                Form {
                    Section {
                        SecureField("Bearer token", text: $manualTokenInputText)
                            .monospacedInput(manualTokenInputText)
                            // [T-provider-label-keyboard issue #364] Opt this
                            // field OUT of AutoFill's password association, the
                            // same declaration AddProviderView has carried since
                            // 3825397ca. An undeclared SecureField is
                            // `secure=YES, textContentType=nil` — a password field
                            // with no marker — which leaves the strong-password /
                            // keychain heuristic free to run and to claim the
                            // nearest preceding text field as its username.
                            // `.oneTimeCode` is the reliable "credential, but not
                            // a saveable account password" marker: it suppresses
                            // the strong-password flow while SecureField keeps
                            // masking.
                            .textContentType(.oneTimeCode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } footer: {
                        Text("Paste the bearer token. Whitespace and newlines will be stripped automatically.")
                    }
                }
                .navigationTitle("Manual Bearer Token")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            showManualTokenInput = false
                            manualTokenInputText = ""
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let cleaned = manualTokenInputText.components(separatedBy: .whitespacesAndNewlines).joined()
                            ProviderKeychainHelper.saveOAuthString(cleaned, instanceId: instanceId, account: "manual-oauth-token")
                            manualTokenInputText = ""
                            showManualTokenInput = false
                            oauthRefreshTrigger.toggle()
                        }
                        .disabled(manualTokenInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .alert("Delete Provider", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                store.removeInstance(instanceId)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove the provider and all its model entries. API keys will be deleted from the Keychain.")
        }
        .alert(
            AppLocalized("Delete Model"),
            isPresented: Binding(
                get: { pendingDeleteModelEntry != nil },
                set: { if !$0 { pendingDeleteModelEntry = nil } }
            ),
            presenting: pendingDeleteModelEntry
        ) { entry in
            Button("Delete", role: .destructive) {
                store.removeEntry(entry.id)
                pendingDeleteModelEntry = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteModelEntry = nil
            }
        } message: { entry in
            Text("Are you sure you want to delete \"\(entry.model.displayName)\"? This action cannot be undone.")
        }
    }

    @ViewBuilder
    private func instanceContent(_ instance: ProviderInstance) -> some View {
        SettingsList {
            // MARK: Label
            Section("Label") {
                TextField("Label", text: $editingLabel)
                    // [T-provider-label-keyboard] Same reason as the Add flow: this
                    // screen also hosts `.numberPad` fields (Context Window, Max
                    // Output Tokens), and an undeclared keyboardType can inherit
                    // the numeric type from whichever field was focused last.
                    .keyboardType(.default)
                    // [T-provider-label-keyboard issue #364] `.nickname`, not
                    // `.none`. `.textContentType(.none)` compiles to nil — byte
                    // identical to declaring nothing — so it only withholds an
                    // explicit type and leaves the heuristic free to guess. A
                    // POSITIVE non-credential marker tells AutoFill what the field
                    // actually is. Never `.username`: that is precisely the pairing
                    // AutoFill looks for beside a password field.
                    //
                    // This is the belt to the credential field's braces, not a
                    // replacement for it — the earlier attempt proved the
                    // Label-side declaration alone does not break the pairing.
                    .textContentType(.nickname)
                    .textInputAutocapitalization(.words)
                    .settingsFieldLabelHidden()
                    .onAppear { editingLabel = instance.label }
                    .onSubmit { saveLabel(instance) }
                    .onChange(of: editingLabel) { _ in saveLabel(instance) }
            }

            // MARK: Credential
            Section {
                credentialSection(instance)
            } header: {
                Text("Credential")
            } footer: {
                // The Mac's Keychain is not "the iOS Keychain".
                #if os(macOS)
                Text(instance.credentialType == .apiKey
                     ? "API key is stored securely in the Keychain."
                     : "OAuth tokens are stored per-instance in the Keychain.")
                #else
                Text(instance.credentialType == .apiKey
                     ? "API key is stored securely in the iOS Keychain."
                     : "OAuth tokens are stored per-instance in the iOS Keychain.")
                #endif
            }

            // MARK: Custom Base URL
            customBaseURLSection(instance)

            // MARK: Network route — [T-net-ios-phase3] Settings > Network
            #if os(iOS)
            // The Mac's network pages (SETTINGS_PARITY #19-21) are not moved yet.
            ProviderNetworkRouteSection(instanceId: instance.id)
            #endif

            // [T-mimo-shadow-voice] These LLM-config fields are gated by their own
            // providerType/capability checks (supportsCustomUserAgent, API-format
            // = OpenAI, supportsAzureMode, supportsImageEndpointSetting), so they
            // already show only where relevant. The old `!isVoiceOnlyProvider`
            // wrapper is removed: an instance is no longer classified voice-only,
            // and a mixed vendor (MiMo) is a normal OpenAI-compat provider that
            // should expose these settings.

            // MARK: Custom User-Agent (custom-base OpenAI/Anthropic-compat only)
            if instance.supportsCustomUserAgent {
                customUserAgentSection(instance)
            }

            // MARK: Response idle timeout (OpenAI-compatible providers)
            // [T-sse-idle-timeout] Not for Codex sign-in, nor for any other
            // provider type: their streams keep the 120 s default.
            // [FIX-261029-08] The Responses API format reads it too.
            if (instance.providerType == .openAI || instance.providerType == .openAIResponses)
                && !(instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil) {
                responseIdleTimeoutSection(instance)
            }

            // MARK: API Format (OpenAI only)
            if (instance.providerType == .openAI || instance.providerType == .openAIResponses)
                && instance.credentialType == .apiKey {
                Section {
                    Picker("API Format", selection: Binding(
                        get: { instance.providerType == .openAIResponses },
                        set: { useResponses in
                            // Swap between .openAI and .openAIResponses
                            // This requires recreating the instance since providerType is let.
                            // Carry ALL other fields forward — otherwise switching the
                            // format would silently reset imageEndpointMode / customUserAgent
                            // / azureMode to their defaults. [T-ios-azure-openai]
                            let newInstance = ProviderInstance(
                                id: instance.id,
                                label: instance.label,
                                providerType: useResponses ? .openAIResponses : .openAI,
                                credentialType: instance.credentialType,
                                isEnabled: instance.isEnabled,
                                createdAt: instance.createdAt,
                                customBaseURL: instance.customBaseURL,
                                appendV1Suffix: instance.appendV1Suffix,
                                imageEndpointMode: instance.imageEndpointMode,
                                imageEndpointResolved: instance.imageEndpointResolved,
                                customUserAgent: instance.customUserAgent,
                                azureMode: instance.azureMode
                            )
                            store.updateInstance(newInstance)
                        }
                    )) {
                        Text("Chat Completions").tag(false)
                        Text("Responses API").tag(true)
                    }
                } footer: {
                    Text(instance.providerType == .openAIResponses
                        ? "Uses /v1/responses endpoint format."
                        : "Standard /v1/chat/completions format.")
                }
            }

            // MARK: Azure OpenAI [T-ios-azure-openai]
            if instance.supportsAzureMode {
                azureModeSection(instance)
            }

            // MARK: Image Generation Endpoint (OpenAI-compatible providers)
            // Lets the user override the auto-probe choice between
            // /v1/images/generations and /v1/chat/completions for image output.
            if instance.supportsImageEndpointSetting {
                imageEndpointSection(instance)
            }

            // MARK: Manual OAuth Token (for OAuth instances with manual token)
            //
            // [T-copilot-oauth-only] Copilot is excluded for the same reason
            // Antigravity is: `makeCopilotProvider` wires `oauthTokenProvider`
            // to the session-token minter unconditionally and never reads the
            // `manual-oauth-token` account this section writes. A token pasted
            // here was stored, shown as "Configured", and then ignored on every
            // request. The Add Provider screen already excludes it; this is the
            // second entry point, which that fix missed.
            if instance.credentialType == .oauth
                && instance.providerType != .antigravity
                && instance.providerType != .githubCopilot {
                manualOAuthTokenSection(instance)
            }

            // MARK: Status
            Section("Status") {
                Toggle("Enabled", isOn: Binding(
                    get: { instance.isEnabled },
                    set: { newValue in
                        let hasApiKey = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id) != nil
                        let hasOAuth = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil
                            || (instance.providerType == .anthropic && ClaudeOAuthManager.shared.isAuthenticated(instanceId: instance.id))
                        AppLogger(category: "Provider").info("toggleEnabled instanceId=\(instance.id.prefix(8)) type=\(instance.providerType.rawValue) old=\(instance.isEnabled) new=\(newValue) hasApiKey=\(hasApiKey) hasOAuth=\(hasOAuth)")
                        var updated = instance
                        updated.isEnabled = newValue
                        store.updateInstance(updated)
                    }
                ))
            }

            // MARK: Quota
            // [T-provider-quota] The account's upstream balance / quota, between
            // Status and Thinking Rules (design §9.2). Hidden for a disabled
            // instance or one without a credential.
            ProviderQuotaSection(instance: instance, consoleURL: $quotaConsoleURL)

            // MARK: Thinking Rules (Phase 2 §3)
            // Placed directly above Models because a rule's scope is written against
            // model ids — having the model list in view while authoring a pattern is
            // what makes the pattern easy to get right.
            ThinkingRulesSection(
                instanceId: instance.id,
                sampleModelId: store.entries(for: instance.id).first?.baseModel.id,
                editorRequest: $thinkingEditorRequest
            )

            // MARK: Models
            Section {
                modelListSection(instance)
            } header: {
                HStack {
                    Text("Models")
                    Spacer()
                    // [T-mimo-shadow-voice] Refresh always available now — the
                    // fetch never wipes voice seed entries (replaceEntries
                    // preserves them), so even a vendor whose /v1/models omits its
                    // voice models can safely refresh to pull its text models.
                    do {
                        Button {
                            refreshModels(instance)
                        } label: {
                            if isFetchingModels {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                    Text("Refresh")
                                }
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.secondary.opacity(0.15), in: Capsule())
                            }
                        }
                        .disabled(isFetchingModels)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    // [T-ios-model-refresh-visible] The result of the last
                    // Refresh: what was found, or why the list did not change.
                    if let outcome = refreshOutcome {
                        let summary = ModelRefreshSummary(outcome)
                        Label(summary.text, systemImage: summary.systemImage)
                            .font(.caption)
                            .foregroundStyle(summary.isProblem ? .orange : .green)
                            .textSelection(.enabled)
                        if outcome.source == .kept {
                            Text(AppLocalized("You may need to add the model ID manually."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    // Error (red)
                    if let error = fetchError {
                        let lines = error.components(separatedBy: .newlines)
                        let truncated = lines.prefix(4).joined(separator: "\n")
                            + (lines.count > 4 ? "\n…" : "")
                        Text(truncated)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                        Text(AppLocalized("You may need to add the model ID manually."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // MARK: Custom Model
            Section {
                Button("Add Custom Model") {
                    showAddCustomModel = true
                }
            }

            // MARK: Voice Service (shadow)
            if store.hasVoiceModels(for: instance.id) {
                Section {
                    NavigationLink {
                        ShadowVoiceProviderDetailView(instanceId: instance.id)
                    } label: {
                        HStack {
                            Label("Voice Service", systemImage: "waveform")
                            Spacer()
                            if store.isVoiceShadowDisabled(instance.id) {
                                Text("Hidden", comment: "Voice shadow disabled badge")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Manage ASR/TTS models and Voice Services visibility.",
                             comment: "Voice service section footer")
                        // [FEAT-261105-05]
                        if CustomVoiceEntryPolicy.offersCustomVoice(instance.customVoiceVendor) {
                            Text(AppLocalized("Add a custom voice there with Add Custom Voice.",
                                              comment: "Provider detail: Voice Service footer pointing at the Add Custom Voice entry"))
                        }
                    }
                }
            }

            // MARK: Danger Zone
            Section {
                Button("Delete Provider", role: .destructive) {
                    showDeleteConfirm = true
                }
            }
        }
        .sheet(isPresented: $showExportShare) {
            if let json = store.exportInstanceJSON(instanceId) {
                let label = store.instance(for: instanceId).map(\.label) ?? "provider"
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(label).json")
                let _ = try? json.write(to: tempURL, atomically: true, encoding: .utf8)
                ProviderShareSheet(url: tempURL)
                    .presentationDetents([.medium])
            } else {
                Text("Failed to export provider configuration.")
                    .foregroundStyle(.secondary)
                    .presentationDetents([.medium])
            }
        }
    }

    // MARK: - Credential Section

    @ViewBuilder
    private func credentialSection(_ instance: ProviderInstance) -> some View {
        switch instance.credentialType {
        case .apiKey:
            apiKeyCredentialView(instance)
        case .oauth:
            oauthCredentialView(instance)
        }
    }

    @ViewBuilder
    private func apiKeyCredentialView(_ instance: ProviderInstance) -> some View {
        let rawKey = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)

        HStack {
            // [issue #441] Was a plain TextField with its glyphs cleared and a
            // bullet overlay, chosen to avoid the "password keyboard". That kept
            // the normal keyboard, including third-party IMEs, while the user
            // typed a hidden key. `ProviderSecretField` is a real secure field
            // while it is edited with the eye closed and a plain field once the
            // eye is open. It is unfocused-masked by drawn bullets, so the field
            // stays tappable without revealing first
            // ([T-provider-key-field-masked-untappable]), and it is never secure
            // while the Label above is edited (see `ProviderSecretEntryPolicy`).
            ProviderSecretField(placeholder: keyPlaceholder(instance.providerType),
                                text: $keyInputText,
                                revealed: showKeyRevealed)
            .onAppear {
                AppLogger(category: "Provider").info("apiKeyTextField onAppear instanceId=\(instance.id.prefix(8)) rawKeyHit=\(rawKey != nil) rawKeyLen=\(rawKey?.count ?? 0) prevTextLen=\(keyInputText.count)")
                keyInputText = rawKey ?? ""
            }
            .onChange(of: keyInputText) { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    AppLogger(category: "Provider").warning("apiKeyTextField onChange→DELETE instanceId=\(instance.id.prefix(8)) prevRawKeyHit=\(rawKey != nil) prevRawKeyLen=\(rawKey?.count ?? 0) newLen=\(newValue.count)")
                    ProviderKeychainHelper.deleteAPIKey(instanceId: instance.id)
                } else {
                    AppLogger(category: "Provider").info("apiKeyTextField onChange→SAVE instanceId=\(instance.id.prefix(8)) newLen=\(trimmed.count)")
                    ProviderKeychainHelper.saveAPIKey(trimmed, instanceId: instance.id)
                }
            }

            Button {
                showKeyRevealed.toggle()
            } label: {
                Image(systemName: showKeyRevealed ? "eye.slash" : "eye")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .contextMenu {
            if let key = rawKey {
                Button {
                    Pasteboard.string = key
                } label: {
                    Label("Copy API Key", systemImage: "doc.on.doc")
                }
            }
        }
    }

    @ViewBuilder
    private func oauthCredentialView(_ instance: ProviderInstance) -> some View {
        let isAuth = oauthIsAuthenticated(instance)
        // [T-oauth-keep-credentials] Refresh was rejected: the credential is kept
        // (never auto-deleted) but unusable until the user signs in again.
        let needsReauth = isAuth && ProviderKeychainHelper.oauthNeedsReauth(instanceId: instance.id)
        let detail = oauthDetail(instance)
        // Subscribe to auth state changes (Keychain token save/delete)
        let _ = oauthRefreshTrigger
        let _ = store.authRevision

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("OAuth")
                        .font(.body)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if needsReauth {
                        Text(AppLocalized("Sign-in expired. Sign in again to keep using this provider."))
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Spacer()
                if isAuth {
                    Circle()
                        .fill(needsReauth ? Color.red : Color.green)
                        .frame(width: 8, height: 8)
                }
            }

            HStack(spacing: 12) {
                if needsReauth {
                    Button(AppLocalized("Sign In Again")) {
                        oauthStartSignIn(instance)
                    }
                    .font(.caption.weight(.medium))
                }
                if isAuth {
                    if !needsReauth {
                        Button(AppLocalized("Copy Token")) {
                            Task { await oauthCopyToken(instance) }
                        }
                        .font(.caption.weight(.medium))
                    }
                    Button(AppLocalized("Sign Out"), role: .destructive) {
                        oauthLogout(instance)
                        oauthRefreshTrigger.toggle()
                    }
                    .font(.caption.weight(.medium))
                } else {
                    Button(oauthSignInLabel(instance)) {
                        oauthStartSignIn(instance)
                    }
                    .font(.caption.weight(.medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .id(oauthRefreshTrigger)
    }

    private func oauthStartSignIn(_ instance: ProviderInstance) {
        // Kimi uses the RFC 8628 device-code sheet; others run inline.
        if instance.providerType == .kimiCode {
            showKimiLogin = true
        } else if instance.providerType == .githubCopilot {
            showCopilotLogin = true
        } else {
            Task {
                await oauthLogin(instance)
                await MainActor.run {
                    oauthRefreshTrigger.toggle()
                }
            }
        }
    }

    // MARK: - Custom Base URL

    private func customBaseURLPlaceholder(_ instance: ProviderInstance) -> String {
        switch instance.providerType {
        case .anthropic: return "https://api.anthropic.com/v1"
        case .openAI:    return "https://api.openai.com/v1"
        case .gemini:    return "https://generativelanguage.googleapis.com/v1beta"
        case .antigravity: return AppLocalized("Default")
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .openAIResponses: return "https://api.openai.com/v1"
        case .xAI: return "https://api.x.ai/v1"
        case .kimiCode: return "https://api.kimi.com/coding"
        case .githubCopilot: return CopilotConstants.apiBaseURL
        case .unsupported: return "—"
        }
    }

    @ViewBuilder
    private func customBaseURLSection(_ instance: ProviderInstance) -> some View {
        Section {
            SettingsFormField(customBaseURLPlaceholder(instance), text: $editingCustomBaseURL,
                              name: Text("Custom API Base"))
                .monospacedInput(editingCustomBaseURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .onAppear { editingCustomBaseURL = instance.customBaseURL ?? "" }
                .onSubmit { saveCustomBaseURL(instance) }
                .onDisappear { saveCustomBaseURL(instance) }

            // [T-mimo-shadow-voice] /v1 toggle always shown — instances are no
            // longer classified voice-only; this is a normal endpoint setting.
            Toggle("Auto Append \"/v1\"", isOn: Binding(
                get: { instance.appendV1Suffix },
                set: { newValue in
                    var updated = instance
                    updated.appendV1Suffix = newValue
                    store.updateInstance(updated)
                }
            ))
        } header: {
            Text("Custom API Base")
        } footer: {
            Text(instance.appendV1Suffix
                 ? "Leave empty to use the default endpoint. \"/v1\" is appended automatically — enter the base host only."
                 : "The URL is used verbatim. Include the full path up to (but not including) the endpoint, e.g. \"/chat/completions\".")
        }
    }

    // MARK: - Custom User-Agent

    @ViewBuilder
    // [T-ios-azure-openai] Azure OpenAI toggle. Orthogonal to the API Format
    // (Chat / Responses) picker above — Azure changes only the auth header
    // (api-key:) and URL style (the user pastes the full Azure endpoint, incl.
    // ?api-version, into Custom API Base). Off by default.
    private func azureModeSection(_ instance: ProviderInstance) -> some View {
        Section {
            Toggle(AppLocalized("Azure OpenAI"), isOn: Binding(
                get: { instance.azureMode },
                set: { on in
                    var updated = instance
                    updated.azureMode = on
                    store.updateInstance(updated)
                }
            ))
        } footer: {
            Text(AppLocalized("Use Azure OpenAI authentication (api-key header). Paste your full Azure endpoint into Custom API Base above, including the ?api-version=… query. Works with both API formats."))
        }
    }

    private func customUserAgentSection(_ instance: ProviderInstance) -> some View {
        Section {
            SettingsFormField(AppLocalized("Default"), text: $editingCustomUserAgent,
                              name: Text(AppLocalized("Custom User-Agent")))
                .monospacedInput(editingCustomUserAgent)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onAppear { editingCustomUserAgent = instance.customUserAgent ?? "" }
                .onSubmit { saveCustomUserAgent(instance) }
                .onDisappear { saveCustomUserAgent(instance) }
        } header: {
            Text(AppLocalized("Custom User-Agent"))
        } footer: {
            Text(AppLocalized("Override the User-Agent header sent to this endpoint. Leave empty to use the Minis default. Useful for relays that only accept specific clients (e.g. \"claude-cli/1.0\")."))
        }
    }

    // MARK: - Response idle timeout [T-sse-idle-timeout]

    private static func responseIdleLabel(_ seconds: Int) -> String {
        switch seconds {
        case 120: return AppLocalized("2 minutes (default)")
        case 300: return AppLocalized("5 minutes")
        case 600: return AppLocalized("10 minutes")
        case 1800: return AppLocalized("30 minutes")
        case 3600: return AppLocalized("60 minutes")
        default: return AppLocalized("\(seconds) seconds")
        }
    }

    /// Picker tag for "Custom…"; never a stored value.
    private static let responseIdleCustomTag = -1

    private func responseIdleTimeoutSection(_ instance: ProviderInstance) -> some View {
        Section {
            Picker(AppLocalized("Response idle timeout"), selection: Binding(
                get: { responseIdleIsCustom ? Self.responseIdleCustomTag : responseIdleSeconds },
                set: { picked in
                    if picked == Self.responseIdleCustomTag {
                        responseIdleIsCustom = true
                        responseIdleCustomText = String(responseIdleSeconds)
                    } else {
                        responseIdleIsCustom = false
                        responseIdleSeconds = picked
                        ResponseIdleTimeoutSetting.set(picked, forInstanceId: instance.id)
                    }
                })) {
                ForEach(ResponseIdleTimeoutSetting.presets, id: \.self) { seconds in
                    Text(Self.responseIdleLabel(seconds)).tag(seconds)
                }
                Text(AppLocalized("Custom…")).tag(Self.responseIdleCustomTag)
            }
            if responseIdleIsCustom {
                HStack {
                    Text(AppLocalized("Seconds (30–3600)"))
                    Spacer()
                    SettingsFormField("120", text: $responseIdleCustomText,
                                      name: Text(AppLocalized("Seconds (30–3600)")))
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 100)
                        .onSubmit { saveCustomResponseIdle(instance) }
                        .onDisappear { saveCustomResponseIdle(instance) }
                        .onChange(of: responseIdleCustomText) { _ in saveCustomResponseIdle(instance) }
                }
            }
        } header: {
            Text(AppLocalized("Response idle timeout"))
        } footer: {
            Text(AppLocalized("How long to wait for the first response, and between pieces of a response, before treating the connection as stalled and retrying. This is not a limit on total generation time: a reply that keeps arriving never times out. Raise it for a local model that needs minutes to process a long context. With a longer value, a connection that really died also takes that long to be noticed. Saved on this device only."))
        }
        .onAppear {
            let stored = ResponseIdleTimeoutSetting.seconds(forInstanceId: instance.id)
            responseIdleSeconds = stored
            responseIdleIsCustom = !ResponseIdleTimeoutSetting.presets.contains(stored)
            responseIdleCustomText = String(stored)
        }
    }

    /// Out-of-range or non-numeric input is not stored; the last valid value stays.
    private func saveCustomResponseIdle(_ instance: ProviderInstance) {
        guard responseIdleIsCustom,
              let typed = Int(responseIdleCustomText.trimmingCharacters(in: .whitespaces)),
              typed >= ResponseIdleTimeoutSetting.minSeconds, typed <= ResponseIdleTimeoutSetting.maxSeconds else { return }
        responseIdleSeconds = typed
        ResponseIdleTimeoutSetting.set(typed, forInstanceId: instance.id)
    }

    private func saveCustomUserAgent(_ instance: ProviderInstance) {
        let current = instance.customUserAgent ?? ""
        let trimmed = editingCustomUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        var updated = instance
        updated.customUserAgent = trimmed.isEmpty ? nil : trimmed
        store.updateInstance(updated)
    }

    // MARK: - Image Generation Endpoint

    @ViewBuilder
    private func imageEndpointSection(_ instance: ProviderInstance) -> some View {
        Section {
            Picker(selection: Binding(
                get: { instance.imageEndpointMode },
                set: { newMode in
                    var updated = instance
                    updated.imageEndpointMode = newMode
                    // User-forced mode supersedes any cached probe result.
                    if newMode != .auto {
                        updated.imageEndpointResolved = nil
                    }
                    store.updateInstance(updated)
                }
            )) {
                Text("Auto").tag(ImageEndpointMode.auto)
                Text("Images Generations").tag(ImageEndpointMode.imagesGenerations)
                Text("Chat Completions").tag(ImageEndpointMode.chatCompletions)
            } label: {
                Text(AppLocalized("Image Endpoint"))
            }
        } header: {
            Text(AppLocalized("Image Generation"))
        } footer: {
            imageEndpointFooter(instance)
        }
    }

    @ViewBuilder
    private func imageEndpointFooter(_ instance: ProviderInstance) -> some View {
        switch instance.imageEndpointMode {
        case .auto:
            if let resolved = instance.imageEndpointResolved {
                let resolvedLabel = resolved == .imagesGenerations
                    ? "/v1/images/generations"
                    : "/v1/chat/completions"
                Text(AppLocalized("Auto: tries /v1/images/generations first, falls back to /v1/chat/completions. Last successful endpoint: \(resolvedLabel)."))
            } else {
                Text(AppLocalized("Auto: tries /v1/images/generations first, falls back to /v1/chat/completions. Caches the working endpoint after the first call."))
            }
        case .imagesGenerations:
            Text(AppLocalized("Always use /v1/images/generations."))
        case .chatCompletions:
            Text(AppLocalized("Always use /v1/chat/completions (multimodal output)."))
        }
    }

    // MARK: - Manual OAuth Token

    @ViewBuilder
    private func manualOAuthTokenSection(_ instance: ProviderInstance) -> some View {
        let hasManualToken = ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil

        Section {
            if hasManualToken {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Manual Bearer Token")
                            .font(.body)
                        Text("Configured")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                }

                HStack(spacing: 12) {
                    Button("Change Token") {
                        manualTokenInputText = ""
                        showManualTokenInput = true
                    }
                    .font(.caption.weight(.medium))

                    Button("Remove", role: .destructive) {
                        ProviderKeychainHelper.deleteOAuthString(instanceId: instance.id, account: "manual-oauth-token")
                        oauthRefreshTrigger.toggle()
                    }
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Set Manual Bearer Token") {
                    manualTokenInputText = ""
                    showManualTokenInput = true
                }
                .font(.caption.weight(.medium))
            }
        } header: {
            Text("Manual Token")
        } footer: {
            Text("Use a static bearer token instead of the OAuth sign-in flow. Useful with custom proxy endpoints.")
        }
    }

    // MARK: - Model List

    @ViewBuilder
    private func modelListSection(_ instance: ProviderInstance) -> some View {
        let entries = store.entries(for: instance.id)

        if entries.isEmpty {
            VStack(spacing: 8) {
                Text("No models")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    showAddCustomModel = true
                } label: {
                    Label("Add Custom Model", systemImage: "plus.circle")
                        .font(.subheadline)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }

        // [T-hidden-models-group] Hidden models no longer sit in the main list:
        // it shows only what the picker offers, and the hidden ones collect in a
        // collapsed group at the end. The eye button there unhides a model and it
        // moves straight back up; delete works the same in both lists.
        let split = HiddenModelsPartition.split(entries)
        ForEach(split.visible) { entry in
            modelEntryRow(entry, isHidden: false)
        }
        if !split.hidden.isEmpty {
            DisclosureGroup(isExpanded: $showHiddenModels) {
                ForEach(split.hidden) { entry in
                    modelEntryRow(entry, isHidden: true)
                }
            } label: {
                Label(AppLocalized("Hidden models (\(split.hidden.count))"), systemImage: "eye.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func modelEntryRow(_ entry: ModelEntry, isHidden: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(entry.model.displayName)
                        .font(.subheadline)
                        .foregroundStyle(isHidden ? .secondary : .primary)
                    modalityIcons(for: entry.model)
                }
                HStack(spacing: 4) {
                    Text(entry.model.id)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    if entry.isCustom {
                        Text("Custom")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }
            }
            Spacer()
            Button {
                var updated = entry
                updated.isHidden = !entry.isHidden
                store.updateEntry(updated)
            } label: {
                Image(systemName: entry.isHidden ? "eye.slash" : "eye")
                    .font(.caption)
                    .foregroundStyle(entry.isHidden ? .tertiary : .secondary)
            }
            .buttonStyle(.plain)
            .frame(minWidth: 22, minHeight: 22)

            Button {
                pendingDeleteModelEntry = entry
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .frame(minWidth: 22, minHeight: 22)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            editingModelEntry = entry
        }
        .contextMenu {
            Button {
                Pasteboard.string = "entry:\(entry.compositeKey)"
                MinisToast.show(AppLocalized("Copied: \(entry.model.displayName)"))
            } label: {
                Label(AppLocalized("Copy Shortcut Model ID"), systemImage: "link")
            }
        }
    }

    private func modalityIcons(for model: LLMModel) -> some View {
        let modality = model.modalityOverride ?? model.capabilities.supportedModalities
        // [T-ios-model-capability-output-tags] The list only
        // rendered INPUT modalities (image/pdf/audio/video _input) — output
        // modalities were never iterated, so a generator like gpt-image-2
        // (image_output) or an audio_output model showed no capability badge.
        // Render both directions. Output badges use a "generate"-style glyph
        // (arrow.up.* / *.badge.plus) + tint so they read distinctly from the
        // muted input badges. Accessibility labels are localized.
        return HStack(spacing: 3) {
            // Input modalities (muted/secondary).
            if modality.contains(.imageInput) {
                Image(systemName: "photo")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("Image input"))
            }
            if modality.contains(.pdfInput) {
                Image(systemName: "doc")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("PDF input"))
            }
            if modality.contains(.audioInput) {
                Image(systemName: "waveform")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("Audio input"))
            }
            if modality.contains(.videoInput) {
                Image(systemName: "video")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalized("Video input"))
            }
            // Output modalities (tinted, generate-style glyphs).
            if modality.contains(.imageOutput) {
                Image(systemName: "photo.badge.plus")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .accessibilityLabel(AppLocalized("Image output"))
            }
            if modality.contains(.audioOutput) {
                Image(systemName: "speaker.wave.2")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .accessibilityLabel(AppLocalized("Audio output"))
            }
            if modality.contains(.videoOutput) {
                Image(systemName: "video.badge.plus")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .accessibilityLabel(AppLocalized("Video output"))
            }
        }
    }

    // MARK: - Actions

    private func refreshModels(_ instance: ProviderInstance) {
        // Save any pending edits (e.g. custom base URL) before refreshing
        saveCustomBaseURL(instance)
        // Re-read from store so we use the just-saved values
        guard let freshInstance = store.instance(for: instance.id) else { return }
        isFetchingModels = true
        fetchError = nil
        refreshOutcome = nil
        Task {
            defer { isFetchingModels = false }
            // Never throws: a failed refresh comes back as `.kept` with the reason.
            refreshOutcome = await store.refreshModels(for: freshInstance, caller: "refreshModels(detail-view)")
        }
    }


    // MARK: - OAuth Helpers

    private func oauthIsAuthenticated(_ instance: ProviderInstance) -> Bool {
        if ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil {
            return true
        }
        switch instance.providerType {
        case .anthropic: return ClaudeOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .gemini: return GeminiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openAI: return CodexOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .antigravity: return AntigravityOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openRouter: return OpenRouterOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openAIResponses: return false // API key only
        case .xAI: return XAIOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .kimiCode: return KimiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .githubCopilot: return CopilotOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .unsupported: return false // synced from newer build
        }
    }

    private func oauthDetail(_ instance: ProviderInstance) -> String {
        // Manual OAuth token — show masked token
        if ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil {
            return AppLocalized("Authenticated (manual token)")
        }
        switch instance.providerType {
        case .anthropic:
            if ClaudeOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                return ClaudeOAuthManager.shared.maskedToken(instanceId: instance.id) ?? AppLocalized("Authenticated")
            }
            return AppLocalized("Not authenticated")
        case .gemini:
            if GeminiOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    GeminiOAuthManager.shared.userEmail(instanceId: instance.id),
                    GeminiOAuthManager.shared.gcpProjectID(instanceId: instance.id)
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .openAI:
            if CodexOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    CodexOAuthManager.shared.planType(instanceId: instance.id),
                    CodexOAuthManager.shared.accountId(instanceId: instance.id).map { "ID: \(String($0.prefix(8)))..." }
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .antigravity:
            if AntigravityOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    AntigravityOAuthManager.shared.userEmail(instanceId: instance.id),
                    AntigravityOAuthManager.shared.projectID(instanceId: instance.id)
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .openRouter:
            if OpenRouterOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                return OpenRouterOAuthManager.shared.maskedToken(instanceId: instance.id) ?? AppLocalized("Authenticated")
            }
            return AppLocalized("Not authenticated")
        case .openAIResponses:
            return AppLocalized("Not applicable") // API key only
        case .xAI:
            if XAIOAuthManager.shared.isAuthenticated(instanceId: instance.id) {
                let parts = [
                    XAIOAuthManager.shared.email(instanceId: instance.id),
                    XAIOAuthManager.shared.accountId(instanceId: instance.id).map { "ID: \(String($0.prefix(8)))..." }
                ].compactMap { $0 }
                return parts.isEmpty ? AppLocalized("Authenticated") : parts.joined(separator: " · ")
            }
            return AppLocalized("Not authenticated")
        case .kimiCode:
            return KimiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
                ? AppLocalized("Authenticated") : AppLocalized("Not authenticated")
        case .githubCopilot:
            return CopilotOAuthManager.shared.isAuthenticated(instanceId: instance.id)
                ? AppLocalized("Authenticated") : AppLocalized("Not authenticated")
        case .unsupported:
            return AppLocalized("Unsupported in this app version")
        }
    }

    private func oauthSignInLabel(_ instance: ProviderInstance) -> String {
        switch instance.providerType {
        case .anthropic: return AppLocalized("Sign in with Claude")
        case .gemini: return AppLocalized("Sign in with Google")
        case .openAI: return AppLocalized("Sign in with OpenAI")
        case .antigravity: return AppLocalized("Sign in with Google")
        case .openRouter: return AppLocalized("Sign in with OpenRouter")
        case .openAIResponses: return AppLocalized("Sign In")
        case .xAI: return AppLocalized("Sign in with xAI")
        case .kimiCode: return AppLocalized("Sign in with Kimi Code")
        case .githubCopilot: return AppLocalized("Sign in with GitHub")
        case .unsupported: return AppLocalized("Sign In")
        }
    }

    private func oauthLogin(_ instance: ProviderInstance) async {
        do {
            switch instance.providerType {
            case .anthropic: try await ClaudeOAuthManager.shared.login(instanceId: instance.id)
            case .gemini: try await GeminiOAuthManager.shared.login(instanceId: instance.id)
            case .openAI: try await CodexOAuthManager.shared.login(instanceId: instance.id)
            case .antigravity: try await AntigravityOAuthManager.shared.login(instanceId: instance.id)
            case .openRouter: try await OpenRouterOAuthManager.shared.login(instanceId: instance.id)
            case .openAIResponses: break
            case .xAI: try await XAIOAuthManager.shared.login(instanceId: instance.id)
            case .kimiCode: break // device-code flow runs in KimiDeviceLoginSheet
            case .githubCopilot: break // device-code flow runs in CopilotDeviceLoginSheet
            case .unsupported: break
            }
            // [T-provider-oauth-model-discovery] Reconcile models on a
            // SUCCESSFUL sign-in here too, not only when the instance is first
            // added (GH#265).
            //
            // This is the same moment for an existing instance that
            // `addInstance` is for a new one: credentials just became valid, so
            // the model list can be checked against the vendor for the first
            // time — or for the first time since it expired. Re-authenticating
            // is also exactly what a user does when a provider has been sitting
            // unused for a while, which is when its catalog is most likely to
            // have moved on.
            //
            // Only reached when `login` did not throw, so a cancelled or failed
            // sign-in changes nothing. Failure inside the refresh is contained:
            // `refreshModels` logs and returns, leaving the existing entries.
            //
            // [T-issue265-reauth-refresh-detached] Fired, not awaited - the
            // same shape as `addInstance` and the device-code sheets. Awaiting
            // it here held back `oauthStartSignIn`'s `oauthRefreshTrigger`
            // toggle until the whole /models fetch (with its models.dev
            // fallback) finished, so after a successful sign-in the section
            // kept showing "Not authenticated" for seconds, or for the full
            // request timeout on a slow network. An unstructured Task is not
            // tied to this view, so leaving the page does not cancel it; the
            // store publishes the new entries to every observer when it lands.
            if instance.providerType.oauthSupportsModelDiscovery {
                Task { await store.refreshModels(for: instance) }
            }
        } catch {
            await MainActor.run {
                fetchError = error.localizedDescription
            }
        }
    }

    private func oauthLogout(_ instance: ProviderInstance) {
        switch instance.providerType {
        case .anthropic: ClaudeOAuthManager.shared.logout(instanceId: instance.id)
        case .gemini: GeminiOAuthManager.shared.logout(instanceId: instance.id)
        case .openAI: CodexOAuthManager.shared.logout(instanceId: instance.id)
        case .antigravity: AntigravityOAuthManager.shared.logout(instanceId: instance.id)
        case .openRouter: OpenRouterOAuthManager.shared.logout(instanceId: instance.id)
        case .openAIResponses: break // API key only
        case .xAI: XAIOAuthManager.shared.logout(instanceId: instance.id)
        case .kimiCode: KimiOAuthManager.shared.logout(instanceId: instance.id)
        case .githubCopilot: CopilotOAuthManager.shared.logout(instanceId: instance.id)
        case .unsupported: break
        }
    }

    private func oauthCopyToken(_ instance: ProviderInstance) async {
        let token: String?
        switch instance.providerType {
        case .anthropic:
            token = try? await ClaudeOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .gemini:
            token = try? await GeminiOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .openAI:
            token = try? await CodexOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .antigravity:
            token = try? await AntigravityOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .openRouter:
            token = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)
        case .openAIResponses:
            token = nil
        case .xAI:
            token = try? await XAIOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .kimiCode:
            token = try? await KimiOAuthManager.shared.validAccessToken(instanceId: instance.id)
        case .githubCopilot:
            token = try? await CopilotOAuthManager.shared.validSessionToken(instanceId: instance.id)
        case .unsupported:
            token = nil
        }
        guard let token, !token.isEmpty else { return }
        await MainActor.run { Pasteboard.string = token }
    }

    // MARK: - Helpers

    private func keyPlaceholder(_ type: ProviderType) -> String {
        switch type {
        case .anthropic: return "sk-ant-..."
        case .gemini: return "Gemini API Key..."
        case .openAI: return "sk-..."
        case .xAI: return "xai-..."
        case .kimiCode: return "" // OAuth only
        case .githubCopilot: return "" // OAuth only
        case .antigravity: return "API Key..."
        case .openRouter: return "sk-or-..."
        case .openAIResponses: return "sk-..."
        case .unsupported: return ""
        }
    }

    private func saveLabel(_ instance: ProviderInstance) {
        let trimmed = editingLabel.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != instance.label else { return }
        var updated = instance
        updated.label = trimmed
        store.updateInstance(updated)
    }

    private func saveCustomBaseURL(_ instance: ProviderInstance) {
        let current = instance.customBaseURL ?? ""
        let trimmed = editingCustomBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current else { return }
        var updated = instance
        updated.customBaseURL = trimmed.isEmpty ? nil : trimmed
        store.updateInstance(updated)
    }

    private func maskKey(_ key: String) -> String {
        guard key.count > 8 else { return "••••" }
        let prefixLen = min(key.count / 4, 10)
        let suffixLen = min(key.count / 4, 6)
        return String(key.prefix(prefixLen)) + "..." + String(key.suffix(suffixLen))
    }
}

// MARK: - Add Custom Model Sheet

struct AddCustomModelSheet: View {
    let instanceId: String
    /// [FEAT-261105-05] Add Custom Voice: the same form and the same saved
    /// entry, worded for a voice id, with Audio output fixed on and the
    /// unrelated settings hidden. false = Add Custom Model exactly as before.
    var voiceMode: Bool = false
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var modelId = ""
    @State private var displayName = ""
    @State private var imageInput = false
    @State private var audioInput = false
    @State private var videoInput = false
    @State private var pdfInput = false
    @State private var imageOutput = false
    @State private var audioOutput = false
    @State private var contextWindowText = ""
    @State private var supportsThinking = false
    @State private var duplicateError: String?
    /// [FEAT-261105-05] An unsaved copy of the voice being added, for Quick Test.
    @State private var auditionEntry: ModelEntry?

    private var instance: ProviderInstance? { store.instance(for: instanceId) }

    /// [FEAT-261104-04] The speech vendor behind this instance, for the
    /// custom-voice hint. Same base-URL routing as VoiceProviderFactory.
    private var voiceVendor: OpenAICompatibleVoiceVendor? { instance?.customVoiceVendor }

    /// Where a voice vendor's custom voice ID comes from and what to type.
    /// A voice cloned at the vendor is added here as an entry with Audio output.
    /// [FEAT-261105-05] One copy of the text, shared with Add Custom Voice.
    private var customVoiceHint: String? { CustomVoiceEntryPolicy.hint(for: voiceVendor) }

    /// MiniMax voice_id naming rules, as a hint only: the entry is saved anyway.
    private var customVoiceWarning: String? {
        guard voiceVendor == .minimax, audioOutput else { return nil }
        let id = modelId.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, !CustomVoiceProtocols.miniMaxIsModelId(id),
              !CustomVoiceProtocols.miniMaxVoiceIdLooksValid(id) else { return nil }
        return AppLocalized("MiniMax voice IDs are 8–256 letters, digits, - or _, start with a letter and do not end with - or _. Check this ID if reading aloud fails.",
                            comment: "Add Custom Model warning for a MiniMax voice id that breaks the naming rules; saving is still allowed")
    }

    var body: some View {
        if voiceMode { voiceBody } else { modelBody }
    }

    /// [FEAT-261105-05] Add Custom Voice: voice id, display name, the vendor
    /// hint and an optional listen-first Quick Test. Saving goes through the
    /// same `addModel()` with the same entry shape.
    private var voiceBody: some View {
        NavigationStack {
            List {
                Section {
                    TextField(CustomVoiceEntryPolicy.placeholder(for: voiceVendor)
                                ?? AppLocalized("Voice ID", comment: "Add Custom Voice: voice id field"),
                              text: $modelId)
                        .monospacedInput(modelId, style: .subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: modelId) { _ in duplicateError = nil }

                    TextField("Display name (optional)", text: $displayName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text(AppLocalized("Voice ID", comment: "Add Custom Voice: voice id field"))
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let duplicateError {
                            Text(duplicateError)
                                .foregroundColor(.red)
                        } else {
                            Text(AppLocalized("Leave display name empty to use the voice ID.",
                                              comment: "Add Custom Voice: display name field footer"))
                        }
                        if let customVoiceHint {
                            Text(customVoiceHint)
                        }
                        if let customVoiceWarning {
                            Text(customVoiceWarning)
                                .foregroundColor(.orange)
                        }
                    }
                }

                Section {
                    Button {
                        auditionEntry = makeAuditionEntry()
                    } label: {
                        Label(AppLocalized("Test Voice", comment: "Add Custom Voice: synthesize a sample with this voice before saving"),
                              systemImage: "play.circle")
                    }
                    .disabled(modelId.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text(AppLocalized("Reads a short sample with this voice. The voice is saved even if the test fails.",
                                      comment: "Add Custom Voice: footer of the Test Voice button"))
                }
            }
            .navigationTitle(AppLocalized("Add Custom Voice", comment: "Title of the form that adds a custom voice id"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add") { addModel() }
                        .font(.body.weight(.semibold))
                        .disabled(modelId.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { applyVoiceFlags() }
            .sheet(item: $auditionEntry) { entry in
                ModelQuickTestSheet(entry: entry)
                    .id(entry.id)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    /// Audio output on, everything else as a fresh form leaves it (off / empty).
    private func applyVoiceFlags() {
        let f = CustomVoiceEntryPolicy.voiceFlags
        imageInput = f.imageInput
        pdfInput = f.pdfInput
        audioInput = f.audioInput
        videoInput = f.videoInput
        imageOutput = f.imageOutput
        audioOutput = f.audioOutput
    }

    /// A speech-only copy of the voice, never saved: Quick Test picks its test
    /// from the modality, so this runs exactly one speech synthesis through the
    /// vendor's normal path (its own error text on failure).
    private func makeAuditionEntry() -> ModelEntry? {
        guard let instance else { return nil }
        let trimmedId = modelId.trimmingCharacters(in: .whitespaces)
        guard !trimmedId.isEmpty else { return nil }
        let name = displayName.trimmingCharacters(in: .whitespaces).isEmpty ? trimmedId : displayName
        let model = LLMModel(id: trimmedId, displayName: name, provider: instance.label,
                             modalityOverride: [.audioOutput])
        return ModelEntry(providerInstanceId: instance.id, model: model, isCustom: true)
    }

    private var modelBody: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Model ID (e.g. claude-3-opus-latest)", text: $modelId)
                        .monospacedInput(modelId, style: .subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: modelId) { _ in duplicateError = nil }

                    TextField("Display name (optional)", text: $displayName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Model")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let duplicateError {
                            Text(duplicateError)
                                .foregroundColor(.red)
                        } else {
                            Text("Leave display name empty to use the model ID.")
                        }
                        if let customVoiceHint {
                            Text(customVoiceHint)
                        }
                        if let customVoiceWarning {
                            Text(customVoiceWarning)
                                .foregroundColor(.orange)
                        }
                    }
                }

                Section {
                    HStack {
                        Text(AppLocalized("Context Window"))
                        Spacer()
                        TextField("128000", text: $contextWindowText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 120)
                    }
                    Toggle(AppLocalized("Thinking"), isOn: $supportsThinking)
                } header: {
                    Text(AppLocalized("Capabilities"))
                } footer: {
                    Text(AppLocalized("Context window size in tokens. Leave empty for default."))
                }

                Section {
                    Toggle("Image input", isOn: $imageInput)
                    Toggle("PDF input", isOn: $pdfInput)
                    Toggle("Audio input", isOn: $audioInput)
                    Toggle("Video input", isOn: $videoInput)
                } header: {
                    Text("Input Modality")
                } footer: {
                    Text("Text input is always supported. Disable modalities the model doesn't actually support to prevent sending unsupported attachments.")
                }

                Section {
                    Toggle("Image output", isOn: $imageOutput)
                    Toggle("Audio output", isOn: $audioOutput)
                } header: {
                    Text("Output Modality")
                } footer: {
                    Text("Enable for models that generate images (e.g. gpt-image-1, dall-e-3, flux) or audio (e.g. TTS models). Text output is always enabled.")
                }
            }
            .navigationTitle("Add Custom Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add") { addModel() }
                        .font(.body.weight(.semibold))
                        .disabled(modelId.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { initializeModalityFromProvider() }
        }
    }

    private func initializeModalityFromProvider() {
        guard let instance else { return }
        let defaultModality = instance.providerType.defaultModality
        imageInput = defaultModality.contains(.imageInput)
        pdfInput = false  // Default off for custom models — most don't support PDF
        audioInput = defaultModality.contains(.audioInput)
        videoInput = defaultModality.contains(.videoInput)
        imageOutput = defaultModality.contains(.imageOutput)
        audioOutput = defaultModality.contains(.audioOutput)
    }

    private func addModel() {
        guard let instance else { return }
        let trimmedId = modelId.trimmingCharacters(in: .whitespaces)
        guard !trimmedId.isEmpty else { return }
        // [T-custom-model-name-trailing-space] The DISPLAY NAME keeps the user's
        // spacing verbatim; only a whitespace-ONLY entry collapses to empty (which
        // then falls back to the id downstream, as before).
        //
        // The model ID above is still trimmed, deliberately: it goes on the wire as
        // the `model` field, where a stray space is a request failure rather than a
        // styling choice. The display name is pure presentation, so trimming it was
        // overreach — a user naming a model "GPT-5 " (padding it to align with a
        // neighbour, or to mark a variant) had the space silently eaten on save and
        // could never reproduce what they typed.
        let rawName = displayName
        let name = rawName.trimmingCharacters(in: .whitespaces).isEmpty ? "" : rawName

        var modality: ModelModality = [.textInput, .textOutput]
        if imageInput { modality.insert(.imageInput) }
        if pdfInput { modality.insert(.pdfInput) }
        if audioInput { modality.insert(.audioInput) }
        if videoInput { modality.insert(.videoInput) }
        if imageOutput { modality.insert(.imageOutput) }
        if audioOutput { modality.insert(.audioOutput) }

        let parsedContextWindow = Int(contextWindowText.trimmingCharacters(in: .whitespaces))

        // Store the INSTANCE's label, not the protocol type's name: a provider
        // the user labelled "Zhipu AI" but configured over the OpenAI-compatible
        // protocol would otherwise record (and, before the detail row started
        // resolving this live, display) "OpenAI".
        let instanceLabel = instance.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = LLMModel(
            id: trimmedId,
            displayName: name.isEmpty ? trimmedId : name,
            provider: instanceLabel.isEmpty ? instance.providerType.displayName : instanceLabel,
            modalityOverride: modality,
            contextWindow: parsedContextWindow,
            supportsReasoning: supportsThinking
        )
        let entry = ModelEntry(providerInstanceId: instance.id, model: model, isCustom: true)
        if store.addEntry(entry) {
            dismiss()
        } else {
            duplicateError = AppLocalized("Model ID \"\(trimmedId)\" already exists.")
        }
    }
}

extension ProviderInstance {
    /// [FEAT-261105-05] The speech vendor that serves this instance's voices,
    /// or nil (see CustomVoiceEntryPolicy.vendor).
    var customVoiceVendor: OpenAICompatibleVoiceVendor? {
        CustomVoiceEntryPolicy.vendor(
            isOpenAIFamily: providerType == .openAI || providerType == .openAIResponses,
            isAnthropic: providerType == .anthropic,
            normalizedBase: (effectiveCustomBaseURL ?? "").lowercased())
    }
}

// MARK: - Model Entry Detail Sheet

struct ModelEntryDetailSheet: View {
    let entry: ModelEntry
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.dismiss) private var dismiss

    /// Human-readable owner of this model, resolved from the entry's OWNING
    /// INSTANCE rather than from `entry.model.provider`.
    ///
    /// `LLMModel.provider` is a free-form denormalized string with no single
    /// writer, so what it holds depends on which code path created the model:
    ///   - built-in catalogues write a vendor name ("OpenAI", "Anthropic");
    ///   - the in-app "Add Custom Model" form writes the PROTOCOL type's
    ///     display name, so a provider the user labelled "Zhipu AI" showed
    ///     "OpenAI" — right shape, wrong provider;
    ///   - `models.add` (config / RPC surface) writes the instance UUID, which
    ///     is what surfaced as the reported "A6FC13AE-…" in this row.
    /// Reading it back for display therefore renders whatever that writer
    /// happened to store.
    ///
    /// `entry.providerInstanceId` is the authoritative link (it is half of
    /// `compositeKey`, the cross-device identity), so resolve the live
    /// instance and use its user-facing label. Falls back to the stored
    /// string only when the instance is genuinely gone — better a stale
    /// vendor name than a blank row.
    private var providerDisplayName: String {
        if let instance = store.config.instances.first(where: { $0.id == entry.providerInstanceId }) {
            let label = instance.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return label.isEmpty ? instance.providerType.displayName : label
        }
        return entry.model.provider
    }

    @State private var displayName: String = ""
    @State private var modelId: String = ""
    @State private var isHidden: Bool = false
    @State private var imageInput: Bool = false
    @State private var pdfInput: Bool = false
    @State private var audioInput: Bool = false
    @State private var videoInput: Bool = false
    @State private var imageOutput: Bool = false
    @State private var audioOutput: Bool = false
    @State private var contextWindowText: String = ""
    @State private var supportsThinking: Bool = false
    @State private var maxTokensText: String = ""
    /// [T-ios-model-quick-test] Presents the modality-matched Quick Test sheet.
    @State private var showQuickTest: Bool = false
    @State private var showForceThinkingAlert: Bool = false
    @State private var showResetAlert: Bool = false

    var body: some View {
        NavigationStack {
            List {
                Section("Identity") {
                    HStack {
                        Text("Model ID")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if entry.isCustom {
                            // axis: .vertical lets long IDs wrap so the cursor
                            // stays visible while editing. Single-line +
                            // trailing alignment lost the cursor past the row
                            // edge with no horizontal autoscroll.
                            TextField("model-id", text: $modelId, axis: .vertical)
                                .font(.system(.body, design: .monospaced))
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            Text(entry.model.id)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    HStack {
                        Text("Display Name")
                            .foregroundStyle(.secondary)
                        Spacer()
                        TextField("Display name", text: $displayName)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    HStack {
                        Text("Provider")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(providerDisplayName)
                            .foregroundStyle(.secondary)
                    }

                    if entry.isCustom {
                        HStack {
                            Text("Type")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Custom")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if entry.isCustom {
                    Section {
                        HStack {
                            Text(AppLocalized("Context Window"))
                            Spacer()
                            TextField("128000", text: $contextWindowText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 120)
                        }
                        maxTokensField()
                        Toggle(AppLocalized("Thinking"), isOn: $supportsThinking)
                    } header: {
                        Text(AppLocalized("Capabilities"))
                    } footer: {
                        Text(AppLocalized("Context window and max output tokens in tokens. Leave empty for default."))
                    }
                } else {
                    Section {
                        HStack {
                            Text(AppLocalized("Context Window"))
                            Spacer()
                            TextField(
                                "\(entry.baseModel.contextWindowTokens)",
                                text: $contextWindowText
                            )
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 120)
                        }

                        maxTokensField()

                        HStack {
                            Text(AppLocalized("Thinking"))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if supportsThinking {
                                Label(AppLocalized("Supported"), systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .labelStyle(.titleAndIcon)
                            } else if entry.baseModel.supportsReasoning == false {
                                Text(AppLocalized("Not Supported"))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(AppLocalized("Unknown"))
                                    .foregroundStyle(.tertiary)
                                Button(AppLocalized("Force Enable")) {
                                    showForceThinkingAlert = true
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    } header: {
                        Text(AppLocalized("Capabilities"))
                    } footer: {
                        Text(AppLocalized("Leave Context Window empty to use auto-detected value. Leave Max Output Tokens empty to follow the provider default."))
                    }
                }

                Section {
                    Toggle("Hidden", isOn: $isHidden)
                } footer: {
                    Text("Hidden models won't appear in the model picker.")
                }

                Section {
                    Toggle("Image input", isOn: $imageInput)
                    Toggle("PDF input", isOn: $pdfInput)
                    Toggle("Audio input", isOn: $audioInput)
                    Toggle("Video input", isOn: $videoInput)
                } header: {
                    Text("Input Modality")
                } footer: {
                    Text("Text input is always enabled. Configure which additional input modalities this model supports.")
                }

                Section {
                    Toggle("Image output", isOn: $imageOutput)
                    Toggle("Audio output", isOn: $audioOutput)
                } header: {
                    Text("Output Modality")
                } footer: {
                    Text("Enable for models that generate images (e.g. gpt-image-1, dall-e-3, flux) or audio (e.g. TTS models). Text output is always enabled.")
                }

                if !entry.isCustom && !entry.overrides.isEmpty {
                    Section {
                        Button(role: .destructive) {
                            showResetAlert = true
                        } label: {
                            HStack {
                                Image(systemName: "arrow.counterclockwise")
                                Text(AppLocalized("Reset to Default"))
                            }
                        }
                    } footer: {
                        Text(AppLocalized("Clear your customizations and restore the values reported by the provider."))
                    }
                }

                // [T-ios-model-quick-test] Quick Test button at the bottom —
                // standard tinted Section-row style (matches Add Custom Model /
                // Delete Provider), fires a modality-matched smoke test.
                Section {
                    Button {
                        AppLogger(category: "QuickTest").info("[QuickTest] button tapped model=\(entry.model.id)")
                        showQuickTest = true
                    } label: {
                        Label(AppLocalized("Quick Test"), systemImage: "bolt.badge.checkmark")
                    }
                    .buttonStyle(.borderless)
                } footer: {
                    Text(AppLocalized("Run a quick test matching this model's main capability."))
                }
            }
            .navigationTitle("Model Details")
            .navigationBarTitleDisplayMode(.inline)
            // [T-ipad-sheet-keyboard-crash] `.immediately`, NOT `.interactively`.
            // Field crash, iPadOS 27.0 (iPad13,4, 1.15 build 5): editing Context
            // Window, then dragging this sheet down, aborted in UIKit with an
            // NSGenericException from +[NSLayoutConstraint _addOrRemoveConstraints:
            // activate:] under -[UIInputWindowControllerHostingItem
            // updateViewConstraints], reached from -[UIKeyboardImpl
            // presentationControllerShouldDismiss:] → showKeyboardWithoutSuppression
            // Policy → -[UIKeyboard setMinimized:] → maximize. No app frames.
            //
            // Interactive keyboard dismissal is what MINIMIZES the keyboard: in a
            // sheet, the same pull that drags the keyboard down at the top of the
            // form also drives the sheet's own drag-to-dismiss. The sheet's
            // shouldDismiss hook then re-shows (maximizes) the keyboard while the
            // sheet's hierarchy is mid-transition, and re-installing the input
            // views activates constraints across hierarchies. `.immediately`
            // hides the keyboard outright on the first scroll, so it is never
            // left minimized for that path to resurrect.
            .scrollDismissesKeyboard(.immediately)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        Self.endEditing()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        Self.endEditing()
                        save()
                    }
                        .font(.body.weight(.semibold))
                }
            }
            .onAppear { loadFromEntry() }
            .sheet(isPresented: $showQuickTest) {
                // [T-quicktest-stale-session] Fresh identity per model — this
                // detail view's entry is fixed, but keep the same pattern as
                // the list-driven sites so a reused sheet identity can never
                // pin a stale TestSession.
                ModelQuickTestSheet(entry: entry)
                    .id(entry.id)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .alert(
                AppLocalized("Force Enable Thinking"),
                isPresented: $showForceThinkingAlert
            ) {
                Button(AppLocalized("Enable"), role: .destructive) {
                    supportsThinking = true
                }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalized("The provider has not declared whether this model supports thinking. Force-enabling may cause errors — you can disable it or retry if needed."))
            }
            .alert(
                AppLocalized("Reset Model Settings"),
                isPresented: $showResetAlert
            ) {
                Button(AppLocalized("Reset"), role: .destructive) {
                    resetToDefault()
                }
                Button(AppLocalized("Cancel"), role: .cancel) {}
            } message: {
                Text(AppLocalized("This will clear all customizations (including force-enabled thinking) and restore the provider's default values."))
            }
        }
    }

    /// [T-ipad-sheet-keyboard-crash] Put the keyboard away BEFORE the sheet
    /// starts dismissing, so no keyboard state is left to be re-shown into a
    /// hierarchy that is being torn down.
    private static func endEditing() {
        #if os(macOS)
        NSApp.keyWindow?.makeFirstResponder(nil)
        #else
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
        #endif
    }

    /// Format token count into a human-readable string (e.g. "200K tokens", "1M tokens").
    private static func formatContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 && tokens % 1_000_000 == 0 {
            return "\(tokens / 1_000_000)M tokens"
        } else if tokens >= 1_000_000 {
            let value = Double(tokens) / 1_000_000.0
            return String(format: "%.1fM tokens", value)
        } else if tokens >= 1_000 {
            return "\(tokens / 1_000)K tokens"
        }
        return "\(tokens) tokens"
    }

    /// Placeholder text for the Max Output Tokens field — shows the API-reported value
    /// if one exists so users know what they'd get by leaving the field empty.
    private var maxTokensPlaceholder: String {
        if let apiMax = entry.baseModel.maxOutputTokens {
            return "\(apiMax)"
        }
        return AppLocalized("Default")
    }

    /// True when the user has typed a value that exceeds the API-reported maximum.
    /// UI-only check: the data layer accepts any value. Only meaningful for non-custom
    /// entries where `baseModel.maxOutputTokens` reflects real API truth.
    private var maxTokensExceedsApiLimit: Bool {
        guard !entry.isCustom,
              let apiMax = entry.baseModel.maxOutputTokens,
              let typed = Int(maxTokensText.trimmingCharacters(in: .whitespaces)) else {
            return false
        }
        return typed > apiMax
    }

    @ViewBuilder
    private func maxTokensField() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(AppLocalized("Max Output Tokens"))
                Spacer()
                TextField(maxTokensPlaceholder, text: $maxTokensText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 120)
            }
            if maxTokensExceedsApiLimit, let apiMax = entry.baseModel.maxOutputTokens {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(String(
                        localized: "Above the provider's reported limit of \(apiMax) — the API may reject requests."
                    ))
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }
        }
    }

    private func loadFromEntry() {
        // Show the effective (user-visible) name — this is `baseModel.displayName` overlaid
        // with any existing displayName override.
        displayName = entry.model.displayName
        modelId = entry.baseModel.id
        isHidden = entry.isHidden
        // Use `entry.model` (overrides overlaid on baseModel) so the sheet shows the user's
        // last-saved values for every editable field — modality, contextWindow, supportsReasoning.
        // Reading straight from baseModel hid prior overrides and made the sheet appear to
        // "revert" right after save.
        let effective = entry.model
        let base = entry.baseModel
        let modality = effective.modalityOverride
            ?? base.capabilities.supportedModalities
        imageInput = modality.contains(.imageInput)
        pdfInput = modality.contains(.pdfInput)
        audioInput = modality.contains(.audioInput)
        videoInput = modality.contains(.videoInput)
        imageOutput = modality.contains(.imageOutput)
        audioOutput = modality.contains(.audioOutput)
        if let ctx = effective.contextWindow {
            contextWindowText = "\(ctx)"
        }
        supportsThinking = effective.supportsReasoning ?? false
        // Max tokens text is populated only from the user override — leaving empty
        // means "follow the API/provider default" (shown as placeholder).
        if let mt = entry.overrides.maxOutputTokens {
            maxTokensText = "\(mt)"
        } else {
            maxTokensText = ""
        }
    }

    private func resetToDefault() {
        var cleared = entry
        cleared.overrides = ModelOverrides()
        store.updateEntry(cleared)

        let base = entry.baseModel
        displayName = base.displayName
        supportsThinking = base.supportsReasoning ?? false
        maxTokensText = ""
        if let ctx = base.contextWindow {
            contextWindowText = "\(ctx)"
        } else {
            contextWindowText = ""
        }
        let modality = base.modalityOverride
            ?? base.capabilities.supportedModalities
        imageInput = modality.contains(.imageInput)
        pdfInput = modality.contains(.pdfInput)
        audioInput = modality.contains(.audioInput)
        videoInput = modality.contains(.videoInput)
        imageOutput = modality.contains(.imageOutput)
        audioOutput = modality.contains(.audioOutput)
    }

    private func save() {
        // [T-custom-model-name-trailing-space] Keep the user's spacing verbatim in
        // the display NAME (see addModel for the full reasoning). Only a
        // whitespace-only entry counts as empty, which still falls back to the base
        // model's name at `effectiveTypedName` below. The model ID stays trimmed —
        // it is wire data, not presentation.
        let trimmedName = displayName.trimmingCharacters(in: .whitespaces).isEmpty
            ? "" : displayName
        let trimmedId = modelId.trimmingCharacters(in: .whitespaces)
        let trimmedMaxTokens = maxTokensText.trimmingCharacters(in: .whitespaces)
        let parsedMaxTokens: Int? = trimmedMaxTokens.isEmpty ? nil : Int(trimmedMaxTokens)

        var modality: ModelModality = [.textInput, .textOutput]
        if imageInput { modality.insert(.imageInput) }
        if pdfInput { modality.insert(.pdfInput) }
        if audioInput { modality.insert(.audioInput) }
        if videoInput { modality.insert(.videoInput) }
        if imageOutput { modality.insert(.imageOutput) }
        if audioOutput { modality.insert(.audioOutput) }

        // Every user-edited field flows through `overrides`. baseModel is left as API truth
        // (or, for custom entries, as the user-authored skeleton) and is never updated here.
        // Reason: replaceEntries() runs `withInferredModality()` → models.dev `applyDevData`
        // on EVERY refresh, including the custom-entry path, and that pass overwrites
        // baseModel's contextWindow / maxOutputTokens / supportsReasoning / modality from
        // models.dev whenever the model ID is recognized. Anything written into baseModel
        // by save() therefore survived only until the next refresh hit a known ID. Routing
        // through `overrides` (which replaceEntries preserves verbatim) is the only durable
        // place to put user intent.
        let finalId = entry.isCustom && !trimmedId.isEmpty ? trimmedId : entry.baseModel.id
        let trimmedContextWindow = contextWindowText.trimmingCharacters(in: .whitespaces)
        let typedContextWindow: Int? = trimmedContextWindow.isEmpty ? nil : Int(trimmedContextWindow)

        let updatedBaseModel = LLMModel(
            id: finalId,
            displayName: entry.baseModel.displayName,
            provider: entry.baseModel.provider,
            modalityOverride: entry.baseModel.modalityOverride,
            contextWindow: entry.baseModel.contextWindow,
            maxOutputTokens: entry.baseModel.maxOutputTokens,
            supportsReasoning: entry.baseModel.supportsReasoning,
            interleavedReasoningField: entry.baseModel.interleavedReasoningField
        )

        // Build overrides.
        //
        // [T-model-override-silent-drop] Record a field when the USER FILLED IT IN,
        // not when it happens to differ from today's API value.
        //
        // The old rule compared the typed value against `entry.baseModel`, while the
        // sheet LOADS from `entry.model` (= overrides overlaid on baseModel). That
        // asymmetry silently discards intent: a user who types a number equal to the
        // current auto-detected value writes no override at all, so the next refresh
        // that moves the vendor value simply shows the new one through. Reproduced on
        // device: typing 1000000 into a field whose auto value was already 1000000 and
        // pressing Save left `overrides.contextWindow` null.
        //
        // "Equal to the current auto value" and "has no opinion" are not the same
        // thing. The UI already states the real rule — "leave empty to use the
        // auto-detected value" — so EMPTY is the way back to auto, and a filled field
        // is a choice that must persist. baseModel stays API truth either way (see the
        // comment above): overrides is the only place a refresh preserves verbatim.
        var newOverrides = ModelOverrides()

        let effectiveTypedName = trimmedName.isEmpty ? updatedBaseModel.displayName : trimmedName
        if effectiveTypedName != updatedBaseModel.displayName {
            newOverrides.displayName = effectiveTypedName
        }

        newOverrides.maxOutputTokens = parsedMaxTokens

        // All three fields below are loaded from `effective` (see loadFromEntry) and so
        // must be recorded against what the sheet SHOWED, never against baseModel.
        //
        // Toggles have no empty state, so "the user filled it in" is not expressible for
        // them; what IS expressible is "this still differs from the API's own value".
        // Compare against the value the sheet displayed — i.e. keep an existing override
        // alive when the vendor later catches up to it, instead of silently dropping it.
        // Worked example of the old behaviour: base=false + override=true, a refresh sets
        // base=true, the user re-saves unchanged, `true == true` clears the override, and
        // a later vendor flip back to false loses the user's choice entirely.
        let baselineModality = entry.model.modalityOverride
            ?? entry.baseModel.capabilities.supportedModalities
        if modality != baselineModality || entry.overrides.modalityOverride != nil {
            newOverrides.modalityOverride = modality
        }

        // Filled → record it, even when equal to the current auto value. Empty → nil,
        // which is the documented way back to auto-detection.
        newOverrides.contextWindow = typedContextWindow

        let baselineThinking = entry.model.supportsReasoning ?? false
        if supportsThinking != baselineThinking || entry.overrides.supportsReasoning != nil {
            newOverrides.supportsReasoning = supportsThinking
        }

        let updatedEntry = ModelEntry(
            uuid: entry.uuid,
            providerInstanceId: entry.providerInstanceId,
            model: updatedBaseModel,
            overrides: newOverrides,
            isCustom: entry.isCustom,
            isHidden: isHidden,
            userModifiedAt: newOverrides.isEmpty && !isHidden ? nil : Date()
        )
        store.updateEntry(updatedEntry)
        dismiss()
    }
}

// MARK: - Share Sheet

// The Mac's share sheet: src/macos/Settings/Pages/ProviderPageShims.swift.
#if os(iOS)
private struct ProviderShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
#endif


// MARK: - [T-ios-model-refresh-visible] Refresh result line

/// The line under the Models header after a tap on Refresh: what was found,
/// or why the list did not change. Same three cases as Android's Refresh row.
struct ModelRefreshSummary {
    let text: String
    /// True when the provider's own list was not used.
    let isProblem: Bool
    var systemImage: String { isProblem ? "exclamationmark.triangle" : "checkmark.circle" }

    init(_ outcome: ModelRefreshOutcome) {
        let why = outcome.vendorError ?? "-"
        switch outcome.source {
        case .vendor:
            var line = String(format: AppLocalized("Found %lld models (%lld new, %lld removed)"),
                              outcome.diff.total, outcome.diff.added, outcome.diff.removed)
            // [FIX-261103-02] An answer that does not cover the whole list
            // removes nothing; say so, or the models left over look like a bug.
            if outcome.listIncomplete {
                line += " " + AppLocalized("The provider's list is incomplete, so nothing was removed.")
            }
            text = line
            isProblem = false
        case .kept:
            text = String(format: AppLocalized("Couldn't refresh: %@. The current list was kept."), why)
            isProblem = true
        case .modelsDev:
            text = String(format: AppLocalized("The provider's list was unavailable (%@). Used the public model catalog instead: %lld models."),
                          why, outcome.diff.total)
            isProblem = true
        case .builtIn:
            text = String(format: AppLocalized("The provider's list was unavailable (%@). Used the built-in model list instead: %lld models."),
                          why, outcome.diff.total)
            isProblem = true
        }
    }
}

// BEGIN HiddenModelsPartition
/// [T-hidden-models-group] Splits a provider's models into the main list and
/// the "Hidden models (N)" group, each keeping the store's order.
enum HiddenModelsPartition {
    static func split<E: HiddenFlagged>(_ entries: [E]) -> (visible: [E], hidden: [E]) {
        (entries.filter { !$0.isHidden }, entries.filter { $0.isHidden })
    }
}

protocol HiddenFlagged {
    var isHidden: Bool { get }
}
// END HiddenModelsPartition

extension ModelEntry: HiddenFlagged {}
