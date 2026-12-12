import SwiftUI

// MARK: - Voice Chat Provider templates
//
// [FEAT-261104-08] The vendor data now lives in `ProviderTemplate` below (one
// entry per vendor, chat and voice endpoints together). `VoiceProviderTemplate`
// is the voice view of it: same fields, same values, same lookups, derived from
// the templates' voice endpoints - so a vendor is described once.
//
// Voice-specialised vendors (MiniMax / Alibaba / Doubao / iFlytek) are NOT
// distinct ProviderType cases — they ride on an OpenAI/Anthropic-compatible
// instance identified by its base URL (see VoiceProviderFactory). A template:
//   1. Preseeds the Add-Provider flow (underlying type + base URL).
//   2. Carries a list of mock voice models (`mockModels`) tagged with
//      audioInput / audioOutput modality. These vendors have no OpenAI-style
//      /models endpoint, so addInstance seeds these entries directly instead
//      of relying on an API fetch. Once seeded they are ordinary ModelEntry
//      values — indistinguishable from a Whisper entry — so the Model Group
//      voice pickers reuse the exact Agent-Loop selection + modality-badge UI.
//
// Lives in the data layer (not the View) because both ProviderConfigStore
// (seeding) and AddProviderView (the picker) depend on it.
//
// [T-mimo-shadow-voice] A template's `baseURLMarkers` now serve TWO narrow roles
// only: (1) seed the mock voice models at add-time, (2) route voice REQUESTS to
// the right vendor adapter in VoiceProviderFactory. They no longer classify an
// entire instance as "voice-only" (that misfiled mixed vendors like MiMo). Voice
// visibility is per-model-modality; Voice Services shows a runtime SHADOW view of
// any instance that has audio-modality models (ProviderConfigStore.shadowVoiceProviders()).

struct VoiceProviderTemplate: Identifiable {
    let id: String
    /// Display name in the picker (e.g. "MiniMax").
    let name: String
    /// Underlying protocol the vendor's endpoint speaks.
    let providerType: ProviderType
    /// Base URL prefilled into the configure step (and used for detection).
    let baseURL: String
    /// Whether to auto-append "/v1" to the base URL.
    let appendV1: Bool
    /// Short capability tag shown under the name.
    let capability: String
    /// Substrings that, when present in an instance's base URL, identify it as
    /// this template (mirrors VoiceProviderFactory's base-URL matching).
    let baseURLMarkers: [String]
    /// Mock voice models seeded as ModelEntry on add. Each carries an
    /// audioInput / audioOutput modalityOverride so the Group voice pickers and
    /// modality badges treat them like any other multimodal model.
    let mockModels: [LLMModel]
    /// SF Symbol for the row icon.
    let symbol: String
    let tint: Color
    /// Optional caveat surfaced in the section footer (e.g. extra credentials).
    let note: String?

    /// The template whose base-URL markers match `baseURL`, if any.
    static func template(forBaseURL baseURL: String?) -> VoiceProviderTemplate? {
        guard let base = baseURL?.lowercased(), !base.isEmpty else { return nil }
        return all.first { tpl in tpl.baseURLMarkers.contains { base.contains($0) } }
    }

    /// Build the seed ModelEntry list for an instance that matched a template.
    static func mockEntries(for instance: ProviderInstance) -> [ModelEntry] {
        guard let tpl = template(forBaseURL: instance.effectiveCustomBaseURL) else { return [] }
        return tpl.mockModels.map { ModelEntry(providerInstanceId: instance.id, model: $0) }
    }

    /// [FEAT-261104-08] The voice endpoints of `ProviderTemplate.all`, in the
    /// order this list always had (`voiceOrder`). Values are unchanged; the
    /// snapshot test (ProviderTemplateTests) pins every field.
    static let all: [VoiceProviderTemplate] = voiceOrder.compactMap { id in
        ProviderTemplate.all.first { $0.id == id }?.voiceTemplate
    }

    /// The voice vendors, in the order of the old hand-written list. A template
    /// with a voice endpoint that is missing here fails the template test.
    static let voiceOrder = ["elevenlabs", "deepgram", "azure-tts", "minimax", "alibaba", "doubao", "xunfei", "mimo", "fishaudio"]
}

// MARK: - Provider templates

/// [FEAT-261104-08] A vendor preset for Add Provider: one entry per vendor,
/// with every endpoint it offers (chat and voice; region, plan and protocol
/// variants). Picking one prefills the provider type, base URL and "/v1"
/// switch of the ordinary add flow; the user only enters a key.
///
/// Templates only shape NEW instances. Nothing here is read back to change an
/// existing instance: the one lookup by base URL (`ProviderEndpointTraits`)
/// answers a flag that the old URL-substring rule gives the same answer for.
///
/// Vendors that have their own `ProviderType` (OpenAI, Anthropic, Gemini,
/// OpenRouter, xAI, Kimi Code, Copilot, Antigravity) have no template.
///
/// Kept as Swift data rather than a bundled JSON resource: this folder is a
/// classic Xcode group, and a resource file would need a project-file change.
/// `exportJSONObject()` writes it out losslessly; the copy in
/// src/shared/provider-templates/ProviderTemplates.json is generated from it
/// and the template test fails when the two drift apart.
struct ProviderTemplate: Identifiable {
    enum Kind: String, CaseIterable { case chat, voice }
    enum Region: String, CaseIterable { case cn, global }
    enum Plan: String, CaseIterable { case payg, coding, token }
    /// The Add Provider section a template is listed in: hosted services, or
    /// a server on the user's own machine. [FEAT-261104-09] Not split by
    /// country: a vendor's China and International sites are one row, picked
    /// between in the configure step.
    enum Group: String, CaseIterable { case cloud, local }
    enum Tint: String {
        case black, green, blue, pink, orange, indigo, teal, purple, gray, yellow
        var color: Color {
            switch self {
            case .black: return .black
            case .green: return .green
            case .blue: return .blue
            case .pink: return .pink
            case .orange: return .orange
            case .indigo: return .indigo
            case .teal: return .teal
            case .purple: return .purple
            case .gray: return .gray
            case .yellow: return .yellow
            }
        }
    }

