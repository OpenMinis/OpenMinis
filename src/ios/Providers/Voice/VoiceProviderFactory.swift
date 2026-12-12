import Foundation

// MARK: - VoiceProviderFactory
//
// Maps a configured ProviderInstance to a concrete VoiceProvider. Because
// Minis has no dedicated "voice provider type", vendors that ride on top of an
// OpenAI/Anthropic-compatible instance (Groq, MiniMax, Doubao, Xunfei, Alibaba)
// are detected from the instance's custom base URL.
//
// Returns nil when the instance cannot serve voice (e.g. native Gemini).
//
// Doubao / iFlytek need more than one credential (appId, and apiSecret for
// iFlytek). Rather than extend the Keychain schema, the user enters them as a
// ";"-joined compound string in the single API-key field ("appId;accessKey" /
// "appId;apiKey;apiSecret"); `splitCompound` unpacks it here. The Add-Provider
// Voice templates prefill the base URL and document the expected format.

enum VoiceProviderFactory {

    private static let logger = AppLogger(category: "VoiceFactory")

    /// Build a VoiceProvider from a configured instance, loading the API key
    /// from the Keychain. `MainActor` because it reads ProviderConfigStore.
    @MainActor
    /// Whether `make(for:)` would return a provider — WITHOUT building one.
    ///
    /// [T-voice-capability-probe] `make(for:)` reads the Keychain before it can
    /// answer, so using `make(...) != nil` as a capability test costs a
    /// `SecItemCopyMatching` per instance (two on a miss: synchronizable, then
    /// legacy). `shadowVoiceProviders()` does exactly that inside a `.filter`,
    /// and it is called from a SwiftUI view body — so every re-render of the
    /// provider list re-read every instance's credential. Measured on device:
    /// bursts of up to 40 Keychain reads in one second, the same ten instances
    /// four times over, 209 log lines in a two-minute sample.
    ///
    /// The routing decision does not actually need the key: it is driven by
    /// `providerType` plus the normalized base URL. The one exception is
    /// iFlytek/Xunfei, whose API-key field carries a compound
    /// "appId;apiKey;apiSecret" and is rejected when it has fewer than three
    /// parts — that branch is reproduced faithfully below, and it is the only
    /// case here that touches the Keychain at all.
    ///
    /// Kept adjacent to `make(for:)` deliberately: the two must agree, and a
    /// reader changing one has to see the other.
    static func supportsVoice(for instance: ProviderInstance) -> Bool {
        if instance.id == SystemVoiceProvider.builtinProviderId { return true }

        let normalizedBase = (instance.effectiveCustomBaseURL ?? "").lowercased()

        switch instance.providerType {
        case .openAI, .openAIResponses:
            // Xunfei is the only branch whose viability depends on the key's
            // CONTENT, so it is the only one that pays for a read.
            if normalizedBase.contains("xfyun") {
                let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id, caller: "VoiceFactory.probe")
                return Self.splitCompound(key).count >= 3
            }
            // Every other OpenAI-family branch returns a provider regardless of
            // the key (an absent key surfaces later as an auth failure, which is
            // the pre-existing behaviour and not this probe's business).
            return true
        case .xAI, .openRouter, .gemini:
            return true
        case .anthropic:
            return normalizedBase.contains("minimax")
        case .antigravity, .kimiCode, .githubCopilot, .unsupported:
            return false
        }
    }

    static func make(for instance: ProviderInstance) -> (any VoiceProviderCapable)? {
        // Built-in System engine: a single factory entry point for both cloud
        // providers and the offline System provider (Phase B). Recognised by the
        // synthetic instance's sentinel id, so it works whether callers pass the
        // synthetic instance or one resolved via ProviderConfigStore.instance(for:).
        if instance.id == SystemVoiceProvider.builtinProviderId {
            return SystemVoiceProvider.shared
        }

        let apiKey = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id, caller: "VoiceFactory")
        let custom = instance.effectiveCustomBaseURL
        let normalizedBase = (custom ?? "").lowercased()

        switch instance.providerType {

        // OpenAI-compatible families ---------------------------------------
        case .openAI, .openAIResponses:
            switch Self.openAICompatibleVendor(normalizedBase: normalizedBase) {
            case .groq:
                return GroqVoiceProvider(providerId: instance.id,
                                         baseURL: custom ?? "https://api.groq.com/openai",
                                         apiKey: apiKey)
            case .alibaba:
                return AlibabaVoiceProvider(providerId: instance.id,
                                            baseURL: custom ?? "https://dashscope.aliyuncs.com/compatible-mode",
                                            apiKey: apiKey)
            case .minimax:
                return MiniMaxVoiceProvider(providerId: instance.id,
                                            baseURL: custom ?? "https://api.minimax.io",
                                            apiKey: apiKey)
            case .doubao:
                // Doubao / Volcano v3: single API Key (new console).
                // [T-sync-trace-log-volume] DEBUG: this fires on every voice
                // provider construction, which happens in bursts (21 lines in a
                // two-minute sample), and reports a successful build with no
                // state change. A missing key is already visible from the
                // Keychain miss line at the read itself.
                logger.debug("Doubao voice provider: base=\(normalizedBase) keyLen=\(apiKey?.count ?? -1)")
                return DoubaoVoiceProvider(providerId: instance.id, apiKey: apiKey)
            case .xunfei:
                // iFlytek / Xunfei: the API-key field carries "appId;apiKey;apiSecret".
                let p = Self.splitCompound(apiKey)
                guard p.count >= 3 else { return nil }
                return XunfeiVoiceProvider(providerId: instance.id, appId: p[0], apiKey: p[1], apiSecret: p[2])
            case .mimo:
                return MimoVoiceProvider(providerId: instance.id,
                                         baseURL: custom ?? "https://api.xiaomimimo.com",
                                         apiKey: apiKey)
            case .elevenLabs:
                return ElevenLabsVoiceProvider(providerId: instance.id,
                                               baseURL: custom ?? "https://api.elevenlabs.io",
                                               apiKey: apiKey)
            case .azureTTS:
                // Strip /cognitiveservices if the user included it — the provider
                // appends it in the endpoint path (/cognitiveservices/v1).
                var azureBase = custom ?? "https://eastasia.tts.speech.microsoft.com"
                if azureBase.hasSuffix("/cognitiveservices") {
                    azureBase = String(azureBase.dropLast("/cognitiveservices".count))
                }
                return AzureTTSVoiceProvider(providerId: instance.id,
                                              baseURL: azureBase,
                                              apiKey: apiKey)
            case .deepgram:
                return DeepgramVoiceProvider(providerId: instance.id,
                                             baseURL: custom ?? "https://api.deepgram.com",
                                             apiKey: apiKey)
            case .fishAudio:
                // [FEAT-261105-02] OpenAI-compatible layer; the provider points
                // any Fish base at /compat/v1.
                return FishAudioVoiceProvider(providerId: instance.id,
                                              baseURL: custom ?? "https://api.fish.audio/compat/v1",
                                              apiKey: apiKey)
            case .zhipu:
                // [FEAT-261104-04] Speech synthesis under /api/paas/v4/audio/speech;
                // recognition is exactly what the generic provider sent before.
                return ZhipuVoiceProvider(providerId: instance.id,
                                          baseURL: custom ?? "https://open.bigmodel.cn",
                                          apiKey: apiKey)
            case .generic:
                return VoiceProvider(providerId: instance.id,
                                     baseURL: custom ?? "https://api.openai.com",
                                     apiKey: apiKey)
            }

        // xAI Grok ---------------------------------------------------------
        case .xAI:
            return XAIVoiceProvider(providerId: instance.id,
                                    baseURL: custom ?? "https://api.x.ai",
                                    apiKey: apiKey)

        // OpenRouter. Routed per model by catalog voice role: speech models →
        // /v1/audio/speech, transcription models → /v1/audio/transcriptions,
        // gpt-audio → chat.completions. [T-openrouter-voice-catalog]
        case .openRouter:
            return OpenRouterVoiceProvider(providerId: instance.id,
                                           baseURL: custom ?? "https://openrouter.ai/api",
                                           apiKey: apiKey)

        // Anthropic — only MiniMax-behind-Anthropic-base serves voice ------
        case .anthropic:
            if normalizedBase.contains("minimax") {
                return MiniMaxVoiceProvider(providerId: instance.id,
                                            baseURL: custom ?? "https://api.minimax.io",
                                            apiKey: apiKey)
            }
            return nil

        // Native Gemini TTS (generateContent + AUDIO modality, ?key= auth).
        case .gemini:
            return GeminiVoiceProvider(
                providerId: instance.id,
                baseURL: custom ?? "https://generativelanguage.googleapis.com/v1beta",
                apiKey: apiKey)

        // Antigravity has no OpenAI-compatible voice path; unsupported = synced
        // from a newer build this version can't service.
        // [T-copilot-provider] Copilot serves chat only — there is no speech
        // endpoint under api.githubcopilot.com to route to.
        case .antigravity, .kimiCode, .githubCopilot, .unsupported:
            return nil
        }
    }

    /// The always-available offline provider.
    static func systemProvider() -> SystemVoiceProvider { .shared }

    /// Split a compound credential ("appId;key" / "appId;key;secret") that some
    /// voice vendors require but the single-field Keychain stores as one string.
    /// Tolerates surrounding whitespace and drops empty segments.
    private static func splitCompound(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        return value
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

// BEGIN OpenAICompatibleVoiceVendor
/// [FIX-261103-12] Which voice provider an OpenAI-family instance gets, from its
/// lowercased base URL. First match wins, in this order; anything else is the
/// generic OpenAI-shaped provider. Pulled out of `make(for:)` so the routing can
/// be tested without building a provider or reading the Keychain.
enum OpenAICompatibleVoiceVendor: Equatable {
    case groq, alibaba, minimax, doubao, xunfei, mimo, elevenLabs, azureTTS, deepgram, fishAudio, zhipu, generic
}

extension VoiceProviderFactory {
    static func openAICompatibleVendor(normalizedBase: String) -> OpenAICompatibleVoiceVendor {
        if normalizedBase.contains("groq.com") { return .groq }
        if BailianEndpoint.matches(normalizedBase) { return .alibaba }
        if normalizedBase.contains("minimax") { return .minimax }
        if normalizedBase.contains("openspeech.bytedance") || normalizedBase.contains("volcano") { return .doubao }
        if normalizedBase.contains("xfyun") { return .xunfei }
        if normalizedBase.contains("xiaomimimo") { return .mimo }
        if normalizedBase.contains("elevenlabs") { return .elevenLabs }
        if normalizedBase.contains("tts.speech.microsoft.com") { return .azureTTS }
        if normalizedBase.contains("deepgram") { return .deepgram }
        // [FEAT-261105-02] api.fish.audio, with or without the /compat path.
        if normalizedBase.contains("fish.audio") { return .fishAudio }
        // [FEAT-261104-04] Same markers as Android's ZhipuVoiceProvider.matches.
        if normalizedBase.contains("open.bigmodel.cn") || normalizedBase.contains("api.z.ai")
            || normalizedBase.contains("zhipu") { return .zhipu }
        return .generic
    }
}
// END OpenAICompatibleVoiceVendor

// BEGIN CustomVoiceEntryPolicy
/// [FEAT-261105-05] Which providers get the "Add Custom Voice" entry, what the
/// form says for them, and the modality an added entry carries. Pure, so the
/// standalone test can run it without the app.
///
/// A custom voice is still an ordinary custom model entry whose id is the
/// vendor's voice id (FEAT-261104-04); this only decides where the shortcut to
/// adding one appears and how its form is worded.
enum CustomVoiceEntryPolicy {

    /// The speech vendor behind an instance, by the same base-URL routing as
    /// `VoiceProviderFactory.make(for:)`: OpenAI-family instances by their base
    /// URL, Anthropic instances only when the base names MiniMax.
    static func vendor(isOpenAIFamily: Bool, isAnthropic: Bool, normalizedBase: String) -> OpenAICompatibleVoiceVendor? {
        if isOpenAIFamily { return VoiceProviderFactory.openAICompatibleVendor(normalizedBase: normalizedBase) }
        if isAnthropic { return normalizedBase.contains("minimax") ? .minimax : nil }
        return nil
    }

    /// Where a vendor's custom voice id comes from and what to type - the
    /// FEAT-261104-04 hint, shown both in Add Custom Model and in Add Custom
    /// Voice. nil = the vendor takes no custom voice id.
    static func hint(for vendor: OpenAICompatibleVoiceVendor?) -> String? {
        switch vendor {
        case .elevenLabs:
            return AppLocalized("Custom voice: paste the voice_id from Voices on elevenlabs.io and turn on Audio output.",
                                comment: "Add Custom Model hint for ElevenLabs cloned voices")
        case .minimax:
            return AppLocalized("Custom voice: enter the voice_id you chose when cloning the voice and turn on Audio output.",
                                comment: "Add Custom Model hint for MiniMax cloned voices")
        case .doubao:
            return AppLocalized("Custom voice: enter the cloned voice ID (it starts with S_) and turn on Audio output.",
                                comment: "Add Custom Model hint for Doubao cloned voices")
        case .alibaba:
            return AppLocalized("Custom voice: enter the voice_id returned when the voice was created (model-prefix-ID) and turn on Audio output. It is read with the model it was created for.",
                                comment: "Add Custom Model hint for Alibaba Bailian cloned voices")
        case .zhipu:
            return AppLocalized("Custom voice: enter the voice returned by voice cloning and turn on Audio output.",
                                comment: "Add Custom Model hint for Zhipu cloned voices")
        case .xunfei:
            return AppLocalized("Custom voice: enter x5_clone:<res_id> (standard) or x6_clone:<res_id> (multi-style) and turn on Audio output.",
                                comment: "Add Custom Model hint for iFlytek cloned voices; keep x5_clone / x6_clone / res_id as is")
        case .fishAudio:
            // [FEAT-261105-02]
            return AppLocalized("Custom voice: paste a Fish voice ID (copy it from the voice library on fish.audio, or from a voice you cloned) and turn on Audio output. Free model: fish-audio/s2.1-pro-free.",
                                comment: "Add Custom Model hint for Fish Audio voices; keep fish-audio/s2.1-pro-free as is")
        default:
            return nil
        }
    }

    /// Whether the provider gets "Add Custom Voice": exactly the vendors that
    /// have a hint, so the entry and the hint can never disagree.
    static func offersCustomVoice(_ vendor: OpenAICompatibleVoiceVendor?) -> Bool {
        hint(for: vendor) != nil
    }

    /// Example voice id for the Voice ID field, only where an id of that shape
    /// is documented (the hints above, the FEAT-261104-04 / FEAT-261105-02
    /// tests). Zhipu's cloned ids have no documented shape: no example.
    static func placeholder(for vendor: OpenAICompatibleVoiceVendor?) -> String? {
        switch vendor {
        case .fishAudio:  return "9a9cf47702da476aa4629e2506d4a857"
        case .elevenLabs: return "21m00Tcm4TlvDq8ikWAM"
        case .minimax:    return "my_voice_01"
        case .doubao:     return "S_xxxxxxxx"
        case .alibaba:    return "cosyvoice-v3-plus-myvoice-xxxxxxxx"
        case .xunfei:     return "x5_clone:<res_id>"
        default:          return nil
        }
    }

    /// Modality flags of a custom entry, as Add Custom Model sets them. Text in
    /// and out are always on; Add Custom Voice passes audioOutput only.
    struct Flags: Equatable {
        var imageInput = false, pdfInput = false, audioInput = false, videoInput = false
        var imageOutput = false, audioOutput = false
    }

    /// What Add Custom Voice submits: Audio output on, every other flag off.
    static let voiceFlags = Flags(audioOutput: true)
}
// END CustomVoiceEntryPolicy
