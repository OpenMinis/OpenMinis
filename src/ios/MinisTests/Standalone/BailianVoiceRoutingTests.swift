// Tests for [FIX-261103-12] (OpenMinis#520): a Bailian per-workspace domain
// (`{WorkspaceId}.cn-beijing.maas.aliyuncs.com`) is Alibaba Bailian, like
// `dashscope.aliyuncs.com`. Before, only "dashscope" was matched, so the voice
// factory fell through to the generic provider (bare base64 → 400, and a
// /v1/audio/transcriptions path compatible-mode does not have → 404).
//
// Compiles the real BailianEndpoint and OpenAICompatibleVoiceVendor blocks.
// Standalone: `swift BailianVoiceRoutingTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func block(_ s: String, _ name: String) -> String {
    guard let a = s.range(of: "// BEGIN \(name)"), let b = s.range(of: "// END \(name)") else { return "" }
    return String(s[a.lowerBound..<b.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let template = source("Providers/Voice/VoiceProviderTemplate.swift")
let factory = source("Providers/Voice/VoiceProviderFactory.swift")
let endpoint = block(template, "BailianEndpoint")
let vendor = block(factory, "OpenAICompatibleVoiceVendor")
check("blocks found", !endpoint.isEmpty && !vendor.isEmpty)

let harness = "import Foundation\nenum VoiceProviderFactory {}\n" + endpoint + "\n" + vendor + #"""

var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "FAIL \(l)"); if !ok { fails += 1 } }
// make(for:) lowercases the custom base URL before routing.
func route(_ base: String) -> OpenAICompatibleVoiceVendor {
    VoiceProviderFactory.openAICompatibleVendor(normalizedBase: base.lowercased())
}
let workspace = "https://llm-0123456789abcdef.cn-beijing.maas.aliyuncs.com/compatible-mode"
let dashscope = "https://dashscope.aliyuncs.com/compatible-mode"

print("[1] voice routing")
CHECK("Bailian workspace domain → Alibaba", route(workspace) == .alibaba)
CHECK("dashscope.aliyuncs.com → Alibaba", route(dashscope) == .alibaba)
CHECK("…with /v1, upper case, intl dashscope", route("https://DashScope-intl.aliyuncs.com/compatible-mode/v1") == .alibaba
      && route(workspace.uppercased() + "/v1") == .alibaba)
CHECK("api.openai.com stays generic", route("https://api.openai.com") == .generic)
CHECK("an unrelated relay stays generic", route("https://relay.example.com/v1") == .generic)
CHECK("no custom base stays generic", route("") == .generic)
CHECK("another aliyuncs service is not Bailian", route("https://oss-cn-beijing.aliyuncs.com") == .generic)
CHECK("the other vendors keep their routes",
      route("https://api.groq.com/openai") == .groq && route("https://api.minimax.io") == .minimax
      && route("https://openspeech.bytedance.com") == .doubao && route("https://iat-api.xfyun.cn") == .xunfei
      && route("https://api.xiaomimimo.com") == .mimo && route("https://api.elevenlabs.io") == .elevenLabs
      && route("https://eastasia.tts.speech.microsoft.com") == .azureTTS && route("https://api.deepgram.com") == .deepgram)

print("[2] the shared predicate")
CHECK("matches both Bailian hosts", BailianEndpoint.matches(workspace) && BailianEndpoint.matches(dashscope))
CHECK("nil and empty are not Bailian", !BailianEndpoint.matches(nil) && !BailianEndpoint.matches(""))
CHECK("OpenAI is not Bailian", !BailianEndpoint.matches("https://api.openai.com/v1"))
exit(fails == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("bailian-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("the real blocks compile standalone", cc == 0)
if cc != 0 { print(ccOut.prefix(1500)) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("routing checks all pass", status == 0 && !out.contains("FAIL "))
}

print("[3] every place that special-cases Bailian uses the shared predicate")
check("make(for:) routes through openAICompatibleVendor",
      factory.contains("switch Self.openAICompatibleVendor(normalizedBase: normalizedBase) {"))
check("the default Bailian base URL is unchanged",
      factory.contains("baseURL: custom ?? \"https://dashscope.aliyuncs.com/compatible-mode\"")
      && template.contains(".voice(.openAI, \"https://dashscope.aliyuncs.com/compatible-mode\", appendV1: true,"))
// [FEAT-261104-08] The voice template is now the voice endpoint of the
// Bailian provider template; its values are pinned by ProviderTemplateTests.
check("the voice template matches the same hosts", template.contains("markers: BailianEndpoint.markers,"))
// [FEAT-261104-08] Both read ProviderEndpointTraits, which falls back to
// BailianEndpoint for every URL no template lists.
check("Qwen cache_control follows it",
      source("Providers/OpenAI/OpenAIProvider.swift").contains("ProviderEndpointTraits.isDashScope(baseURL: customBaseURL)")
      && template.contains("        return BailianEndpoint.matches(base)\n"))
check("the thinking rule list follows it",
      source("Providers/Thinking/ThinkingRuleResolver.swift").contains("isDashScope: ProviderEndpointTraits.isDashScope(baseURL: base),"))
let rest = ["Providers/Voice/VoiceProviderFactory.swift", "Providers/OpenAI/OpenAIProvider.swift",
            "Providers/Thinking/ThinkingRuleResolver.swift"].map(source).joined()
check("no host test on \"dashscope\" alone is left", !rest.contains(".contains(\"dashscope\")"))
print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