    struct Endpoint {
        let kind: Kind
        /// The protocol the endpoint speaks (`.openAI` or `.anthropic`).
        let providerType: ProviderType
        /// Prefilled into the configure step exactly as written here.
        let baseURL: String
        /// The instance's "Auto Append /v1" switch. False for paths that do
        /// not end in /v1 (Zhipu /v4, Ark /v3, Qianfan /v2), so the request
        /// goes to `<baseURL>/chat/completions` and never `/v1/v1`.
        let appendV1: Bool
        /// Voice endpoints only: the base-URL substrings the voice lookups
        /// route by (unchanged from the old voice templates). Empty for chat.
        let baseURLMarkers: [String]
        /// nil when the vendor has one region.
        let region: Region?
        let plan: Plan
        /// The plan's own name when it is not the generic one ("Step Plan").
        let planLabel: String?
        /// Qwen's request quirks (cache_control, the dual thinking format) on
        /// this endpoint. Read through `ProviderEndpointTraits.isDashScope`.
        let isDashScope: Bool
        /// Where to create a key for this endpoint, when it differs from the
        /// template's.
        let endpointKeyApplyURL: String?
        /// Voice endpoints: the capability line and credential note.
        let capability: String?
        let note: String?
        /// Voice endpoints: the voice models seeded on add (see VoiceProviderTemplate).
        let mockModels: [LLMModel]

        static func chat(_ type: ProviderType, _ baseURL: String, appendV1: Bool, region: Region?, plan: Plan,
                         isDashScope: Bool, keyApplyURL: String?, planLabel: String?) -> Endpoint {
            Endpoint(kind: .chat, providerType: type, baseURL: baseURL, appendV1: appendV1, baseURLMarkers: [],
                     region: region, plan: plan, planLabel: planLabel, isDashScope: isDashScope,
                     endpointKeyApplyURL: keyApplyURL, capability: nil, note: nil, mockModels: [])
        }

        static func voice(_ type: ProviderType, _ baseURL: String, appendV1: Bool, markers: [String], region: Region?,
                          capability: String, note: String?, keyApplyURL: String?, mockModels: [LLMModel]) -> Endpoint {
            Endpoint(kind: .voice, providerType: type, baseURL: baseURL, appendV1: appendV1, baseURLMarkers: markers,
                     region: region, plan: .payg, planLabel: nil, isDashScope: false,
                     endpointKeyApplyURL: keyApplyURL, capability: capability, note: note, mockModels: mockModels)
        }

        /// A plain English description, for the JSON export and logs.
        var label: String {
            var parts: [String] = [kind == .voice ? "Voice" : "Chat"]
            if let region { parts.append(region == .cn ? "China" : "International") }
            parts.append(planLabel ?? ["payg": "Pay as you go", "coding": "Coding Plan", "token": "Token Plan"][plan.rawValue]!)
            parts.append(providerType == .anthropic ? "Anthropic-compatible" : "OpenAI-compatible")
            return parts.joined(separator: ", ")
        }
    }

    let id: String
    /// English name; also the localization key of `displayName`.
    let name: String
    /// Simplified Chinese name, for the JSON export (the app reads the catalog).
    let nameZh: String
    let group: Group
    /// SF Symbol (voice vendors keep theirs), or nil to draw `monogram`.
    let symbol: String?
    let monogram: String?
    let tint: Tint
    /// Fallback "get a key" page, used only when neither the endpoint nor the
    /// key guide names one (kept for compatibility; the data now uses `keyGuide`).
    let keyApplyURL: String?
    /// [FEAT-261105-16] One sentence on where to sign up and make a key, plus
    /// the page to do it on, per site. nil only for the local servers.
    let keyGuide: KeyGuide?
    /// A local server that needs no key (Ollama, LM Studio).
    let noKey: Bool
    /// The region offered first; nil = China for a Chinese UI, else International.
    let defaultRegion: Region?
    /// Shown in the configure step.
    let note: String?
    /// Listed in the order the configure step prefers them: the first one
    /// that fits the chosen use / region / plan is the default protocol.
    let endpoints: [Endpoint]

    var displayName: String { AppLocalized(String.LocalizationValue(name)) }

    var kinds: [Kind] { Kind.allCases.filter { k in endpoints.contains { $0.kind == k } } }

    /// [FEAT-261105-16] Where a vendor's keys are made, and how, in one line.
    struct KeyGuide {
        /// Key-creation page by site: a `Region` raw value ("cn", "global"),
        /// or "" for a vendor with one site. A site missing here uses "".
        let urls: [String: String]
        /// English text; also the localization key of `text`.
        let en: String
        /// Simplified / Traditional Chinese, for the JSON export (the app
        /// reads the string catalog).
        let zh: String
        let zhHant: String

        var text: String { AppLocalized(String.LocalizationValue(en)) }

        func url(for region: Region?) -> String? {
            if let region, let u = urls[region.rawValue] { return u }
            return urls[""]
        }
    }

    /// Where to get a key for `endpoint`: the endpoint's own page (a plan or
    /// voice service with a separate console), else the guide's page for the
    /// endpoint's site, else the template's single URL.
    func keyApplyURL(for endpoint: Endpoint) -> String? {
        endpoint.endpointKeyApplyURL ?? keyGuide?.url(for: endpoint.region) ?? keyApplyURL
    }

    /// The old voice-template view of this vendor (nil without a voice endpoint).
    var voiceTemplate: VoiceProviderTemplate? {
        guard let v = endpoints.first(where: { $0.kind == .voice }) else { return nil }
        return VoiceProviderTemplate(
            id: id, name: displayName, providerType: v.providerType, baseURL: v.baseURL, appendV1: v.appendV1,
            capability: v.capability ?? "", baseURLMarkers: v.baseURLMarkers, mockModels: v.mockModels,
            symbol: symbol ?? "waveform", tint: tint.color, note: v.note)
    }

    // MARK: Choosing an endpoint

    /// What the configure step lets the user pick.
    struct Selection: Equatable {
        var kind: Kind
        var region: Region?
        var plan: Plan
        var providerType: ProviderType
    }

    func regions(for kind: Kind) -> [Region] {
        Region.allCases.filter { r in endpoints.contains { $0.kind == kind && $0.region == r } }
    }

    func plans(for kind: Kind, region: Region?) -> [Plan] {
        Plan.allCases.filter { p in endpoints.contains { $0.kind == kind && $0.region == region && $0.plan == p } }
    }

    func protocols(for kind: Kind, region: Region?, plan: Plan) -> [ProviderType] {
        var out: [ProviderType] = []
        for e in endpoints where e.kind == kind && e.region == region && e.plan == plan && !out.contains(e.providerType) {
            out.append(e.providerType)
        }
        return out
    }

    func endpoint(for s: Selection) -> Endpoint? {
        endpoints.first { $0.kind == s.kind && $0.region == s.region && $0.plan == s.plan && $0.providerType == s.providerType }
    }

