#!/usr/bin/env swift
// [FEAT-261104-08] Provider templates (Add Provider presets: DeepSeek, Kimi,
// Zhipu, Qwen, MiniMax, ...), built by generalising VoiceProviderTemplate.
//
//   [1] voice snapshot: VoiceProviderTemplate.all, now derived from the
//       templates, is field-for-field what the hand-written list was before
//       (expected = the HEAD file's output, embedded below)
//   [2] data integrity: unique ids, valid URLs, at least one endpoint each,
//       markers only on voice endpoints and not shared, one endpoint per URL,
//       every vendor settles on a default, defaults as specified
//   [3] the final request URL of every chat endpoint (real URL code), and
//       its /models URL - never /v1/v1, Zhipu /v4 without /v1
//   [4] isDashScope: template flag first, URL rule for everything else; the
//       two agree on every template endpoint, so existing instances are unchanged
//   [5] voice visibility of each chat endpoint = what the unchanged voice
//       lookups say for that URL typed by hand
//   [6] the JSON export matches src/shared/provider-templates/ProviderTemplates.json
//       (`swift ProviderTemplateTests.swift --write` regenerates it)
//   [7] source guards: templates only shape new instances; strings localized
//   [8] [FEAT-261105-16] key guides: every cloud template has a sentence and
//       an https page; site keys are real regions; the link follows the site
//       and plan. OpenCode (Zen / Go): final URLs, and its instances are in
//       the OpenCode channel (x-opencode-session)
//
// Standalone: `swift ProviderTemplateTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repo = ios.deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.upperBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let templateSrc = source("Providers/Voice/VoiceProviderTemplate.swift")
let factorySrc = source("Providers/Voice/VoiceProviderFactory.swift")
let openAISrc = source("Providers/OpenAI/OpenAIProvider.swift")
let anthropicSrc = source("Providers/Anthropic/AnthropicProvider.swift")
let openCodeSrc = source("Providers/OpenAI/OpenCodeChannel.swift")
let instanceSrc = source("Providers/ProviderInstance.swift")
guard let vendorBlock = between(factorySrc, "// BEGIN OpenAICompatibleVoiceVendor", "// END OpenAICompatibleVoiceVendor"),
      let openAIStrip = between(openAISrc, "private func stripV1Suffix(_ base: String) -> String {", "\n}\n"),
      let openAIResolve = between(openAISrc, "private func resolvedAPIBase(_ base: String, appendV1: Bool) -> String {", "\n}\n"),
      let anthropicStrip = between(anthropicSrc, "private func stripV1Suffix(_ base: String) -> String {", "\n}\n"),
      let openCodeLooks = between(openCodeSrc, "    static func looksLikeOpenCodeBaseURL(_ base: String?) -> Bool {", "\n    }\n"),
      let channelVar = between(instanceSrc, "    var isOpenCodeChannel: Bool {", "\n    }\n") else {
    print("❌ a shipping source block was not found"); exit(1)
}

