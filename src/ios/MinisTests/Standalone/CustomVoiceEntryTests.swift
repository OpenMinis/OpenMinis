// Tests for [FEAT-261105-05]: the "Add Custom Voice" entry on the Voice
// Services page and the voice mode of AddCustomModelSheet.
//
//   [1] which providers get the entry (CustomVoiceEntryPolicy, compiled from
//       the shipping source together with the vendor routing it uses)
//   [2] the hint text is the FEAT-261104-04 / FEAT-261105-02 text, unchanged
//   [3] every voice id example is one the vendor's own id rules accept
//   [4] voice mode saves the same entry shape: Audio output on, the rest off
//   [5] Add Custom Model (voiceMode = false) is unchanged: its form and its
//       addModel() are byte-identical to f6b7d3b16, the last commit before
//       this change
//
// Standalone: `swift CustomVoiceEntryTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repo = ios.deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func block(_ s: String, _ name: String) -> String {
    guard let a = s.range(of: "// BEGIN \(name)"), let b = s.range(of: "// END \(name)") else { return "" }
    return String(s[a.lowerBound..<b.lowerBound])
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String], cwd: URL? = nil) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    if let cwd { p.currentDirectoryURL = cwd }
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let factory = source("Providers/Voice/VoiceProviderFactory.swift")
let template = source("Providers/Voice/VoiceProviderTemplate.swift")
let vendors = source("Providers/Voice/VoiceProvider+Vendors.swift")
let sheetFile = source("Views/Providers/ProviderInstanceDetailView.swift")
let shadowFile = source("Views/Providers/ShadowVoiceProviderDetailView.swift")
let blocks = [block(template, "BailianEndpoint"), block(factory, "OpenAICompatibleVoiceVendor"),
              block(factory, "CustomVoiceEntryPolicy"), block(vendors, "CustomVoiceProtocols")]
check("shipping source blocks found", blocks.allSatisfy { !$0.isEmpty })

// MARK: - run the real policy