    /// A valid selection close to `wanted`: each choice is kept when the
    /// endpoints still offer it, else replaced by the first that fits.
    /// `preferChina` decides the region when neither `wanted` nor the template
    /// names one.
    func settle(_ wanted: Selection?, kind: Kind, preferChina: Bool) -> Selection? {
        let k = kinds.contains(kind) ? kind : (kinds.first ?? .chat)
        let regs = regions(for: k)
        let region: Region?
        if regs.isEmpty {
            region = nil
        } else if let r = wanted?.region, regs.contains(r) {
            region = r
        } else if let d = defaultRegion, regs.contains(d) {
            region = d
        } else {
            let preferred: Region = preferChina ? .cn : .global
            region = regs.contains(preferred) ? preferred : regs[0]
        }
        let ps = plans(for: k, region: region)
        guard !ps.isEmpty else { return nil }
        let plan = wanted.map(\.plan).flatMap { ps.contains($0) ? $0 : nil } ?? ps[0]
        let types = protocols(for: k, region: region, plan: plan)
        guard !types.isEmpty else { return nil }
        let type = wanted.map(\.providerType).flatMap { types.contains($0) ? $0 : nil } ?? types[0]
        return Selection(kind: k, region: region, plan: plan, providerType: type)
    }

    /// The label a new instance gets: the vendor name, plus the plan when it
    /// is not pay-as-you-go and the region when the vendor has two. A voice
    /// endpoint gets the bare name, as the old voice templates did.
    func instanceLabel(for e: Endpoint) -> String {
        var extras: [String] = []
        if regions(for: e.kind).count > 1, let r = e.region { extras.append(Self.regionTitle(r)) }
        if e.plan != .payg { extras.append(Self.planTitle(e.plan, label: e.planLabel)) }
        return extras.isEmpty ? displayName : "\(displayName) (\(extras.joined(separator: ", ")))"
    }

    static func regionTitle(_ r: Region) -> String {
        r == .cn ? AppLocalized("Mainland China site", comment: "Provider template region")
                 : AppLocalized("International site", comment: "Provider template region")
    }

    static func planTitle(_ p: Plan, label: String?) -> String {
        if let label { return label }
        switch p {
        case .payg: return AppLocalized("Pay as you go", comment: "Provider template plan")
        case .coding: return AppLocalized("Coding Plan", comment: "Provider template plan")
        case .token: return AppLocalized("Token Plan", comment: "Provider template plan")
        }
    }

    static func protocolTitle(_ t: ProviderType) -> String {
        t == .anthropic ? AppLocalized("Anthropic-compatible", comment: "Provider template protocol")
                        : AppLocalized("OpenAI-compatible", comment: "Provider template protocol")
    }

    static func kindTitle(_ k: Kind) -> String {
        k == .chat ? AppLocalized("Chat and agents", comment: "Provider template use")
                   : AppLocalized("Voice", comment: "Provider template use")
    }

    // MARK: Export

    /// The templates as plain JSON values (strings, bools, arrays, objects),
    /// for the shared copy other platforms read.
    static func exportJSONObject() -> [[String: Any]] {
        all.map { t in
            var o: [String: Any] = ["id": t.id, "name": t.name, "nameZh": t.nameZh, "group": t.group.rawValue,
                                    "tint": t.tint.rawValue, "noKey": t.noKey]
            o["symbol"] = t.symbol
            o["monogram"] = t.monogram
            o["keyApplyURL"] = t.keyApplyURL ?? t.keyGuide?.urls[""]
            if let g = t.keyGuide {
                o["keyGuide"] = ["urls": g.urls, "en": g.en, "zh": g.zh, "zhHant": g.zhHant]
            }
            o["defaultRegion"] = t.defaultRegion?.rawValue
            o["note"] = t.note
            o["endpoints"] = t.endpoints.map { e -> [String: Any] in
                var d: [String: Any] = ["kind": e.kind.rawValue, "providerType": e.providerType.rawValue,
                                        "baseURL": e.baseURL, "appendV1": e.appendV1,
                                        "baseURLMarkers": e.baseURLMarkers, "plan": e.plan.rawValue,
                                        "isDashScope": e.isDashScope, "label": e.label]
                d["region"] = e.region?.rawValue
                d["planLabel"] = e.planLabel
                // [FEAT-261105-16] The resolved page for this endpoint (its own,
                // else the guide's for its site), so a reader needs no rule.
                d["keyApplyURL"] = t.keyApplyURL(for: e)
                d["capability"] = e.capability
                d["note"] = e.note
                if !e.mockModels.isEmpty {
                    d["mockModels"] = e.mockModels.map { m -> [String: Any] in
                        var mm: [String: Any] = ["id": m.id, "displayName": m.displayName]
                        if let mod = m.modalityOverride {
                            mm["modality"] = mod.contains(.audioInput) ? "audioInput" : (mod.contains(.audioOutput) ? "audioOutput" : "other")
                        }
                        return mm
                    }
                }
                return d
            }
            return o
        }
    }

    // MARK: Data