// The app types the template file uses, reduced to what it touches.
let stubs = #"""
import Foundation
import SwiftUI
func AppLocalized(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String { String(localized: key) }
enum ProviderType: String { case openAI, anthropic, gemini, antigravity, openRouter, openAIResponses, xAI, kimiCode, githubCopilot, unsupported }
struct ModelModality: OptionSet { let rawValue: Int
    static let audioInput = ModelModality(rawValue: 1 << 4); static let audioOutput = ModelModality(rawValue: 1 << 7) }
struct LLMModel { let id: String; let displayName: String; let provider: String; let modalityOverride: ModelModality?
    init(id: String, displayName: String, provider: String, modalityOverride: ModelModality? = nil) {
        self.id = id; self.displayName = displayName; self.provider = provider; self.modalityOverride = modalityOverride } }
struct ModelEntry { init(providerInstanceId: String, model: LLMModel) {} }
struct ProviderInstance { let id: String; let effectiveCustomBaseURL: String? }
enum VoiceProviderFactory {}
"""#

/// One line per voice template, every field (the same dump for HEAD and now).
let voiceDump = #"""
func dumpVoice() -> [String] {
    VoiceProviderTemplate.all.map { t in
        let models = t.mockModels.map { m in "\(m.id)=\(m.displayName)/\(m.provider)/\(m.modalityOverride?.rawValue ?? -1)" }
        return ["V", t.id, t.name, t.providerType.rawValue, t.baseURL, "\(t.appendV1)", t.capability,
                t.baseURLMarkers.joined(separator: ","), t.symbol, "\(t.tint)", t.note ?? "nil",
                models.joined(separator: ";")].joined(separator: "|")
    }
}
"""#

let main = #"""
import Foundation
\#(voiceDump)
for line in dumpVoice() { print(line) }
var fails = 0
func R(_ k: String, _ v: Any) { print("R \(k)=\(v)") }

// [2] integrity
let all = ProviderTemplate.all
R("count", all.count)
R("idsUnique", Set(all.map(\.id)).count == all.count)
R("everyHasEndpoint", all.allSatisfy { !$0.endpoints.isEmpty })
var badURLs: [String] = []
for t in all { for e in t.endpoints {
    guard let u = URL(string: e.baseURL), let s = u.scheme, ["http", "https"].contains(s), u.host != nil,
          e.baseURL == e.baseURL.trimmingCharacters(in: .whitespaces), !e.baseURL.hasSuffix("/") else { badURLs.append(e.baseURL); continue }
    if s == "http" && !t.noKey { badURLs.append(e.baseURL) }
} }
R("badURLs", badURLs.isEmpty ? "none" : badURLs.joined(separator: ","))
R("markersOnlyOnVoice", all.allSatisfy { $0.endpoints.allSatisfy { $0.kind == .voice ? !$0.baseURLMarkers.isEmpty : $0.baseURLMarkers.isEmpty } })
let chatURLs = all.flatMap { t in t.endpoints.filter { $0.kind == .chat }.map { ProviderEndpointTraits.normalized($0.baseURL) } }
R("chatURLsUnique", Set(chatURLs).count == chatURLs.count)
// Each voice template's own base URL finds itself (no marker of another vendor catches it).
R("voiceSelfLookup", VoiceProviderTemplate.all.allSatisfy { VoiceProviderTemplate.template(forBaseURL: $0.baseURL)?.id == $0.id })
var markerOwners: [String: String] = [:]; var sharedMarker = "none"
for t in VoiceProviderTemplate.all { for m in t.baseURLMarkers { if let o = markerOwners[m], o != t.id { sharedMarker = m }; markerOwners[m] = t.id } }
R("markersNotShared", sharedMarker)
let withVoice = Set(all.filter { $0.kinds.contains(.voice) }.map(\.id))
R("voiceOrderComplete", withVoice == Set(VoiceProviderTemplate.voiceOrder) && VoiceProviderTemplate.voiceOrder.count == withVoice.count)
R("everyKindSettles", all.allSatisfy { t in t.kinds.allSatisfy { k in t.settle(nil, kind: k, preferChina: true).flatMap(t.endpoint(for:)) != nil
                                                                 && t.settle(nil, kind: k, preferChina: false).flatMap(t.endpoint(for:)) != nil } })
R("everyEndpointReachable", all.allSatisfy { t in t.endpoints.allSatisfy { e in
    t.settle(.init(kind: e.kind, region: e.region, plan: e.plan, providerType: e.providerType), kind: e.kind, preferChina: true)
        .flatMap(t.endpoint(for:))?.baseURL == e.baseURL } })
R("noOwnTypeVendors", !all.contains { ["openai", "anthropic", "gemini", "openrouter", "xai", "kimi-code", "copilot", "antigravity"].contains($0.id) }
    && !all.contains { $0.endpoints.contains { ["api.openai.com", "api.anthropic.com", "openrouter.ai", "api.x.ai", "api.kimi.com"].contains(URL(string: $0.baseURL)?.host ?? "") } })
func dflt(_ id: String, _ kind: ProviderTemplate.Kind = .chat, china: Bool) -> String {
    let t = all.first { $0.id == id }!; let e = t.settle(nil, kind: kind, preferChina: china).flatMap(t.endpoint(for:))!
    return "\(e.providerType.rawValue) \(e.baseURL)"
}
R("default.deepseek", dflt("deepseek", china: true))
R("default.minimax.zh", dflt("minimax", china: true))
R("default.minimax.en", dflt("minimax", china: false))
R("default.moonshot.zh", dflt("moonshot", china: true))
R("default.moonshot.en", dflt("moonshot", china: false))
R("default.zhipu.zh", dflt("zhipu", china: true))
R("default.alibaba.zh", dflt("alibaba", china: true))
R("default.alibaba.voice", dflt("alibaba", .voice, china: false))
R("default.doubao.voice", dflt("doubao", .voice, china: true))
R("noKey", all.filter(\.noKey).map(\.id).joined(separator: ","))
// [FEAT-261104-09] Two list sections, fixed order.
R("groups", ProviderTemplate.Group.allCases.map(\.rawValue).joined(separator: ","))
R("cloud", all.filter { $0.group == .cloud }.map(\.id).joined(separator: ","))
R("local", all.filter { $0.group == .local }.map(\.id).joined(separator: ","))
// A choice the vendor does not offer falls back; one it does is kept.
let zp = all.first { $0.id == "zhipu" }!
let coding = zp.settle(.init(kind: .chat, region: .global, plan: .coding, providerType: .anthropic), kind: .chat, preferChina: true)!
R("settle.codingHasNoAnthropic", "\(coding.region!.rawValue) \(coding.plan.rawValue) \(coding.providerType.rawValue)")
let mm = all.first { $0.id == "minimax" }!
R("settle.useSwitchToVoice", mm.settle(.init(kind: .voice, region: .cn, plan: .payg, providerType: .openAI), kind: .voice, preferChina: true)
    .flatMap(mm.endpoint(for:))?.baseURL ?? "nil")
R("label.zhipuCoding", zp.instanceLabel(for: zp.endpoint(for: coding)!))
R("label.voice", mm.instanceLabel(for: mm.endpoints.first { $0.kind == .voice }!))

// [3] final request URLs, through the providers' own base-URL code
func finalURL(_ e: ProviderTemplate.Endpoint) -> String {
    if e.providerType == .anthropic {
        let base = e.appendV1 ? anthropicStripV1(e.baseURL) : e.baseURL
        return base + "/v1/messages"   // SwiftAnthropic's AnthropicAPI .messages path
    }
    let base = resolvedAPIBase(e.baseURL, appendV1: e.appendV1)
    return URLBuilding.join(base, e.appendV1 ? "/v1" : "", "/chat/completions")
}
func modelsURL(_ e: ProviderTemplate.Endpoint) -> String {
    let base = e.appendV1 ? openAIStripV1(e.baseURL) : e.baseURL   // OpenAIModelsAPI
    return URLBuilding.join(base, e.appendV1 ? "/v1" : "", "/models")
}
for t in all { for e in t.endpoints where e.kind == .chat {
    print("U \(t.id) \(e.providerType.rawValue) \(finalURL(e))")
    if e.providerType != .anthropic { print("M \(t.id) \(modelsURL(e))") }
} }

// [4] isDashScope
var disagree: [String] = []
for t in all { for e in t.endpoints where e.kind == .chat {
    if ProviderEndpointTraits.isDashScope(baseURL: e.baseURL) != BailianEndpoint.matches(e.baseURL) { disagree.append(e.baseURL) }
    // the same URL as typed by hand, with a trailing slash / without /v1
    if ProviderEndpointTraits.isDashScope(baseURL: e.baseURL + "/") != BailianEndpoint.matches(e.baseURL) { disagree.append(e.baseURL + "/") }
} }
R("dash.agreesOnTemplates", disagree.isEmpty ? "yes" : disagree.joined(separator: ","))
let fake: [String: ProviderTemplate.Endpoint] = [
    "https://qwen.example.com": .chat(.openAI, "https://qwen.example.com/v1", appendV1: true, region: nil, plan: .payg, isDashScope: true, keyApplyURL: nil, planLabel: nil),
    "https://dashscope.aliyuncs.com/other": .chat(.openAI, "https://dashscope.aliyuncs.com/other", appendV1: false, region: nil, plan: .payg, isDashScope: false, keyApplyURL: nil, planLabel: nil),
]
R("dash.flagWinsTrue", ProviderEndpointTraits.isDashScope(baseURL: "https://QWEN.example.com/v1/", endpoints: fake))
R("dash.flagWinsFalse", ProviderEndpointTraits.isDashScope(baseURL: "https://dashscope.aliyuncs.com/other", endpoints: fake))
R("dash.handMadeWorkspace", ProviderEndpointTraits.isDashScope(baseURL: "https://ws1.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"))
R("dash.handMadeDashscope", ProviderEndpointTraits.isDashScope(baseURL: "https://dashscope.aliyuncs.com/compatible-mode"))
R("dash.openai", ProviderEndpointTraits.isDashScope(baseURL: "https://api.openai.com/v1"))
R("dash.nil", ProviderEndpointTraits.isDashScope(baseURL: nil) || ProviderEndpointTraits.isDashScope(baseURL: "  "))

// [FEAT-261105-02] Fish Audio
for (k, b) in [("compat", "https://api.fish.audio/compat/v1"), ("root", "https://api.fish.audio"), ("upper", "HTTPS://API.FISH.AUDIO/COMPAT/V1/"),
               ("openai", "https://api.openai.com/v1"), ("lookalike", "https://fishaudio.example.com/v1")] {
    R("fish.route.\(k)", "\(VoiceProviderFactory.openAICompatibleVendor(normalizedBase: b.lowercased()))")
}
if let fish = all.first(where: { $0.id == "fishaudio" }), let v = fish.endpoints.first {
    R("fish.endpoint", "\(fish.endpoints.count) \(v.kind.rawValue) \(v.providerType.rawValue) \(v.baseURL) appendV1=\(v.appendV1) key=\(fish.keyApplyURL(for: v) ?? "nil") group=\(fish.group.rawValue)")
    R("fish.entries", v.mockModels.map { $0.id }.joined(separator: ","))
}
R("fish.seedsByURL", (VoiceProviderTemplate.template(forBaseURL: "https://api.fish.audio")?.id ?? "nil") + " " + (VoiceProviderTemplate.template(forBaseURL: "https://api.openai.com/v1")?.id ?? "nil"))

// [5] voice visibility of each chat endpoint
func route(_ e: ProviderTemplate.Endpoint) -> String {
    let b = e.baseURL.lowercased()
    if e.providerType == .anthropic { return b.contains("minimax") ? "minimax" : "none" }   // factory's .anthropic case
    return "\(VoiceProviderFactory.openAICompatibleVendor(normalizedBase: b))"
}
for t in all { for e in t.endpoints where e.kind == .chat {
    print("W \(t.id) \(e.providerType.rawValue) \(e.baseURL) route=\(route(e)) seeds=\(VoiceProviderTemplate.template(forBaseURL: e.baseURL)?.id ?? "nil")")
} }

// [8] key guides
var guideProblems: [String] = []
for t in all {
    guard let g = t.keyGuide else { if !t.noKey { guideProblems.append("\(t.id): no guide") }; continue }
    if t.noKey { guideProblems.append("\(t.id): local server has a guide") }
    if g.en.isEmpty || g.zh.isEmpty || g.zhHant.isEmpty { guideProblems.append("\(t.id): empty text") }
    if g.urls.isEmpty { guideProblems.append("\(t.id): no URL") }
    let regs = Set(t.endpoints.compactMap { $0.region?.rawValue })
    for (site, u) in g.urls {
        if site != "" && !regs.contains(site) { guideProblems.append("\(t.id): site \(site) is not a region of its endpoints") }
        guard let url = URL(string: u), url.scheme == "https", url.host != nil else { guideProblems.append("\(t.id): bad URL \(u)"); continue }
    }
    // a vendor with two sites names each site (or one URL for both)
    if regs.count > 1 && g.urls[""] == nil && !regs.isSubset(of: Set(g.urls.keys)) { guideProblems.append("\(t.id): a site has no URL") }
    for e in t.endpoints where t.keyApplyURL(for: e) == nil { guideProblems.append("\(t.id): \(e.baseURL) has no key page") }
}
R("guide.problems", guideProblems.isEmpty ? "none" : guideProblems.joined(separator: "; "))
R("guide.count", all.filter { $0.keyGuide != nil }.count)
var siteSwitch: [String] = []
for t in all { guard let g = t.keyGuide, let cn = g.urls["cn"], let gl = g.urls["global"] else { continue }
    for e in t.endpoints where e.endpointKeyApplyURL == nil && e.region != nil {
        let want = e.region == .cn ? cn : gl
        if t.keyApplyURL(for: e) != want { siteSwitch.append("\(t.id) \(e.baseURL)") }
    }
    if cn == gl { siteSwitch.append("\(t.id): same URL for both sites") }
    siteSwitch.append("OK \(t.id)")
}
R("guide.siteSwitch", siteSwitch.joined(separator: ","))
func keyFor(_ id: String, region: ProviderTemplate.Region?, plan: ProviderTemplate.Plan, kind: ProviderTemplate.Kind = .chat) -> String {
    let t = all.first { $0.id == id }!
    let e = t.endpoints.first { $0.kind == kind && $0.region == region && $0.plan == plan }!
    return t.keyApplyURL(for: e) ?? "nil"
}
R("guide.moonshot", keyFor("moonshot", region: .cn, plan: .payg) + " " + keyFor("moonshot", region: .global, plan: .payg))
R("guide.siliconflow", keyFor("siliconflow", region: .cn, plan: .payg) + " " + keyFor("siliconflow", region: .global, plan: .payg))
R("guide.doubaoVoice", keyFor("doubao", region: nil, plan: .payg) + " " + keyFor("doubao", region: nil, plan: .payg, kind: .voice))
R("guide.opencode", keyFor("opencode", region: nil, plan: .payg) + " " + keyFor("opencode", region: nil, plan: .coding)
    + " " + (all.first { $0.id == "opencode" }!.keyGuide!.urls[""] ?? "nil"))
let oc = all.first { $0.id == "opencode" }!
R("oc.plans", oc.plans(for: .chat, region: nil).map { p in ProviderTemplate.planTitle(p, label: oc.endpoints.first { $0.plan == p }?.planLabel) }.joined(separator: ","))
R("oc.protocols", oc.endpoints.map { "\($0.providerType.rawValue) appendV1=\($0.appendV1)" }.joined(separator: ","))
R("oc.labels", oc.endpoints.map { oc.instanceLabel(for: $0) }.joined(separator: ","))
R("oc.channel", oc.endpoints.map { "\(TemplateInstance(providerType: $0.providerType, effectiveCustomBaseURL: $0.baseURL).isOpenCodeChannel)" }.joined(separator: ","))
R("oc.channelOthers", all.filter { $0.id != "opencode" }.flatMap(\.endpoints).contains {
    TemplateInstance(providerType: $0.providerType, effectiveCustomBaseURL: $0.baseURL).isOpenCodeChannel })
R("oc.default", dflt("opencode", china: true))

// [6] JSON
let data = try! JSONSerialization.data(withJSONObject: ProviderTemplate.exportJSONObject(), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
print("JSON " + data.base64EncodedString())
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ptpl-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let urlCode = "import Foundation\n" + openAIStrip.replacingOccurrences(of: "private func stripV1Suffix", with: "func openAIStripV1")
    + "\n" + openAIResolve.replacingOccurrences(of: "private func resolvedAPIBase", with: "func resolvedAPIBase")
        .replacingOccurrences(of: "stripV1Suffix(", with: "openAIStripV1(")
    + "\n" + anthropicStrip.replacingOccurrences(of: "private func stripV1Suffix", with: "func anthropicStripV1")
// The shipping OpenCode channel rule and the instance property that applies
// it, verbatim, around a minimal instance carrying a template's endpoint.
let openCodeShim = "import Foundation\nenum OpenCodeChannel {\n    private static let serviceHost = \"opencode.ai\"\n" + openCodeLooks + "\n}\n"
    + "struct TemplateInstance {\n    let providerType: ProviderType\n    let effectiveCustomBaseURL: String?\n" + channelVar + "\n}\n"
func build(_ name: String, files: [(String, String)]) -> (Int32, String) {
    let dir = tmp.appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var paths: [String] = []
    for (n, t) in files { let u = dir.appendingPathComponent(n); try? t.write(to: u, atomically: true, encoding: .utf8); paths.append(u.path) }
    let bin = dir.appendingPathComponent("bin").path
    let (cc, out) = run("/usr/bin/xcrun", ["swiftc"] + paths + ["-o", bin])
    if cc != 0 { return (cc, out) }
    return run(bin, [])
}
let (status, out) = build("now", files: [
    ("main.swift", main), ("stubs.swift", stubs), ("template.swift", templateSrc), ("vendor.swift", "import Foundation\n" + vendorBlock),
    ("urls.swift", urlCode), ("urlbuilding.swift", source("Providers/URLBuilding.swift")),
    ("opencode.swift", openCodeShim),
])
check("the real template, voice-routing and URL code compile and run", status == 0, String(out.prefix(3000)))
let lines = out.split(separator: "\n").map(String.init)
var r: [String: String] = [:]
for l in lines where l.hasPrefix("R ") {
    let kv = l.dropFirst(2).split(separator: "=", maxSplits: 1); if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

// MARK: [1] voice snapshot
print("\n[1] voice templates unchanged")
let expectedVoice = #"""
V|elevenlabs|ElevenLabs|openAI|https://api.elevenlabs.io|false|Speech synthesis (TTS)|elevenlabs|waveform|black|nil|21m00Tcm4TlvDq8ikWAM=Rachel (EN, F)/elevenlabs/128;pNInz6obpgDQGcFmaJgB=Adam (EN, M)/elevenlabs/128;EXAVITQu4vr4xnSDxMaL=Bella (EN, F)/elevenlabs/128;ErXwobaYiN019PkySvjV=Antoni (EN, M)/elevenlabs/128
V|deepgram|Deepgram|openAI|https://api.deepgram.com|false|Recognition + synthesis|deepgram|mic.and.signal.meter|green|nil|nova-2=Nova-2 (ASR)/deepgram/16;nova-3=Nova-3 (ASR)/deepgram/16;aura-asteria-en=Aura Asteria (TTS, EN F)/deepgram/128;aura-luna-en=Aura Luna (TTS, EN F)/deepgram/128;aura-orion-en=Aura Orion (TTS, EN M)/deepgram/128
V|azure-tts|Azure TTS|openAI|https://eastasia.tts.speech.microsoft.com|false|Speech synthesis (TTS)|tts.speech.microsoft.com|cloud|blue|Enter the Azure Speech Services subscription key. Set the base URL to your region, e.g. https://eastasia.tts.speech.microsoft.com|zh-CN-XiaoxiaoNeural=Xiaoxiao (ZH, F)/azure-tts/128;zh-CN-YunxiNeural=Yunxi (ZH, M)/azure-tts/128;zh-CN-YunyangNeural=Yunyang (ZH, M)/azure-tts/128;zh-CN-XiaoyiNeural=Xiaoyi (ZH, F)/azure-tts/128;zh-CN-XiaochenNeural=Xiaochen (ZH, F)/azure-tts/128;zh-CN-XiaohanNeural=Xiaohan (ZH, F)/azure-tts/128;zh-CN-XiaomengNeural=Xiaomeng (ZH, F)/azure-tts/128;zh-CN-XiaomoNeural=Xiaomo (ZH, F)/azure-tts/128;zh-CN-XiaoruiNeural=Xiaorui (ZH, F)/azure-tts/128;zh-CN-XiaoshuangNeural=Xiaoshuang (ZH, F, Child)/azure-tts/128;zh-CN-XiaoyouNeural=Xiaoyou (ZH, F, Child)/azure-tts/128;zh-CN-XiaozhenNeural=Xiaozhen (ZH, F)/azure-tts/128;zh-CN-YunfengNeural=Yunfeng (ZH, M)/azure-tts/128;zh-CN-YunhaoNeural=Yunhao (ZH, M)/azure-tts/128;zh-CN-YunjianNeural=Yunjian (ZH, M)/azure-tts/128;zh-CN-YunxiaNeural=Yunxia (ZH, M)/azure-tts/128;zh-CN-YunyeNeural=Yunye (ZH, M)/azure-tts/128;zh-CN-YunzeNeural=Yunze (ZH, M)/azure-tts/128;zh-HK-HiuMaanNeural=HiuMaan (HK, F)/azure-tts/128;zh-HK-WanLungNeural=WanLung (HK, M)/azure-tts/128;zh-HK-HiuGaaiNeural=HiuGaai (HK, F)/azure-tts/128;zh-TW-HsiaoChenNeural=HsiaoChen (TW, F)/azure-tts/128;zh-TW-YunJheNeural=YunJhe (TW, M)/azure-tts/128;zh-TW-HsiaoYuNeural=HsiaoYu (TW, F)/azure-tts/128;en-US-JennyNeural=Jenny (EN, F)/azure-tts/128;en-US-GuyNeural=Guy (EN, M)/azure-tts/128;en-US-AriaNeural=Aria (EN, F)/azure-tts/128;en-US-DavisNeural=Davis (EN, M)/azure-tts/128;en-US-AvaNeural=Ava (EN, F)/azure-tts/128;en-US-AndrewNeural=Andrew (EN, M)/azure-tts/128;en-US-EmmaNeural=Emma (EN, F)/azure-tts/128;en-US-BrianNeural=Brian (EN, M)/azure-tts/128;ja-JP-NanamiNeural=Nanami (JA, F)/azure-tts/128;ja-JP-KeitaNeural=Keita (JA, M)/azure-tts/128;ja-JP-AoiNeural=Aoi (JA, F)/azure-tts/128;ja-JP-DaichiNeural=Daichi (JA, M)/azure-tts/128;ja-JP-ShioriNeural=Shiori (JA, F)/azure-tts/128;ko-KR-SunHiNeural=SunHi (KO, F)/azure-tts/128;ko-KR-InJoonNeural=InJoon (KO, M)/azure-tts/128
V|minimax|MiniMax|anthropic|https://api.minimax.io|false|Speech synthesis (TTS)|minimax|waveform|pink|nil|speech-2.8-hd=MiniMax Speech 2.8 HD/minimax/128;speech-2.8-turbo=MiniMax Speech 2.8 Turbo/minimax/128
V|alibaba|Alibaba Bailian|openAI|https://dashscope.aliyuncs.com/compatible-mode|true|Recognition + synthesis|dashscope,maas.aliyuncs.com|mic.and.signal.meter|orange|nil|qwen3-asr-flash=Qwen3 ASR Flash/alibaba/16;cosyvoice-v2=CosyVoice v2/alibaba/128
V|doubao|Doubao (Volcano)|openAI|https://openspeech.bytedance.com|false|Recognition + synthesis|openspeech.bytedance,volcano|mic.and.signal.meter|blue|Enter the API Key from the Volcano Engine new console; with the old console, enter APP ID;Access Token. For recognition, a newly opened account picks Doubao ASR 2.0 (hourly) or (file); for the concurrent edition, add volc.seedasr.sauc.concurrent as a custom model.|bigmodel=Doubao ASR (bigmodel)/doubao/16;volc.seedasr.sauc.duration=Doubao ASR 2.0 (hourly)/doubao/16;volc.seedasr.auc=Doubao ASR 2.0 (file)/doubao/16;zh_female_cancan_uranus_bigtts=灿灿 (通用, 女)/doubao/128;zh_female_vv_uranus_bigtts=Vivi (表现力, 女)/doubao/128;zh_male_liufei_uranus_bigtts=刘飞 (通用, 男)/doubao/128;zh_male_m191_uranus_bigtts=云舟 (清爽, 男)/doubao/128;zh_female_shuangkuaisisi_moon_bigtts=爽快思思 (爽朗, 女)/doubao/128;zh_female_sajiaonvyou_moon_bigtts=撒娇女友 (撒娇, 女)/doubao/128;zh_female_gaolengyujie_moon_bigtts=高冷御姐 (御姐, 女)/doubao/128;multi_female_shuangkuaisisi_moon_bigtts=爽快思思 (多语, 女)/doubao/128
V|xunfei|iFlytek (Xunfei)|openAI|https://iat-api.xfyun.cn|false|Recognition + synthesis|xfyun|mic|indigo|iFlytek needs App ID and API Secret — enter them as "appId;apiKey;apiSecret" in the API Key field.|iat=iFlytek IAT (ASR)/xunfei/16;xiaoyan=讯飞·晓燕 (TTS, 中文女)/xunfei/128;aisjiuxu=讯飞·许久 (TTS, 中文男)/xunfei/128
V|mimo|Xiaomi MiMo|openAI|https://api.xiaomimimo.com|true|Recognition + synthesis|xiaomimimo|mic.and.signal.meter|orange|nil|mimo-v2.5-asr=MiMo ASR v2.5/mimo/16;mimo_default=MiMo 默认 (Auto)/mimo/128;冰糖=冰糖 (中文, 女)/mimo/128;茉莉=茉莉 (中文, 女)/mimo/128;苏打=苏打 (中文, 男)/mimo/128;白桦=白桦 (中文, 男)/mimo/128;Mia=Mia (EN, F)/mimo/128;Chloe=Chloe (EN, F)/mimo/128;Milo=Milo (EN, M)/mimo/128;Dean=Dean (EN, M)/mimo/128
V|fishaudio|Fish Audio|openAI|https://api.fish.audio/compat/v1|false|Recognition + synthesis|fish.audio|fish|teal|Copy a voice ID from the voice library on fish.audio (or from a voice you cloned) and paste it under Add Custom Model of this provider. For free development use fish-audio/s2.1-pro-free.|fish-audio/s2.1-pro-free=Fish S2.1 Pro (Free)/fishaudio/128;fish-audio/s2.1-pro=Fish S2.1 Pro/fishaudio/128;fish-audio/transcribe-1=Fish Transcribe-1 (ASR)/fishaudio/16
"""#
let gotVoice = lines.filter { $0.hasPrefix("V|") }
let expectedLines = expectedVoice.split(separator: "\n").map(String.init)
check("9 voice templates: the 8 in the same order, then [FEAT-261105-02] Fish Audio", gotVoice.map { $0.split(separator: "|")[1] } == ["elevenlabs", "deepgram", "azure-tts", "minimax", "alibaba", "doubao", "xunfei", "mimo", "fishaudio"])
for (i, exp) in expectedLines.enumerated() where i < gotVoice.count {
    let id = exp.split(separator: "|")[1]
    check("snapshot.voice.\(id): every field as before", gotVoice[i] == exp, "\n      got \(gotVoice[i].prefix(300))\n      exp \(exp.prefix(300))")
}
check("snapshot covers every voice template", expectedLines.count == gotVoice.count)

// MARK: [2] integrity
print("\n[2] template data")
check("27 templates ([FEAT-261105-16] + OpenCode)", r["count"] == "27", r["count"] ?? "")
check("ids unique", r["idsUnique"] == "true")
check("every template has an endpoint", r["everyHasEndpoint"] == "true")
check("every base URL parses (https; http only for local servers), no trailing slash", r["badURLs"] == "none", r["badURLs"] ?? "")
check("markers only on voice endpoints", r["markersOnlyOnVoice"] == "true")
check("no two chat endpoints share a base URL", r["chatURLsUnique"] == "true")
check("each voice base URL finds its own template", r["voiceSelfLookup"] == "true")
check("no marker is shared by two voice vendors", r["markersNotShared"] == "none", r["markersNotShared"] ?? "")
check("every vendor with a voice endpoint is in voiceOrder", r["voiceOrderComplete"] == "true")
check("every use settles on an endpoint (Chinese and English UI)", r["everyKindSettles"] == "true")
check("every endpoint can be picked", r["everyEndpointReachable"] == "true")
check("no template for vendors with their own provider type", r["noOwnTypeVendors"] == "true")
check("DeepSeek defaults to OpenAI", r["default.deepseek"] == "openAI https://api.deepseek.com/v1", r["default.deepseek"] ?? "")
check("MiniMax defaults to International Anthropic in either language",
      r["default.minimax.zh"] == "anthropic https://api.minimax.io/anthropic" && r["default.minimax.en"] == "anthropic https://api.minimax.io/anthropic")
check("Kimi: China first in Chinese, International first otherwise",
      r["default.moonshot.zh"] == "openAI https://api.moonshot.cn/v1" && r["default.moonshot.en"] == "openAI https://api.moonshot.ai/v1")
check("Zhipu defaults to BigModel /v4", r["default.zhipu.zh"] == "openAI https://open.bigmodel.cn/api/paas/v4")
check("Qwen defaults to DashScope compatible-mode", r["default.alibaba.zh"] == "openAI https://dashscope.aliyuncs.com/compatible-mode/v1")
check("voice endpoints keep the old voice base URLs",
      r["default.alibaba.voice"] == "openAI https://dashscope.aliyuncs.com/compatible-mode" && r["default.doubao.voice"] == "openAI https://openspeech.bytedance.com")
check("only the local servers need no key", r["noKey"] == "ollama,lmstudio")
check("[FEAT-261104-09] two list sections: cloud, local", r["groups"] == "cloud,local")
check("[FEAT-261104-09] cloud: one fixed order, most used first, voice-only vendors included",
      r["cloud"] == "deepseek,moonshot,zhipu,alibaba,minimax,doubao,stepfun,mimo,siliconflow,groq,mistral,together,fireworks,cerebras,opencode,nvidia,huggingface,modelscope,qianfan,longcat,elevenlabs,fishaudio,deepgram,azure-tts,xunfei", r["cloud"] ?? "")
check("[FEAT-261104-09] local: Ollama and LM Studio", r["local"] == "ollama,lmstudio")
check("a protocol the plan lacks falls back to one it has", r["settle.codingHasNoAnthropic"] == "global coding openAI", r["settle.codingHasNoAnthropic"] ?? "")
check("switching use to voice lands on the voice endpoint", r["settle.useSwitchToVoice"] == "https://api.minimax.io")
check("labels: plan and region named; voice keeps the bare name",
      r["label.zhipuCoding"] == "Zhipu GLM (International site, Coding Plan)" && r["label.voice"] == "MiniMax", "\(r["label.zhipuCoding"] ?? "") / \(r["label.voice"] ?? "")")

print("\n[2b] Fish Audio template and routing  [FEAT-261105-02]")
check("Fish: one voice endpoint, OpenAI type, compat base prefilled, appendV1 off, key page, cloud",
      r["fish.endpoint"] == "1 voice openAI https://api.fish.audio/compat/v1 appendV1=false key=https://fish.audio/app/api-keys/ group=cloud", r["fish.endpoint"] ?? "")
check("Fish: the three model entries and no preset voice id",
      r["fish.entries"] == "fish-audio/s2.1-pro-free,fish-audio/s2.1-pro,fish-audio/transcribe-1", r["fish.entries"] ?? "")
check("factory: the compat base and a bare api.fish.audio (any case) are Fish",
      r["fish.route.compat"] == "fishAudio" && r["fish.route.root"] == "fishAudio" && r["fish.route.upper"] == "fishAudio")
check("factory: OpenAI and look-alike hosts are untouched", r["fish.route.openai"] == "generic" && r["fish.route.lookalike"] == "generic")
check("seeds by URL: a hand-typed api.fish.audio gets the Fish entries, OpenAI none", r["fish.seedsByURL"] == "fishaudio nil", r["fish.seedsByURL"] ?? "")
check("the Fish template does not lock the base URL (an ordinary prefilled template)",
      !templateSrc.contains("lockBaseURL") && !templateSrc.contains("baseURLLocked"))

// MARK: [3] final URLs
print("\n[3] final request URLs")
let expectedURLs = """
U deepseek openAI https://api.deepseek.com/v1/chat/completions
U deepseek anthropic https://api.deepseek.com/anthropic/v1/messages
U moonshot openAI https://api.moonshot.cn/v1/chat/completions
U moonshot anthropic https://api.moonshot.cn/anthropic/v1/messages
U moonshot openAI https://api.moonshot.ai/v1/chat/completions
U moonshot anthropic https://api.moonshot.ai/anthropic/v1/messages
U zhipu openAI https://open.bigmodel.cn/api/paas/v4/chat/completions
U zhipu anthropic https://open.bigmodel.cn/api/anthropic/v1/messages
U zhipu openAI https://open.bigmodel.cn/api/coding/paas/v4/chat/completions
U zhipu openAI https://api.z.ai/api/paas/v4/chat/completions
U zhipu anthropic https://api.z.ai/api/anthropic/v1/messages
U zhipu openAI https://api.z.ai/api/coding/paas/v4/chat/completions
U alibaba openAI https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions
U alibaba anthropic https://dashscope.aliyuncs.com/apps/anthropic/v1/messages
U alibaba openAI https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions
U alibaba anthropic https://dashscope-intl.aliyuncs.com/apps/anthropic/v1/messages
U alibaba openAI https://coding.dashscope.aliyuncs.com/v1/chat/completions
U alibaba openAI https://coding-intl.dashscope.aliyuncs.com/v1/chat/completions
U minimax anthropic https://api.minimax.io/anthropic/v1/messages
U minimax openAI https://api.minimax.io/v1/chat/completions
U minimax anthropic https://api.minimaxi.com/anthropic/v1/messages
U minimax openAI https://api.minimaxi.com/v1/chat/completions
U doubao openAI https://ark.cn-beijing.volces.com/api/v3/chat/completions
U doubao openAI https://ark.cn-beijing.volces.com/api/coding/v3/chat/completions
U stepfun openAI https://api.stepfun.com/v1/chat/completions
U stepfun openAI https://api.stepfun.com/step_plan/v1/chat/completions
U stepfun openAI https://api.stepfun.ai/v1/chat/completions
U stepfun openAI https://api.stepfun.ai/step_plan/v1/chat/completions
U mimo openAI https://api.xiaomimimo.com/v1/chat/completions
U mimo openAI https://token-plan-cn.xiaomimimo.com/v1/chat/completions
U longcat openAI https://api.longcat.chat/openai/v1/chat/completions
U longcat anthropic https://api.longcat.chat/anthropic/v1/messages
U qianfan openAI https://qianfan.baidubce.com/v2/chat/completions
U siliconflow openAI https://api.siliconflow.cn/v1/chat/completions
U siliconflow openAI https://api.siliconflow.com/v1/chat/completions
U opencode openAI https://opencode.ai/zen/v1/chat/completions
U opencode openAI https://opencode.ai/zen/go/v1/chat/completions
U modelscope openAI https://api-inference.modelscope.cn/v1/chat/completions
U groq openAI https://api.groq.com/openai/v1/chat/completions
U mistral openAI https://api.mistral.ai/v1/chat/completions
U together openAI https://api.together.xyz/v1/chat/completions
U fireworks openAI https://api.fireworks.ai/inference/v1/chat/completions
U cerebras openAI https://api.cerebras.ai/v1/chat/completions
U nvidia openAI https://integrate.api.nvidia.com/v1/chat/completions
U huggingface openAI https://router.huggingface.co/v1/chat/completions
U ollama openAI http://localhost:11434/v1/chat/completions
U lmstudio openAI http://localhost:1234/v1/chat/completions
""".split(separator: "\n").map(String.init)
let gotURLs = lines.filter { $0.hasPrefix("U ") }
check("one final URL per chat endpoint (\(expectedURLs.count))", gotURLs.count == expectedURLs.count, "\(gotURLs.count)")
// Compared as sets: the list order is the template order, checked in [2].
let gotURLSet = Set(gotURLs)
for e in expectedURLs { check(e.dropFirst(2).description, gotURLSet.contains(e), "missing") }
check("no unexpected final URL", gotURLSet.subtracting(expectedURLs).isEmpty, gotURLSet.subtracting(expectedURLs).sorted().joined(separator: "; "))
let models = lines.filter { $0.hasPrefix("M ") }
check("no request or /models URL has /v1/v1 or //", !(gotURLs + models).contains { $0.contains("/v1/v1") || $0.replacingOccurrences(of: "://", with: "").contains("//") })
check("Zhipu /v4 models list has no /v1", models.contains("M zhipu https://open.bigmodel.cn/api/paas/v4/models"))
check("Ark /v3 and Qianfan /v2 models lists have no /v1",
      models.contains("M doubao https://ark.cn-beijing.volces.com/api/v3/models") && models.contains("M qianfan https://qianfan.baidubce.com/v2/models"))

// MARK: [4] isDashScope
print("\n[4] isDashScope")
check("template flag == URL rule on every template endpoint (existing instances unchanged)", r["dash.agreesOnTemplates"] == "yes", r["dash.agreesOnTemplates"] ?? "")
check("a template flag wins over the URL (true)", r["dash.flagWinsTrue"] == "true")
check("a template flag wins over the URL (false)", r["dash.flagWinsFalse"] == "false")
check("hand-made URLs keep the URL rule (workspace domain, dashscope)", r["dash.handMadeWorkspace"] == "true" && r["dash.handMadeDashscope"] == "true")
check("OpenAI, nil and blank are not DashScope", r["dash.openai"] == "false" && r["dash.nil"] == "false")
check("cache_control and the thinking list read the new resolver",
      openAISrc.contains("ProviderEndpointTraits.isDashScope(baseURL: customBaseURL)")
      && source("Providers/Thinking/ThinkingRuleResolver.swift").contains("isDashScope: ProviderEndpointTraits.isDashScope(baseURL: base),"))

// MARK: [5] voice visibility
print("\n[5] voice routing of chat endpoints (= the same URL typed by hand)")
let expectedRoutes = """
W deepseek openAI https://api.deepseek.com/v1 route=generic seeds=nil
W deepseek anthropic https://api.deepseek.com/anthropic route=none seeds=nil
W moonshot openAI https://api.moonshot.cn/v1 route=generic seeds=nil
W moonshot anthropic https://api.moonshot.cn/anthropic route=none seeds=nil
W moonshot openAI https://api.moonshot.ai/v1 route=generic seeds=nil
W moonshot anthropic https://api.moonshot.ai/anthropic route=none seeds=nil
W zhipu openAI https://open.bigmodel.cn/api/paas/v4 route=zhipu seeds=nil
W zhipu anthropic https://open.bigmodel.cn/api/anthropic route=none seeds=nil
W zhipu openAI https://open.bigmodel.cn/api/coding/paas/v4 route=zhipu seeds=nil
W zhipu openAI https://api.z.ai/api/paas/v4 route=zhipu seeds=nil
W zhipu anthropic https://api.z.ai/api/anthropic route=none seeds=nil
W zhipu openAI https://api.z.ai/api/coding/paas/v4 route=zhipu seeds=nil
W alibaba openAI https://dashscope.aliyuncs.com/compatible-mode/v1 route=alibaba seeds=alibaba
W alibaba anthropic https://dashscope.aliyuncs.com/apps/anthropic route=none seeds=alibaba
W alibaba openAI https://dashscope-intl.aliyuncs.com/compatible-mode/v1 route=alibaba seeds=alibaba
W alibaba anthropic https://dashscope-intl.aliyuncs.com/apps/anthropic route=none seeds=alibaba
W alibaba openAI https://coding.dashscope.aliyuncs.com/v1 route=alibaba seeds=alibaba
W alibaba openAI https://coding-intl.dashscope.aliyuncs.com/v1 route=alibaba seeds=alibaba
W minimax anthropic https://api.minimax.io/anthropic route=minimax seeds=minimax
W minimax openAI https://api.minimax.io/v1 route=minimax seeds=minimax
W minimax anthropic https://api.minimaxi.com/anthropic route=minimax seeds=minimax
W minimax openAI https://api.minimaxi.com/v1 route=minimax seeds=minimax
W doubao openAI https://ark.cn-beijing.volces.com/api/v3 route=generic seeds=nil
W doubao openAI https://ark.cn-beijing.volces.com/api/coding/v3 route=generic seeds=nil
W stepfun openAI https://api.stepfun.com/v1 route=generic seeds=nil
W stepfun openAI https://api.stepfun.com/step_plan/v1 route=generic seeds=nil
W stepfun openAI https://api.stepfun.ai/v1 route=generic seeds=nil
W stepfun openAI https://api.stepfun.ai/step_plan/v1 route=generic seeds=nil
W mimo openAI https://api.xiaomimimo.com/v1 route=mimo seeds=mimo
W mimo openAI https://token-plan-cn.xiaomimimo.com/v1 route=mimo seeds=mimo
W longcat openAI https://api.longcat.chat/openai/v1 route=generic seeds=nil
W longcat anthropic https://api.longcat.chat/anthropic route=none seeds=nil
W qianfan openAI https://qianfan.baidubce.com/v2 route=generic seeds=nil
W siliconflow openAI https://api.siliconflow.cn/v1 route=generic seeds=nil
W siliconflow openAI https://api.siliconflow.com/v1 route=generic seeds=nil
W opencode openAI https://opencode.ai/zen/v1 route=generic seeds=nil
W opencode openAI https://opencode.ai/zen/go/v1 route=generic seeds=nil
W modelscope openAI https://api-inference.modelscope.cn/v1 route=generic seeds=nil
W groq openAI https://api.groq.com/openai/v1 route=groq seeds=nil
W mistral openAI https://api.mistral.ai/v1 route=generic seeds=nil
W together openAI https://api.together.xyz/v1 route=generic seeds=nil
W fireworks openAI https://api.fireworks.ai/inference/v1 route=generic seeds=nil
W cerebras openAI https://api.cerebras.ai/v1 route=generic seeds=nil
W nvidia openAI https://integrate.api.nvidia.com/v1 route=generic seeds=nil
W huggingface openAI https://router.huggingface.co/v1 route=generic seeds=nil
W ollama openAI http://localhost:11434/v1 route=generic seeds=nil
W lmstudio openAI http://localhost:1234/v1 route=generic seeds=nil
""".split(separator: "\n").map(String.init)
let gotRoutes = lines.filter { $0.hasPrefix("W ") }
check("one route per chat endpoint", gotRoutes.count == expectedRoutes.count)
let gotRouteSet = Set(gotRoutes)
for e in expectedRoutes { check(String(e.dropFirst(2)), gotRouteSet.contains(e), "missing") }
check("no unexpected route", gotRouteSet.subtracting(expectedRoutes).isEmpty, gotRouteSet.subtracting(expectedRoutes).sorted().joined(separator: "; "))
check("Volcano Ark chat is not taken for Doubao voice", !gotRoutes.contains { $0.contains("volces") && $0.contains("route=doubao") })
check("the voice lookups themselves are untouched",
      factorySrc.contains("        case .anthropic:\n            return normalizedBase.contains(\"minimax\")")
      && factorySrc.contains("if normalizedBase.contains(\"minimax\") { return .minimax }")
      && templateSrc.contains("return all.first { tpl in tpl.baseURLMarkers.contains { base.contains($0) } }"))

// MARK: [8] key guides and OpenCode
print("\n[8] key guides and OpenCode  [FEAT-261105-16]")
check("every cloud template has a guide sentence (en / zh-Hans / zh-Hant) and an https key page; site keys are real regions; every endpoint resolves a page",
      r["guide.problems"] == "none", r["guide.problems"] ?? "")
check("25 cloud templates have a guide, the 2 local servers none", r["guide.count"] == "25", r["guide.count"] ?? "")
check("the key page follows the chosen site (every two-site vendor)", !(r["guide.siteSwitch"] ?? "").split(separator: ",").contains { !$0.hasPrefix("OK ") }
      && (r["guide.siteSwitch"] ?? "").components(separatedBy: "OK ").count - 1 == 6, r["guide.siteSwitch"] ?? "")
check("Kimi: China and International pages",
      r["guide.moonshot"] == "https://platform.kimi.com/console/api-keys https://platform.kimi.ai/console/api-keys", r["guide.moonshot"] ?? "")
check("SiliconFlow: China and International pages (new International endpoint)",
      r["guide.siliconflow"] == "https://cloud.siliconflow.cn/account/ak https://cloud.siliconflow.com/account/ak", r["guide.siliconflow"] ?? "")
check("Doubao: chat key from Ark, voice key from the speech console",
      r["guide.doubaoVoice"] == "https://ark.volcengine.com/region:cn-beijing/apikey https://console.volcengine.com/speech/new", r["guide.doubaoVoice"] ?? "")
check("OpenCode: the key page follows the plan; the guide page is the sign-in",
      r["guide.opencode"] == "https://opencode.ai/zen https://opencode.ai/go https://opencode.ai/auth", r["guide.opencode"] ?? "")
check("OpenCode: one row, plans Zen and Go", r["oc.plans"] == "Zen,Go", r["oc.plans"] ?? "")
check("OpenCode: OpenAI protocol only, /v1 not appended (URL has it)", r["oc.protocols"] == "openAI appendV1=false,openAI appendV1=false", r["oc.protocols"] ?? "")
check("OpenCode: labels OpenCode / OpenCode (Go)", r["oc.labels"] == "OpenCode,OpenCode (Go)", r["oc.labels"] ?? "")
check("OpenCode: defaults to Zen", r["oc.default"] == "openAI https://opencode.ai/zen/v1", r["oc.default"] ?? "")
check("OpenCode: both template instances are in the OpenCode channel (x-opencode-session), by the shipping rule",
      r["oc.channel"] == "true,true", r["oc.channel"] ?? "")
check("no other template endpoint lands in the OpenCode channel", r["oc.channelOthers"] == "false")
check("OpenCode final URLs: /zen/v1 and /zen/go/v1 chat completions, never /v1/v1",
      gotURLs.contains("U opencode openAI https://opencode.ai/zen/v1/chat/completions")
      && gotURLs.contains("U opencode openAI https://opencode.ai/zen/go/v1/chat/completions")
      && models.contains("M opencode https://opencode.ai/zen/go/v1/models"))
check("no header logic of its own: the template only fills the form", !templateSrc.contains("x-opencode-session"))
check("the configure page shows the guide sentence above the key link",
      source("Views/Providers/AddProviderView.swift").contains("if let guide = activeTemplate?.keyGuide {\n                            Text(guide.text)"))

// MARK: [6] JSON
print("\n[6] JSON export")
let jsonPath = repo.appendingPathComponent("src/shared/provider-templates/ProviderTemplates.json")
let exported = lines.first { $0.hasPrefix("JSON ") }.flatMap { Data(base64Encoded: String($0.dropFirst(5))) }
check("export produced", exported != nil)
if let exported {
    let text = String(decoding: exported, as: UTF8.self) + "\n"
    if CommandLine.arguments.contains("--write") {
        try? FileManager.default.createDirectory(at: jsonPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: jsonPath, atomically: true, encoding: .utf8)
        print("  ✍️  wrote \(jsonPath.path)")
    }
    let onDisk = (try? String(contentsOf: jsonPath, encoding: .utf8)) ?? ""
    check("src/shared/provider-templates/ProviderTemplates.json matches the Swift data", onDisk == text)
    if let arr = try? JSONSerialization.jsonObject(with: exported) as? [[String: Any]] {
        let eps = arr.flatMap { ($0["endpoints"] as? [[String: Any]]) ?? [] }
        check("every endpoint exports kind, providerType, baseURL, appendV1, markers, plan, label",
              eps.allSatisfy { e in ["kind", "providerType", "baseURL", "appendV1", "baseURLMarkers", "plan", "label", "isDashScope"].allSatisfy { e[$0] != nil } })
        check("voice mock models export id, name and modality",
              eps.filter { $0["kind"] as? String == "voice" }.allSatisfy { (($0["mockModels"] as? [[String: Any]]) ?? []).allSatisfy { $0["modality"] != nil } })
    }
}

// MARK: [7] source guards
print("\n[7] source guards")
let fm = FileManager.default
var users: [String] = []
if let e = fm.enumerator(at: ios, includingPropertiesForKeys: nil) {
    for case let u as URL in e where u.pathExtension == "swift" && !u.path.contains("/MinisTests/") && !u.path.contains("/build/") {
        let t = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        if t.range(of: #"\bProviderTemplate\.(all|Selection|Kind|Group|Region|Plan|Endpoint|regionTitle|planTitle|protocolTitle|kindTitle)"#, options: .regularExpression) != nil
            || t.contains("ProviderEndpointTraits.") {
            users.append(String(u.path.dropFirst(ios.path.count + 1)))
        }
    }
}
check("templates are read only by Add Provider and the DashScope resolver (no path rewrites an existing instance)",
      Set(users) == ["Providers/Voice/VoiceProviderTemplate.swift", "Views/Providers/AddProviderView.swift",
                     "Providers/OpenAI/OpenAIProvider.swift", "Providers/Thinking/ThinkingRuleResolver.swift"], users.sorted().joined(separator: ", "))
let store = source("Providers/ProviderConfigStore.swift")
check("the store's voice seeding and launch merge still use the voice view only",
      store.contains("} else if !VoiceProviderTemplate.mockEntries(for: instance).isEmpty {")
      && store.contains("guard let tpl = VoiceProviderTemplate.template(forBaseURL: instance.effectiveCustomBaseURL) else { continue }")
      && !store.contains("ProviderTemplate.all"))
let add = source("Views/Providers/AddProviderView.swift")
check("a template only fills the add form (type, base URL, /v1, label)",
      add.contains("selectedType = endpoint.providerType\n        customBaseURLInput = endpoint.baseURL\n        appendV1SuffixInput = endpoint.appendV1"))
check("local servers hide the key field; the key link follows the endpoint",
      add.contains("if !templateNeedsNoKey {") && add.contains("template.keyApplyURL(for: endpoint)"))
// [FEAT-261104-09] No per-country sections and no language-dependent order.
check("the list is the template groups in their fixed order, one row per vendor",
      add.contains("ForEach(ProviderTemplate.Group.allCases, id: \\.self) { group in")
      && add.contains("let rows = ProviderTemplate.all.filter { $0.group == group }")
      && !add.contains("voiceProviderSection") && !add.contains(".domestic") && !add.contains(".overseas"))
check("the UI language picks only a default region, not the list order",
      add.components(separatedBy: "prefersChinese").count - 1 == 3
      && add.contains("settle(nil, kind: kind, preferChina: Self.prefersChinese)"))
check("a voice-only row keeps its capability line", add.contains("if !t.kinds.contains(.chat) { return t.voiceTemplate?.capability ?? \"\" }"))
check("the region picker stays in the configure step",
      add.contains("Picker(AppLocalized(\"Region\", comment: \"Provider template picker\")"))
let catalog = source("Localizable.xcstrings")
func zhHans(_ key: String) -> String? {
    guard let data = catalog.data(using: .utf8),
          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let s = o["strings"] as? [String: Any], let e = s[key] as? [String: Any],
          let l = e["localizations"] as? [String: Any], let z = l["zh-Hans"] as? [String: Any],
          let u = z["stringUnit"] as? [String: Any] else { return nil }
    return u["value"] as? String
}
// The four voice vendor names kept their existing (English) catalog entries.
let keptNames: Set<String> = ["Alibaba Bailian", "Doubao (Volcano)", "Xiaomi MiMo", "iFlytek (Xunfei)"]
let nameRE = try! NSRegularExpression(pattern: #"name: "([^"]+)", nameZh: "([^"]+)""#)
let names: [(String, String)] = nameRE.matches(in: templateSrc, range: NSRange(templateSrc.startIndex..., in: templateSrc)).map { m in
    (String(templateSrc[Range(m.range(at: 1), in: templateSrc)!]), String(templateSrc[Range(m.range(at: 2), in: templateSrc)!]))
}
check("27 names in the data", names.count == 27)
for (en, zh) in names where en != zh && !keptNames.contains(en) {
    check("“\(en)” is “\(zh)” in Chinese", zhHans(en) == zh, zhHans(en) ?? "missing")
}
let newKeys = ["Chat and agents", "Mainland China site", "International site", "Cloud Providers", "Pay as you go", "Coding Plan", "Token Plan", "OpenAI-compatible",
               "Anthropic-compatible", "Local Servers", "No API key needed",
               "Use", "Plan", "Protocol", "Get an API Key",
               "The provider type and base URL are prefilled; region, plan and protocol can be changed on the next screen.",
               "Copy a voice ID from the voice library on fish.audio (or from a voice you cloned) and paste it under Add Custom Model of this provider. For free development use fish-audio/s2.1-pro-free."]
func catalogValue(_ key: String, _ lang: String) -> String? {
    guard let data = catalog.data(using: .utf8),
          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let s = o["strings"] as? [String: Any], let e = s[key] as? [String: Any],
          let l = e["localizations"] as? [String: Any], let z = l[lang] as? [String: Any],
          let u = z["stringUnit"] as? [String: Any] else { return nil }
    return u["value"] as? String
}
let guideRE = try! NSRegularExpression(pattern: #"en: ("(?:[^"\\]|\\.)*"),\n\s+zh: ("(?:[^"\\]|\\.)*"),\n\s+zhHant: ("(?:[^"\\]|\\.)*")\)"#)
let guideTexts: [[String]] = guideRE.matches(in: templateSrc, range: NSRange(templateSrc.startIndex..., in: templateSrc)).map { m in
    (1...3).map { i in try! JSONSerialization.jsonObject(with: Data(templateSrc[Range(m.range(at: i), in: templateSrc)!].utf8), options: .fragmentsAllowed) as! String }
}
check("25 guide sentences in the data", guideTexts.count == 25, "\(guideTexts.count)")
let badGuideL10n = guideTexts.filter { catalogValue($0[0], "zh-Hans") != $0[1] || catalogValue($0[0], "zh-Hant") != $0[2] }
check("every guide sentence is in the catalog: zh-Hans and zh-Hant as in the data", badGuideL10n.isEmpty,
      badGuideL10n.map { $0[0] }.joined(separator: " | "))
let ocNote = "Some models (Claude, GPT and others) use other OpenCode interfaces; a few models in the list may not work for chat."
check("the OpenCode note has zh-Hans and zh-Hant", catalogValue(ocNote, "zh-Hans") != nil && catalogValue(ocNote, "zh-Hant") != nil)
check("new UI strings have Chinese", newKeys.allSatisfy { zhHans($0) != nil }, newKeys.filter { zhHans($0) == nil }.joined(separator: ", "))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