let stubs = #"""
import Foundation
func AppLocalized(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String { String(localized: key) }
enum VoiceProviderFactory {}
"""#
let main = #"""
import Foundation
typealias V = OpenAICompatibleVoiceVendor
func vendorOf(_ base: String, openAI: Bool = true, anthropic: Bool = false) -> V? {
    CustomVoiceEntryPolicy.vendor(isOpenAIFamily: openAI, isAnthropic: anthropic, normalizedBase: base.lowercased())
}
func offers(_ base: String, openAI: Bool = true, anthropic: Bool = false) -> Bool {
    CustomVoiceEntryPolicy.offersCustomVoice(vendorOf(base, openAI: openAI, anthropic: anthropic))
}
print("R offer.fish=\(offers("https://api.fish.audio/compat/v1"))")
print("R offer.elevenlabs=\(offers("https://api.elevenlabs.io"))")
print("R offer.minimax.openai=\(offers("https://api.minimax.io/v1"))")
print("R offer.minimax.anthropic=\(offers("https://api.minimax.io/anthropic", openAI: false, anthropic: true))")
print("R offer.doubao=\(offers("https://openspeech.bytedance.com"))")
print("R offer.alibaba=\(offers("https://dashscope.aliyuncs.com/compatible-mode"))")
print("R offer.zhipu=\(offers("https://open.bigmodel.cn/api/paas/v4"))")
print("R offer.xunfei=\(offers("https://iat-api.xfyun.cn"))")
print("R offer.deepgram=\(offers("https://api.deepgram.com"))")
print("R offer.azure=\(offers("https://eastasia.tts.speech.microsoft.com"))")
print("R offer.groq=\(offers("https://api.groq.com/openai/v1"))")
print("R offer.mimo=\(offers("https://api.xiaomimimo.com"))")
print("R offer.openai=\(offers("https://api.openai.com/v1"))")
print("R offer.anthropicPlain=\(offers("https://api.anthropic.com", openAI: false, anthropic: true))")
print("R offer.gemini=\(offers("https://generativelanguage.googleapis.com", openAI: false, anthropic: false))")
for v in [V.fishAudio, .elevenLabs, .minimax, .doubao, .alibaba, .zhipu, .xunfei, .deepgram] {
    print("H \(v)=\(CustomVoiceEntryPolicy.hint(for: v) ?? "nil")")
    print("P \(v)=\(CustomVoiceEntryPolicy.placeholder(for: v) ?? "nil")")
}
let ph = { (v: V) in CustomVoiceEntryPolicy.placeholder(for: v)! }
print("R ex.fish=\(!CustomVoiceProtocols.fishIsModelId(ph(.fishAudio)))")
print("R ex.minimax=\(CustomVoiceProtocols.miniMaxVoiceIdLooksValid(ph(.minimax)) && !CustomVoiceProtocols.miniMaxIsModelId(ph(.minimax)))")
print("R ex.doubao=\(CustomVoiceProtocols.doubaoIsClonedSpeaker(ph(.doubao)))")
print("R ex.alibaba=\(CustomVoiceProtocols.alibabaCloneTargetModel(voiceId: ph(.alibaba)) ?? "nil")")
print("R ex.xunfei=\(CustomVoiceProtocols.xunfeiClone(ph(.xunfei)).map { "\($0.vcn) \($0.resId)" } ?? "nil")")
let f = CustomVoiceEntryPolicy.voiceFlags
print("R flags=\([f.imageInput, f.pdfInput, f.audioInput, f.videoInput, f.imageOutput, f.audioOutput])")
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cventry-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
var files: [String] = []
for (name, text) in [("main.swift", main), ("stubs.swift", stubs), ("blocks.swift", "import Foundation\nimport CryptoKit\n" + blocks.joined(separator: "\n"))] {
    let u = tmp.appendingPathComponent(name); try? text.write(to: u, atomically: true, encoding: .utf8); files.append(u.path)
}
let bin = tmp.appendingPathComponent("bin").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc"] + files + ["-o", bin])
check("the real policy and routing compile standalone", cc == 0, String(ccOut.prefix(2000)))
let out = cc == 0 ? run(bin, []).1 : ""
var r: [String: String] = [:], hints: [String: String] = [:], places: [String: String] = [:]
for l in out.split(separator: "\n").map(String.init) {
    let kv = l.dropFirst(2).split(separator: "=", maxSplits: 1).map(String.init)
    guard kv.count == 2 else { continue }
    if l.hasPrefix("R ") { r[kv[0]] = kv[1] } else if l.hasPrefix("H ") { hints[kv[0]] = kv[1] } else if l.hasPrefix("P ") { places[kv[0]] = kv[1] }
}

print("[1] who gets Add Custom Voice")
for v in ["fish", "elevenlabs", "minimax.openai", "minimax.anthropic", "doubao", "alibaba", "zhipu", "xunfei"] {
    check("shown: \(v)", r["offer.\(v)"] == "true", r["offer.\(v)"] ?? "-")
}
for v in ["deepgram", "azure", "groq", "mimo", "openai", "anthropicPlain", "gemini"] {
    check("not shown: \(v)", r["offer.\(v)"] == "false", r["offer.\(v)"] ?? "-")
}
check("the entry follows the hint (one rule)", factory.contains("hint(for: vendor) != nil"))
check("the System provider has no Voice Services instance page, so it never shows the entry",
      !shadowFile.contains("SystemVoiceProvider"))

print("[2] hint text unchanged")
let expectedHints = [
    "elevenLabs": "Custom voice: paste the voice_id from Voices on elevenlabs.io and turn on Audio output.",
    "minimax": "Custom voice: enter the voice_id you chose when cloning the voice and turn on Audio output.",
    "doubao": "Custom voice: enter the cloned voice ID (it starts with S_) and turn on Audio output.",
    "alibaba": "Custom voice: enter the voice_id returned when the voice was created (model-prefix-ID) and turn on Audio output. It is read with the model it was created for.",
    "zhipu": "Custom voice: enter the voice returned by voice cloning and turn on Audio output.",
    "xunfei": "Custom voice: enter x5_clone:<res_id> (standard) or x6_clone:<res_id> (multi-style) and turn on Audio output.",
    "fishAudio": "Custom voice: paste a Fish voice ID (copy it from the voice library on fish.audio, or from a voice you cloned) and turn on Audio output. Free model: fish-audio/s2.1-pro-free.",
    "deepgram": "nil",
]
for (v, text) in expectedHints { check("hint \(v)", hints[v] == text, hints[v] ?? "-") }
check("Add Custom Model reads the same hint", sheetFile.contains("CustomVoiceEntryPolicy.hint(for: voiceVendor)"))
check("the Voice Services footer reads the same hint", shadowFile.contains("CustomVoiceEntryPolicy.hint(for: customVoiceVendor)"))
check("one copy of each hint in the app source",
      !sheetFile.contains("Custom voice: paste the voice_id from Voices on elevenlabs.io"))

print("[3] voice id examples")
check("Fish: the docs' example voice id", places["fishAudio"] == "9a9cf47702da476aa4629e2506d4a857")
check("ElevenLabs: Rachel, the template's voice", places["elevenLabs"] == "21m00Tcm4TlvDq8ikWAM"
      && template.contains("21m00Tcm4TlvDq8ikWAM"))
check("Zhipu: no documented id shape, no example", places["zhipu"] == "nil")
check("Deepgram: no entry, no example", places["deepgram"] == "nil")
check("Fish example is not taken for a model name", r["ex.fish"] == "true")
check("MiniMax example passes the voice_id rules", r["ex.minimax"] == "true")
check("Doubao example is a cloned speaker (S_)", r["ex.doubao"] == "true")
check("Alibaba example resolves to its target model", r["ex.alibaba"] == "cosyvoice-v3-plus", r["ex.alibaba"] ?? "-")
check("iFlytek example is a clone entry", r["ex.xunfei"] == "x5_clone <res_id>", r["ex.xunfei"] ?? "-")

print("[4] voice mode saves the same entry shape")
check("voice flags: audio output only", r["flags"] == "[false, false, false, false, false, true]", r["flags"] ?? "-")
let voiceBody = between(sheetFile, "    private var voiceBody: some View {", "    private var modelBody: some View {") ?? ""
check("voice form saves through addModel()", voiceBody.contains("Button(\"Add\") { addModel() }"))
check("voice form sets every modality flag from voiceFlags",
      ["imageInput", "pdfInput", "audioInput", "videoInput", "imageOutput", "audioOutput"]
        .allSatisfy { voiceBody.contains("\($0) = f.\($0)") })
check("voice form leaves context window and thinking at their defaults",
      !voiceBody.contains("contextWindowText =") && !voiceBody.contains("supportsThinking ="))
check("Test Voice never saves (Quick Test on an unsaved copy)",
      voiceBody.contains("auditionEntry = makeAuditionEntry()") && !voiceBody.contains("makeAuditionEntry().map { store.addEntry")
      && !(between(voiceBody, "private func makeAuditionEntry()", "}\n\n") ?? "").contains("addEntry"))

print("[5] Add Custom Model unchanged")
let (gs, old) = run("/usr/bin/git", ["show", "f6b7d3b16:src/ios/Views/Providers/ProviderInstanceDetailView.swift"], cwd: repo)
check("baseline f6b7d3b16 readable", gs == 0)
let oldForm = between(old, "    var body: some View {\n        NavigationStack {", "    private func initializeModalityFromProvider()") ?? "old"
let newForm = between(sheetFile, "    private var modelBody: some View {\n        NavigationStack {", "    private func initializeModalityFromProvider()") ?? "new"
check("the model form is byte-identical to before", oldForm.dropFirst("    var body: some View {".count) == newForm.dropFirst("    private var modelBody: some View {".count))
let oldAdd = between(old, "    private func addModel() {", "\n    }\n}") ?? "old"
let newAdd = between(sheetFile, "    private func addModel() {", "\n    }\n}") ?? "new"
check("addModel() is byte-identical to before", oldAdd == newAdd)
check("voiceMode defaults to false, so every existing caller is Add Custom Model",
      sheetFile.contains("    var voiceMode: Bool = false") && sheetFile.contains("if voiceMode { voiceBody } else { modelBody }"))
check("existing callers unchanged", sheetFile.contains("AddCustomModelSheet(instanceId: instance.id)")
      && source("Views/Providers/OnboardingModelSelectionView.swift").contains("AddCustomModelSheet(instanceId: target.instanceId)"))
check("Voice Services opens the voice form", shadowFile.contains("AddCustomModelSheet(instanceId: instanceId, voiceMode: true)"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