    static let all: [ProviderTemplate] = [
        ProviderTemplate(
            id: "deepseek", name: "DeepSeek", nameZh: "DeepSeek", group: .cloud,
            symbol: nil, monogram: "D", tint: .blue,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://platform.deepseek.com/api_keys"],
                en: "Sign up at platform.deepseek.com, top up, then create a key under API keys.",
                zh: "在 platform.deepseek.com 注册并充值，在「API keys」里创建密钥。",
                zhHant: "在 platform.deepseek.com 註冊並充值，在「API keys」裡創建密鑰。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.deepseek.com/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://api.deepseek.com/anthropic", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "moonshot", name: "Moonshot (Kimi)", nameZh: "月之暗面 Kimi", group: .cloud,
            symbol: nil, monogram: "K", tint: .indigo,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["cn": "https://platform.kimi.com/console/api-keys", "global": "https://platform.kimi.ai/console/api-keys"],
                en: "Sign up on the Kimi platform, then create a key under API Keys. Use the site that matches your account.",
                zh: "在 Kimi 开放平台注册，在「API Key 管理」创建密钥。国内站与国际站账号不通用。",
                zhHant: "在 Kimi 開放平台註冊，在「API Key 管理」創建密鑰。國內站與國際站賬號不通用。"),
            noKey: false, defaultRegion: nil,
            note: AppLocalized("Kimi Code (the coding subscription) has its own provider type above, signed in with OAuth.", comment: "Provider template note (Moonshot)"),
            endpoints: [
                .chat(.openAI, "https://api.moonshot.cn/v1", appendV1: true, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://api.moonshot.cn/anthropic", appendV1: true, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://api.moonshot.ai/v1", appendV1: true, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://api.moonshot.ai/anthropic", appendV1: true, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "zhipu", name: "Zhipu GLM", nameZh: "智谱 GLM", group: .cloud,
            symbol: nil, monogram: "Z", tint: .blue,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["cn": "https://open.bigmodel.cn/usercenter/proj-mgmt/apikeys", "global": "https://z.ai/manage-apikey/apikey-list"],
                en: "Sign up on BigModel (China) or Z.ai (international), then create a key. Coding Plan keys need the Coding Plan option.",
                zh: "在智谱 BigModel（国内）或 Z.ai（国际）注册并创建 API Key。Coding Plan 的 key 要选 Coding Plan 套餐。",
                zhHant: "在智譜 BigModel（國內）或 Z.ai（國際）註冊並創建 API Key。Coding Plan 的 key 要選 Coding Plan 套餐。"),
            noKey: false, defaultRegion: nil,
            note: AppLocalized("A GLM Coding Plan key works only with the Coding Plan option; with Pay as you go it is refused with HTTP 429 (code 1113).", comment: "Provider template note (Zhipu)"),
            endpoints: [
                .chat(.openAI, "https://open.bigmodel.cn/api/paas/v4", appendV1: false, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://open.bigmodel.cn/api/anthropic", appendV1: true, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://open.bigmodel.cn/api/coding/paas/v4", appendV1: false, region: .cn, plan: .coding, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://api.z.ai/api/paas/v4", appendV1: false, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://api.z.ai/api/anthropic", appendV1: true, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://api.z.ai/api/coding/paas/v4", appendV1: false, region: .global, plan: .coding, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "alibaba", name: "Alibaba Bailian", nameZh: "阿里云百炼", group: .cloud,
            symbol: "mic.and.signal.meter", monogram: "Q", tint: .orange,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["cn": "https://bailian.console.aliyun.com/?tab=model#/api-key", "global": "https://modelstudio.console.alibabacloud.com/?tab=playground#/api-key"],
                en: "Open Model Studio (Bailian), activate the service, then create an API key.",
                zh: "打开阿里云百炼，开通服务后创建 API Key。",
                zhHant: "打開阿里雲百煉，開通服務後創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://dashscope.aliyuncs.com/compatible-mode/v1", appendV1: true, region: .cn, plan: .payg, isDashScope: true, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://dashscope.aliyuncs.com/apps/anthropic", appendV1: true, region: .cn, plan: .payg, isDashScope: true, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://dashscope-intl.aliyuncs.com/compatible-mode/v1", appendV1: true, region: .global, plan: .payg, isDashScope: true, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://dashscope-intl.aliyuncs.com/apps/anthropic", appendV1: true, region: .global, plan: .payg, isDashScope: true, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://coding.dashscope.aliyuncs.com/v1", appendV1: true, region: .cn, plan: .coding, isDashScope: true, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://coding-intl.dashscope.aliyuncs.com/v1", appendV1: true, region: .global, plan: .coding, isDashScope: true, keyApplyURL: nil, planLabel: nil),
                .voice(.openAI, "https://dashscope.aliyuncs.com/compatible-mode", appendV1: true,
                       markers: BailianEndpoint.markers, region: .cn,
                       capability: AppLocalized("Recognition + synthesis", comment: "Voice provider capability"),
                       note: nil,
                       keyApplyURL: nil,
                       mockModels: [
                        LLMModel(id: "qwen3-asr-flash", displayName: "Qwen3 ASR Flash",
                                 provider: "alibaba", modalityOverride: .audioInput),
                        LLMModel(id: "cosyvoice-v2", displayName: "CosyVoice v2",
                                 provider: "alibaba", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "minimax", name: "MiniMax", nameZh: "MiniMax", group: .cloud,
            symbol: "waveform", monogram: "M", tint: .pink,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["cn": "https://platform.minimaxi.com/user-center/basic-information/interface-key", "global": "https://platform.minimax.io/user-center/basic-information/interface-key"],
                en: "Sign up on the MiniMax platform and create an interface key. Use the site that matches your account.",
                zh: "在 MiniMax 开放平台注册并创建接口密钥。国内站与国际站账号不通用。",
                zhHant: "在 MiniMax 開放平台註冊並創建接口密鑰。國內站與國際站賬號不通用。"),
            noKey: false, defaultRegion: .global,
            note: nil,
            endpoints: [
                .chat(.anthropic, "https://api.minimax.io/anthropic", appendV1: true, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://api.minimax.io/v1", appendV1: true, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://api.minimaxi.com/anthropic", appendV1: true, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://api.minimaxi.com/v1", appendV1: true, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .voice(.anthropic, "https://api.minimax.io", appendV1: false,
                       markers: ["minimax"], region: .global,
                       capability: AppLocalized("Speech synthesis (TTS)", comment: "Voice provider capability"),
                       note: nil,
                       keyApplyURL: nil,
                       mockModels: [
                        LLMModel(id: "speech-2.8-hd", displayName: "MiniMax Speech 2.8 HD",
                                 provider: "minimax", modalityOverride: .audioOutput),
                        LLMModel(id: "speech-2.8-turbo", displayName: "MiniMax Speech 2.8 Turbo",
                                 provider: "minimax", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "doubao", name: "Doubao (Volcano)", nameZh: "豆包（火山引擎）", group: .cloud,
            symbol: "mic.and.signal.meter", monogram: "V", tint: .blue,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://ark.volcengine.com/region:cn-beijing/apikey"],
                en: "Open Volcano Ark, activate the models you need, then create an API key.",
                zh: "打开火山方舟，开通所需模型后创建 API Key。",
                zhHant: "打開火山方舟，開通所需模型後創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: AppLocalized("Chat uses a Volcano Ark API key; voice uses a key from the Doubao Speech console. They are different keys.", comment: "Provider template note (Doubao)"),
            endpoints: [
                .chat(.openAI, "https://ark.cn-beijing.volces.com/api/v3", appendV1: false, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://ark.cn-beijing.volces.com/api/coding/v3", appendV1: false, region: nil, plan: .coding, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .voice(.openAI, "https://openspeech.bytedance.com", appendV1: false,
                       markers: ["openspeech.bytedance", "volcano"], region: nil,
                       capability: AppLocalized("Recognition + synthesis", comment: "Voice provider capability"),
                       note: AppLocalized("Enter the API Key from the Volcano Engine new console; with the old console, enter APP ID;Access Token. For recognition, a newly opened account picks Doubao ASR 2.0 (hourly) or (file); for the concurrent edition, add volc.seedasr.sauc.concurrent as a custom model.", comment: "Voice provider credential note (Doubao)"),
                       keyApplyURL: "https://console.volcengine.com/speech/new",
                       mockModels: [
                        LLMModel(id: "bigmodel", displayName: "Doubao ASR (bigmodel)",
                                 provider: "doubao", modalityOverride: .audioInput),
                        // [FIX-261104-30, OpenMinis#468] Model 2.0 resources that newly
                        // opened accounts get; the id is sent as X-Api-Resource-Id to
                        // the same flash endpoint, which served both on a live account
                        // (voice_pack/doubao/FINDINGS_live_tests.md section 2).
                        LLMModel(id: "volc.seedasr.sauc.duration", displayName: "Doubao ASR 2.0 (hourly)",
                                 provider: "doubao", modalityOverride: .audioInput),
                        LLMModel(id: "volc.seedasr.auc", displayName: "Doubao ASR 2.0 (file)",
                                 provider: "doubao", modalityOverride: .audioInput),

                        // Seed TTS 2.0 (big model, uranus)
                        LLMModel(id: "zh_female_cancan_uranus_bigtts", displayName: "灿灿 (通用, 女)",
                                 provider: "doubao", modalityOverride: .audioOutput),
                        LLMModel(id: "zh_female_vv_uranus_bigtts", displayName: "Vivi (表现力, 女)",
                                 provider: "doubao", modalityOverride: .audioOutput),
                        LLMModel(id: "zh_male_liufei_uranus_bigtts", displayName: "刘飞 (通用, 男)",
                                 provider: "doubao", modalityOverride: .audioOutput),
                        LLMModel(id: "zh_male_m191_uranus_bigtts", displayName: "云舟 (清爽, 男)",
                                 provider: "doubao", modalityOverride: .audioOutput),

                        // Seed TTS 1.0 (big model, moon)
                        LLMModel(id: "zh_female_shuangkuaisisi_moon_bigtts", displayName: "爽快思思 (爽朗, 女)",
                                 provider: "doubao", modalityOverride: .audioOutput),
                        LLMModel(id: "zh_female_sajiaonvyou_moon_bigtts", displayName: "撒娇女友 (撒娇, 女)",
                                 provider: "doubao", modalityOverride: .audioOutput),
                        LLMModel(id: "zh_female_gaolengyujie_moon_bigtts", displayName: "高冷御姐 (御姐, 女)",
                                 provider: "doubao", modalityOverride: .audioOutput),
                        LLMModel(id: "multi_female_shuangkuaisisi_moon_bigtts", displayName: "爽快思思 (多语, 女)",
                                 provider: "doubao", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "stepfun", name: "StepFun", nameZh: "阶跃星辰", group: .cloud,
            symbol: nil, monogram: "S", tint: .teal,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["cn": "https://platform.stepfun.com/interface-key", "global": "https://platform.stepfun.ai/interface-key"],
                en: "Sign up on the StepFun platform and create an interface key.",
                zh: "在阶跃星辰开放平台注册并创建接口密钥。",
                zhHant: "在階躍星辰開放平台註冊並創建接口密鑰。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.stepfun.com/v1", appendV1: true, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://api.stepfun.com/step_plan/v1", appendV1: true, region: .cn, plan: .coding, isDashScope: false, keyApplyURL: nil, planLabel: "Step Plan"),
                .chat(.openAI, "https://api.stepfun.ai/v1", appendV1: true, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://api.stepfun.ai/step_plan/v1", appendV1: true, region: .global, plan: .coding, isDashScope: false, keyApplyURL: nil, planLabel: "Step Plan"),
            ]
        ),
        ProviderTemplate(
            id: "mimo", name: "Xiaomi MiMo", nameZh: "小米 MiMo", group: .cloud,
            symbol: "mic.and.signal.meter", monogram: "Mi", tint: .orange,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://platform.xiaomimimo.com/#/console/api-keys"],
                en: "Sign up on the Xiaomi MiMo platform and create an API key.",
                zh: "在小米 MiMo 开放平台注册并创建 API Key。",
                zhHant: "在小米 MiMo 開放平台註冊並創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.xiaomimimo.com/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.openAI, "https://token-plan-cn.xiaomimimo.com/v1", appendV1: true, region: nil, plan: .token, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .voice(.openAI, "https://api.xiaomimimo.com", appendV1: true,
                       markers: ["xiaomimimo"], region: nil,
                       capability: AppLocalized("Recognition + synthesis", comment: "Voice provider capability"),
                       note: nil,
                       keyApplyURL: nil,
                       mockModels: [
                        LLMModel(id: "mimo-v2.5-asr", displayName: "MiMo ASR v2.5",
                                 provider: "mimo", modalityOverride: .audioInput),
                        LLMModel(id: "mimo_default", displayName: "MiMo 默认 (Auto)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "冰糖", displayName: "冰糖 (中文, 女)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "茉莉", displayName: "茉莉 (中文, 女)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "苏打", displayName: "苏打 (中文, 男)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "白桦", displayName: "白桦 (中文, 男)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "Mia", displayName: "Mia (EN, F)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "Chloe", displayName: "Chloe (EN, F)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "Milo", displayName: "Milo (EN, M)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                        LLMModel(id: "Dean", displayName: "Dean (EN, M)",
                                 provider: "mimo", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "siliconflow", name: "SiliconFlow", nameZh: "硅基流动", group: .cloud,
            symbol: nil, monogram: "SF", tint: .purple,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["cn": "https://cloud.siliconflow.cn/account/ak", "global": "https://cloud.siliconflow.com/account/ak"],
                en: "Sign up on SiliconFlow and create a key under API Keys.",
                zh: "在硅基流动注册，在「API 密钥」创建密钥。",
                zhHant: "在硅基流動註冊，在「API 密鑰」創建密鑰。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.siliconflow.cn/v1", appendV1: true, region: .cn, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                // [FEAT-261105-16] The international site (siliconflow.com), its own accounts and keys.
                .chat(.openAI, "https://api.siliconflow.com/v1", appendV1: true, region: .global, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "groq", name: "Groq", nameZh: "Groq", group: .cloud,
            symbol: nil, monogram: "G", tint: .orange,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://console.groq.com/keys"],
                en: "Sign up at console.groq.com and create a key under API Keys.",
                zh: "在 console.groq.com 注册并创建 API Key。",
                zhHant: "在 console.groq.com 註冊並創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.groq.com/openai/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "mistral", name: "Mistral", nameZh: "Mistral", group: .cloud,
            symbol: nil, monogram: "M", tint: .orange,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://console.mistral.ai/api-keys"],
                en: "Sign up at console.mistral.ai, add billing, then create a key.",
                zh: "在 console.mistral.ai 注册并开通计费后创建 API Key。",
                zhHant: "在 console.mistral.ai 註冊並開通計費後創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.mistral.ai/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "together", name: "Together AI", nameZh: "Together AI", group: .cloud,
            symbol: nil, monogram: "T", tint: .blue,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://api.together.ai/settings/api-keys"],
                en: "Sign up at together.ai and create a key under Settings → API keys.",
                zh: "在 together.ai 注册，于设置的 API keys 里创建密钥。",
                zhHant: "在 together.ai 註冊，於設置的 API keys 裡創建密鑰。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.together.xyz/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "fireworks", name: "Fireworks AI", nameZh: "Fireworks AI", group: .cloud,
            symbol: nil, monogram: "F", tint: .purple,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://app.fireworks.ai/settings/users/api-keys"],
                en: "Sign up at fireworks.ai and create a key under API Keys.",
                zh: "在 fireworks.ai 注册并创建 API Key。",
                zhHant: "在 fireworks.ai 註冊並創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.fireworks.ai/inference/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "cerebras", name: "Cerebras", nameZh: "Cerebras", group: .cloud,
            symbol: nil, monogram: "C", tint: .orange,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://cloud.cerebras.ai/platform"],
                en: "Sign up at cloud.cerebras.ai and create a key under API Keys.",
                zh: "在 cloud.cerebras.ai 注册并创建 API Key。",
                zhHant: "在 cloud.cerebras.ai 註冊並創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.cerebras.ai/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        // [FEAT-261105-16] OpenCode: Zen (pay as you go) and Go (subscription)
        // share one opencode.ai account but are separate catalogs, so one row
        // with a plan picker. Both URLs already end in /v1 (appendV1 off). An
        // instance made from either is in the OpenCode channel by its host
        // (ProviderInstance.isOpenCodeChannel), which adds the session header.
        ProviderTemplate(
            id: "opencode", name: "OpenCode", nameZh: "OpenCode", group: .cloud,
            symbol: nil, monogram: "OC", tint: .gray,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://opencode.ai/auth"],
                en: "Sign in at opencode.ai and create an API key in the console. Zen is pay-as-you-go; Go is a separate subscription — a Zen key does not include Go.",
                zh: "在 opencode.ai 注册并登录，Zen 为按量付费（充值后在控制台创建 API Key），Go 需要单独订阅。Zen 的 key 不包含 Go 权限。",
                zhHant: "在 opencode.ai 註冊並登錄，Zen 為按量付費（充值後在控制台創建 API Key），Go 需要單獨訂閱。Zen 的 key 不包含 Go 權限。"),
            noKey: false, defaultRegion: nil,
            note: AppLocalized("Some models (Claude, GPT and others) use other OpenCode interfaces; a few models in the list may not work for chat.", comment: "Provider template note (OpenCode)"),
            endpoints: [
                .chat(.openAI, "https://opencode.ai/zen/v1", appendV1: false, region: nil, plan: .payg, isDashScope: false, keyApplyURL: "https://opencode.ai/zen", planLabel: "Zen"),
                .chat(.openAI, "https://opencode.ai/zen/go/v1", appendV1: false, region: nil, plan: .coding, isDashScope: false, keyApplyURL: "https://opencode.ai/go", planLabel: "Go"),
            ]
        ),
        ProviderTemplate(
            id: "nvidia", name: "NVIDIA NIM", nameZh: "NVIDIA NIM", group: .cloud,
            symbol: nil, monogram: "N", tint: .green,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://build.nvidia.com/settings/api-keys"],
                en: "Sign in at build.nvidia.com and generate an API key.",
                zh: "登录 build.nvidia.com 并生成 API Key。",
                zhHant: "登錄 build.nvidia.com 並生成 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://integrate.api.nvidia.com/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "huggingface", name: "Hugging Face", nameZh: "Hugging Face", group: .cloud,
            symbol: nil, monogram: "HF", tint: .yellow,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://huggingface.co/settings/tokens"],
                en: "Sign up at huggingface.co and create a token with inference permission.",
                zh: "在 huggingface.co 注册，创建带 Inference 权限的 Token。",
                zhHant: "在 huggingface.co 註冊，創建帶 Inference 權限的 Token。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://router.huggingface.co/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "modelscope", name: "ModelScope", nameZh: "魔搭 ModelScope", group: .cloud,
            symbol: nil, monogram: "MS", tint: .indigo,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://modelscope.cn/my/myaccesstoken"],
                en: "Sign in to ModelScope and copy your access token (bind Alibaba Cloud once).",
                zh: "登录魔搭社区，复制「访问令牌」（需先绑定阿里云账号）。",
                zhHant: "登錄魔搭社區，複製「訪問令牌」（需先綁定阿里雲賬號）。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api-inference.modelscope.cn/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "qianfan", name: "Baidu Qianfan", nameZh: "百度千帆", group: .cloud,
            symbol: nil, monogram: "B", tint: .blue,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://console.bce.baidu.com/iam/#/iam/apikey/list"],
                en: "Sign in to Baidu Cloud, open Qianfan, then create an API key.",
                zh: "登录百度智能云，开通千帆后创建 API Key。",
                zhHant: "登錄百度智能雲，開通千帆後創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://qianfan.baidubce.com/v2", appendV1: false, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "longcat", name: "Meituan LongCat", nameZh: "美团 LongCat", group: .cloud,
            symbol: nil, monogram: "L", tint: .yellow,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://longcat.chat/platform/api_keys"],
                en: "Sign in to LongCat and create a key under API Keys.",
                zh: "登录美团 LongCat 开放平台，在「API Keys」创建密钥。",
                zhHant: "登錄美團 LongCat 開放平台，在「API Keys」創建密鑰。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .chat(.openAI, "https://api.longcat.chat/openai/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
                .chat(.anthropic, "https://api.longcat.chat/anthropic", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "elevenlabs", name: "ElevenLabs", nameZh: "ElevenLabs", group: .cloud,
            symbol: "waveform", monogram: nil, tint: .black,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://elevenlabs.io/app/settings/api-keys"],
                en: "Sign up at elevenlabs.io and create a key under Settings → API keys.",
                zh: "在 elevenlabs.io 注册，于设置的 API keys 里创建密钥。",
                zhHant: "在 elevenlabs.io 註冊，於設置的 API keys 裡創建密鑰。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .voice(.openAI, "https://api.elevenlabs.io", appendV1: false,
                       markers: ["elevenlabs"], region: nil,
                       capability: AppLocalized("Speech synthesis (TTS)", comment: "Voice provider capability"),
                       note: nil,
                       keyApplyURL: nil,
                       mockModels: [
                        // The model `id` is the ElevenLabs voice_id.
                        LLMModel(id: "21m00Tcm4TlvDq8ikWAM", displayName: "Rachel (EN, F)", provider: "elevenlabs", modalityOverride: .audioOutput),
                        LLMModel(id: "pNInz6obpgDQGcFmaJgB", displayName: "Adam (EN, M)", provider: "elevenlabs", modalityOverride: .audioOutput),
                        LLMModel(id: "EXAVITQu4vr4xnSDxMaL", displayName: "Bella (EN, F)", provider: "elevenlabs", modalityOverride: .audioOutput),
                        LLMModel(id: "ErXwobaYiN019PkySvjV", displayName: "Antoni (EN, M)", provider: "elevenlabs", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        // [FEAT-261105-02] Fish Audio through its OpenAI-compatible layer. No
        // voice id is preset: the docs name no fixed public voice. A model
        // entry speaks the model's default voice; a pasted voice id is an Add
        // Custom Model entry (FishAudioVoiceProvider).
        ProviderTemplate(
            id: "fishaudio", name: "Fish Audio", nameZh: "Fish Audio", group: .cloud,
            symbol: "fish", monogram: nil, tint: .teal,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://fish.audio/app/api-keys/"],
                en: "Sign up at fish.audio and create a key under API.",
                zh: "在 fish.audio 注册并创建 API Key。",
                zhHant: "在 fish.audio 註冊並創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .voice(.openAI, "https://api.fish.audio/compat/v1", appendV1: false,
                       markers: ["fish.audio"], region: nil,
                       capability: AppLocalized("Recognition + synthesis", comment: "Voice provider capability"),
                       note: AppLocalized("Copy a voice ID from the voice library on fish.audio (or from a voice you cloned) and paste it under Add Custom Model of this provider. For free development use fish-audio/s2.1-pro-free.",
                                          comment: "Fish Audio template note; keep fish-audio/s2.1-pro-free as is"),
                       keyApplyURL: nil,
                       mockModels: [
                        LLMModel(id: "fish-audio/s2.1-pro-free", displayName: "Fish S2.1 Pro (Free)", provider: "fishaudio", modalityOverride: .audioOutput),
                        LLMModel(id: "fish-audio/s2.1-pro", displayName: "Fish S2.1 Pro", provider: "fishaudio", modalityOverride: .audioOutput),
                        LLMModel(id: "fish-audio/transcribe-1", displayName: "Fish Transcribe-1 (ASR)", provider: "fishaudio", modalityOverride: .audioInput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "deepgram", name: "Deepgram", nameZh: "Deepgram", group: .cloud,
            symbol: "mic.and.signal.meter", monogram: nil, tint: .green,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://console.deepgram.com/"],
                en: "Sign up at console.deepgram.com and create a key under API Keys.",
                zh: "在 console.deepgram.com 注册并创建 API Key。",
                zhHant: "在 console.deepgram.com 註冊並創建 API Key。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .voice(.openAI, "https://api.deepgram.com", appendV1: false,
                       markers: ["deepgram"], region: nil,
                       capability: AppLocalized("Recognition + synthesis", comment: "Voice provider capability"),
                       note: nil,
                       keyApplyURL: nil,
                       mockModels: [
                        LLMModel(id: "nova-2", displayName: "Nova-2 (ASR)", provider: "deepgram", modalityOverride: .audioInput),
                        LLMModel(id: "nova-3", displayName: "Nova-3 (ASR)", provider: "deepgram", modalityOverride: .audioInput),
                        LLMModel(id: "aura-asteria-en", displayName: "Aura Asteria (TTS, EN F)", provider: "deepgram", modalityOverride: .audioOutput),
                        LLMModel(id: "aura-luna-en", displayName: "Aura Luna (TTS, EN F)", provider: "deepgram", modalityOverride: .audioOutput),
                        LLMModel(id: "aura-orion-en", displayName: "Aura Orion (TTS, EN M)", provider: "deepgram", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "azure-tts", name: "Azure TTS", nameZh: "Azure TTS", group: .cloud,
            symbol: "cloud", monogram: nil, tint: .blue,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://portal.azure.com/"],
                en: "Create an Azure Speech resource, then copy its key and region.",
                zh: "在 Azure 创建「语音服务」资源，复制密钥和区域。",
                zhHant: "在 Azure 創建「語音服務」資源，複製密鑰和區域。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .voice(.openAI, "https://eastasia.tts.speech.microsoft.com", appendV1: false,
                       markers: ["tts.speech.microsoft.com"], region: nil,
                       capability: AppLocalized("Speech synthesis (TTS)", comment: "Voice provider capability"),
                       note: AppLocalized("Enter the Azure Speech Services subscription key. Set the base URL to your region, e.g. https://eastasia.tts.speech.microsoft.com", comment: "Azure TTS note"),
                       keyApplyURL: nil,
                       mockModels: [
                        // Chinese (Mandarin)
                        LLMModel(id: "zh-CN-XiaoxiaoNeural", displayName: "Xiaoxiao (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunxiNeural", displayName: "Yunxi (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunyangNeural", displayName: "Yunyang (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaoyiNeural", displayName: "Xiaoyi (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaochenNeural", displayName: "Xiaochen (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaohanNeural", displayName: "Xiaohan (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaomengNeural", displayName: "Xiaomeng (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaomoNeural", displayName: "Xiaomo (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaoruiNeural", displayName: "Xiaorui (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaoshuangNeural", displayName: "Xiaoshuang (ZH, F, Child)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaoyouNeural", displayName: "Xiaoyou (ZH, F, Child)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-XiaozhenNeural", displayName: "Xiaozhen (ZH, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunfengNeural", displayName: "Yunfeng (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunhaoNeural", displayName: "Yunhao (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunjianNeural", displayName: "Yunjian (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunxiaNeural", displayName: "Yunxia (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunyeNeural", displayName: "Yunye (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-CN-YunzeNeural", displayName: "Yunze (ZH, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        // Chinese (Cantonese)
                        LLMModel(id: "zh-HK-HiuMaanNeural", displayName: "HiuMaan (HK, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-HK-WanLungNeural", displayName: "WanLung (HK, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-HK-HiuGaaiNeural", displayName: "HiuGaai (HK, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        // Chinese (Taiwanese)
                        LLMModel(id: "zh-TW-HsiaoChenNeural", displayName: "HsiaoChen (TW, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-TW-YunJheNeural", displayName: "YunJhe (TW, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "zh-TW-HsiaoYuNeural", displayName: "HsiaoYu (TW, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        // English (US) — popular picks
                        LLMModel(id: "en-US-JennyNeural", displayName: "Jenny (EN, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "en-US-GuyNeural", displayName: "Guy (EN, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "en-US-AriaNeural", displayName: "Aria (EN, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "en-US-DavisNeural", displayName: "Davis (EN, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "en-US-AvaNeural", displayName: "Ava (EN, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "en-US-AndrewNeural", displayName: "Andrew (EN, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "en-US-EmmaNeural", displayName: "Emma (EN, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "en-US-BrianNeural", displayName: "Brian (EN, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        // Japanese
                        LLMModel(id: "ja-JP-NanamiNeural", displayName: "Nanami (JA, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "ja-JP-KeitaNeural", displayName: "Keita (JA, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "ja-JP-AoiNeural", displayName: "Aoi (JA, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "ja-JP-DaichiNeural", displayName: "Daichi (JA, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "ja-JP-ShioriNeural", displayName: "Shiori (JA, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        // Korean
                        LLMModel(id: "ko-KR-SunHiNeural", displayName: "SunHi (KO, F)", provider: "azure-tts", modalityOverride: .audioOutput),
                        LLMModel(id: "ko-KR-InJoonNeural", displayName: "InJoon (KO, M)", provider: "azure-tts", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "xunfei", name: "iFlytek (Xunfei)", nameZh: "讯飞", group: .cloud,
            symbol: "mic", monogram: nil, tint: .indigo,
            keyApplyURL: nil, keyGuide: KeyGuide(
                urls: ["": "https://console.xfyun.cn/services/iat"],
                en: "Sign up at console.xfyun.cn, create an app, then copy APPID, APIKey and APISecret.",
                zh: "在 console.xfyun.cn 注册并创建应用，复制 APPID、APIKey、APISecret。",
                zhHant: "在 console.xfyun.cn 註冊並創建應用，複製 APPID、APIKey、APISecret。"),
            noKey: false, defaultRegion: nil,
            note: nil,
            endpoints: [
                .voice(.openAI, "https://iat-api.xfyun.cn", appendV1: false,
                       markers: ["xfyun"], region: nil,
                       capability: AppLocalized("Recognition + synthesis", comment: "Voice provider capability"),
                       note: AppLocalized("iFlytek needs App ID and API Secret — enter them as \"appId;apiKey;apiSecret\" in the API Key field.", comment: "Voice provider credential note"),
                       keyApplyURL: nil,
                       mockModels: [
                        LLMModel(id: "iat", displayName: "iFlytek IAT (ASR)",
                                 provider: "xunfei", modalityOverride: .audioInput),
                        LLMModel(id: "xiaoyan", displayName: "讯飞·晓燕 (TTS, 中文女)",
                                 provider: "xunfei", modalityOverride: .audioOutput),
                        LLMModel(id: "aisjiuxu", displayName: "讯飞·许久 (TTS, 中文男)",
                                 provider: "xunfei", modalityOverride: .audioOutput),
                    ]),
            ]
        ),
        ProviderTemplate(
            id: "ollama", name: "Ollama", nameZh: "Ollama", group: .local,
            symbol: "desktopcomputer", monogram: nil, tint: .gray,
            keyApplyURL: nil, keyGuide: nil, noKey: true, defaultRegion: nil,
            note: AppLocalized("Runs on your own computer: replace localhost with that computer's address on your network.", comment: "Provider template note (local servers)"),
            endpoints: [
                .chat(.openAI, "http://localhost:11434/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
        ProviderTemplate(
            id: "lmstudio", name: "LM Studio", nameZh: "LM Studio", group: .local,
            symbol: "desktopcomputer", monogram: nil, tint: .purple,
            keyApplyURL: nil, keyGuide: nil, noKey: true, defaultRegion: nil,
            note: AppLocalized("Runs on your own computer: replace localhost with that computer's address on your network.", comment: "Provider template note (local servers)"),
            endpoints: [
                .chat(.openAI, "http://localhost:1234/v1", appendV1: true, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
            ]
        ),
    ]
}

// BEGIN ProviderEndpointTraits
/// [FEAT-261104-08] Per-endpoint request quirks, read from the template an
/// instance's base URL came from. A base URL no template lists (every
/// instance made by hand) falls back to the old URL-substring rule, so
/// existing instances answer exactly as before.
enum ProviderEndpointTraits {
    /// Lower case, no trailing slashes, no trailing "/v1": the forms the add
    /// flow and `resolvedBaseURL` treat as one endpoint.
    static func normalized(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/v1") { s.removeLast(3) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// The template chat endpoints by normalized base URL.
    static let chatEndpoints: [String: ProviderTemplate.Endpoint] = {
        var out: [String: ProviderTemplate.Endpoint] = [:]
        for t in ProviderTemplate.all {
            for e in t.endpoints where e.kind == .chat { out[normalized(e.baseURL)] = out[normalized(e.baseURL)] ?? e }
        }
        return out
    }()

    /// Whether requests to `baseURL` use Qwen's DashScope quirks: the
    /// template endpoint's flag when the URL is one, else `BailianEndpoint`.
    static func isDashScope(baseURL: String?,
                            endpoints: [String: ProviderTemplate.Endpoint] = chatEndpoints) -> Bool {
        guard let base = baseURL, !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let e = endpoints[normalized(base)] { return e.isDashScope }
        return BailianEndpoint.matches(base)
    }
}
// END ProviderEndpointTraits

// BEGIN BailianEndpoint
/// [FIX-261103-12] Whether a base URL is Alibaba Bailian's (DashScope)
/// OpenAI-compatible API. One answer for every place that special-cases it:
/// voice routing, the voice template, Qwen cache_control and the Qwen thinking
/// wire format.
///
/// Bailian's per-workspace domains (`{WorkspaceId}.cn-beijing.maas.aliyuncs.com`,
/// OpenMinis#520) do not contain "dashscope". Matching only that word sent them
/// to the generic voice provider: its chat ASR posts bare base64, which Bailian
/// rejects ("The provided URL does not appear to be valid", 400; it wants a
/// public URL or a `data:` URI), and its ASR model path calls
/// /v1/audio/transcriptions, which compatible-mode does not have (404).
enum BailianEndpoint {
    static let markers = ["dashscope", "maas.aliyuncs.com"]

    static func matches(_ baseURL: String?) -> Bool {
        guard let base = baseURL?.lowercased(), !base.isEmpty else { return false }
        return markers.contains { base.contains($0) }
    }
}
// END BailianEndpoint
