#!/usr/bin/env swift
// [FEAT-261021-14] G1: the app's own HTTP requests (model lists, OAuth
// refresh, quota, voice, app downloads) follow Settings > Network, and an
// unconfigured app behaves exactly as before.
//
// Compiles the REAL Agent/Network/NetworkSettings.swift and
// NetworkSessionFactory.swift with an AppLogger stub and checks:
//   [1] unconfigured: the ambient tag is "default"; plain() is
//       URLSession.shared itself, inside and outside withProvider; the
//       quota / voice / Soul configurations come back byte-for-byte as
//       before
//   [2] routed: withProvider(id) puts prov:<id> on the requests made inside
//       it (child tasks inherit, detached tasks fall back to default); a
//       provider override does not move the default tag and vice versa
// and, as source contracts:
//   [3] every request site the G1 table lists no longer opens
//       URLSession.shared / its own unrouted session, and each entry point
//       that knows the instance runs under withProvider
//
// Run: swift NetworkAppRequestsCoverageTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }

let stub = """
import Foundation
struct AppLogger {
    init(category: String) {}
    func info(_ s: String) {}
    func warning(_ s: String) {}
    func error(_ s: String) {}
}
"""

let main = #"""
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func fingerprint(_ c: URLSessionConfiguration) -> String {
    var parts: [String] = [
        "req=\(c.timeoutIntervalForRequest)", "res=\(c.timeoutIntervalForResource)",
        "cache=\(c.requestCachePolicy.rawValue)", "urlCache=\(c.urlCache == nil)",
        "cookies=\(c.httpShouldSetCookies)", "cookieStore=\(c.httpCookieStorage == nil)",
        "creds=\(c.urlCredentialStorage == nil)", "maxConn=\(c.httpMaximumConnectionsPerHost)",
        "proxyDict=\(String(describing: c.connectionProxyDictionary))",
        "headers=\(String(describing: c.httpAdditionalHeaders))",
    ]
    if #available(macOS 14.0, *) { parts.append("proxies=\(c.proxyConfigurations.count)") }
    return parts.joined(separator: " ")
}
// The configurations the call sites build, copied from them.
func quotaConfig() -> URLSessionConfiguration {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 10
    cfg.timeoutIntervalForResource = 20
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil
    cfg.httpCookieStorage = nil
    cfg.httpShouldSetCookies = false
    return cfg
}
func voiceConfig() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 120
    config.timeoutIntervalForResource = 120
    return config
}
func soulConfig() -> URLSessionConfiguration {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 30
    cfg.timeoutIntervalForResource = 30
    cfg.httpCookieStorage = nil
    cfg.urlCredentialStorage = nil
    return cfg
}

print("▶️  1. unconfigured app = exactly as before")
check("ambient tag defaults to \"default\"", NetworkSessionFactory.ambientTag == "default")
check("plain() is URLSession.shared", NetworkSessionFactory.plain() === URLSession.shared)
let inside = await NetworkSessionFactory.withProvider("A") {
    (NetworkSessionFactory.ambientTag, NetworkSessionFactory.plain() === URLSession.shared)
}
check("withProvider sets prov:<id>", inside.0 == "prov:A")
check("…and plain() is still URLSession.shared when that route is direct", inside.1)
for (name, make) in [("quota", quotaConfig), ("voice", voiceConfig), ("soul", soulConfig)] {
    let expect = fingerprint(make())
    let s = NetworkSessionFactory.session("t-\(name)", tag: "prov:A", make: make)
    check("\(name): cached session configured exactly as before", fingerprint(s.configuration) == expect)
    let one = NetworkSessionFactory.makeSession(tag: "default", config: make())
    check("\(name): one-off session configured exactly as before", fingerprint(one.configuration) == expect)
}

print("\n▶️  2. routed")
var on = NetworkRuntime.Snapshot()
on.port = 50001; on.password = "pw"; on.defaultRoute = "direct"
on.tagRoutes = ["prov:A": "proxy:p1"]
NetworkRuntime.shared.publish(on)
let routed = await NetworkSessionFactory.withProvider("A") { NetworkSessionFactory.plain() !== URLSession.shared }
check("prov:A routed -> requests inside withProvider(A) use the entry", routed)
check("default tag stays direct", NetworkSessionFactory.plain() === URLSession.shared)
let other = await NetworkSessionFactory.withProvider("B") { NetworkSessionFactory.plain() === URLSession.shared }
check("another provider without an override stays direct", other)
let child = await NetworkSessionFactory.withProvider("A") {
    await Task { NetworkSessionFactory.ambientTag }.value
}
check("child task inherits the tag", child == "prov:A")
let detached = await NetworkSessionFactory.withProvider("A") {
    await Task.detached { NetworkSessionFactory.ambientTag }.value
}
check("detached task falls back to default", detached == "default")
var def = on; def.defaultRoute = "proxy:p1"; def.tagRoutes = [:]
NetworkRuntime.shared.publish(def)
check("default route proxy -> ambient default routed", NetworkSessionFactory.plain() !== URLSession.shared)
let followed = await NetworkSessionFactory.withProvider("B") { NetworkSessionFactory.plain() !== URLSession.shared }
check("provider without override follows the default route", followed)
var off = def; off.port = nil; off.password = ""
NetworkRuntime.shared.publish(off)
check("entry gone -> back to URLSession.shared", NetworkSessionFactory.plain() === URLSession.shared)

if failures == 0 { print("  ok") } else { exit(1) }
"""#

print("[1-2] runtime (real NetworkSessionFactory)")
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("net-g1-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Stub.swift", stub), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let real = ["Agent/Network/NetworkSettings.swift", "Agent/Network/NetworkSessionFactory.swift"].map { iosRoot.appendingPathComponent($0).path }
let bin = dir.appendingPathComponent("t").path
func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
if run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + real + files.map { dir.appendingPathComponent($0.0).path }) != 0 {
    check("runtime harness compiles", false)
} else {
    check("runtime checks pass", run(bin, []) == 0)
}

print("\n[3] source contracts")
// G1 rows 2-11: files that used URLSession.shared and now use the ambient tag.
let ambient = [
    "Providers/OpenAI/OpenAIModelsAPI.swift", "Providers/Anthropic/AnthropicModelsAPI.swift",
    "Providers/Gemini/GeminiModelsAPI.swift", "Providers/OpenRouter/OpenRouterModelsAPI.swift",
    "Providers/Copilot/CopilotModelsAPI.swift", "Providers/Antigravity/AntigravityModelsAPI.swift",
    "Providers/ModelsDevAPI.swift",
    "Providers/Anthropic/OAuth/ClaudeOAuthManager.swift", "Providers/OpenAI/OAuth/CodexOAuthManager.swift",
    "Providers/Gemini/OAuth/GeminiOAuthManager.swift", "Providers/Antigravity/OAuth/AntigravityOAuthManager.swift",
    "Providers/Copilot/OAuth/CopilotOAuthManager.swift", "Providers/xAI/OAuth/XAIOAuthManager.swift",
    "Providers/Kimi/OAuth/KimiOAuthManager.swift", "Providers/OpenRouter/OAuth/OpenRouterOAuthManager.swift",
    "Agent/Session/SkillStore.swift", "Agent/Shell/OnDemandBash.swift", "Agent/ISH/MirrorSpeedTestModel.swift",
    "Views/Chat/AIChatView/AIChatView+LinkAndDrop.swift", "Views/Chat/Media/ImagePreview.swift",
    "Views/Chat/Media/MessageImageGallery.swift",
]
for f in ambient {
    let s = source(f)
    let code = s.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    check("\(f.split(separator: "/").last!): no URLSession.shared, uses plain()",
          !code.contains("URLSession.shared") && code.contains("NetworkSessionFactory.plain()"))
}
// Refresh entry points run under the instance's tag; sign-in does not.
for (f, fn) in [("Anthropic/OAuth/ClaudeOAuthManager", "validAccessToken"), ("OpenAI/OAuth/CodexOAuthManager", "validAccessToken"),
                ("Gemini/OAuth/GeminiOAuthManager", "validAccessToken"), ("Antigravity/OAuth/AntigravityOAuthManager", "validAccessToken"),
                ("Copilot/OAuth/CopilotOAuthManager", "validSessionToken"), ("xAI/OAuth/XAIOAuthManager", "validAccessToken"),
                ("Kimi/OAuth/KimiOAuthManager", "validAccessToken")] {
    let s = source("Providers/\(f).swift")
    check("\(f.split(separator: "/").last!).\(fn) refreshes under prov:<id>",
          s.contains("func \(fn)(instanceId: String) async throws -> String {\n        try await NetworkSessionFactory.withProvider(instanceId) {"))
    // The sign-in body: from `func login(` to the next member at the same indent.
    let login: String = {
        guard let a = s.range(of: "func login(") else { return "" }
        let rest = s[a.upperBound...]
        let end = rest.range(of: "\n    func ")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }()
    check("\(f.split(separator: "/").last!) sign-in stays on the default tag", !login.contains("withProvider"))
}
let store = source("Providers/ProviderConfigStore.swift")
check("model list fetch runs under prov:<id>",
      store.contains("try await NetworkSessionFactory.withProvider(instance.id) {\n            try await fetchModelsForInstanceUnrouted("))
check("quota fetch runs under prov:<id>",
      source("Providers/Quota/QuotaStore.swift").contains("try await NetworkSessionFactory.withProvider(d.instanceId) {\n                try await adapter.fetch(ctx)"))
let quota = source("Providers/Quota/QuotaAdapters.swift")
check("quota transport: one session per ambient tag", quota.contains("NetworkSessionFactory.session(\"quota\", tag: NetworkSessionFactory.ambientTag, make: Self.makeConfiguration)"))
let voice = source("Providers/Voice/VoiceProvider.swift")
check("voice: one session per instance tag", voice.contains("NetworkSessionFactory.session(\"voice\", tag: networkTag") &&
      voice.contains("var networkTag: String { NetworkSessionFactory.tag(forProvider: providerId) }"))
let vendors = source("Providers/Voice/VoiceProvider+Vendors.swift")
check("voice vendors: websocket and streaming routed", vendors.contains("NetworkSessionFactory.makeSession(tag: networkTag, config: .default)") &&
      vendors.contains("NetworkSessionFactory.plain(tag: networkTag).bytes(for: urlRequest)") && !vendors.contains("URLSession.shared"))
check("Soul avatar download: default tag, same config", source("Agent/Session/SoulStore.swift").contains("NetworkSessionFactory.makeSession(tag: NetworkSessionFactory.ambientTag, config: cfg)"))

// [G5] iOS 16 cannot route the app's own requests; Settings says so.
let settingsView = source("Agent/Network/NetworkSettingsView.swift")
check("iOS 16 notice under the default route", settingsView.contains("if #unavailable(iOS 17.0) {\n                    Text(\"On iOS 16, requests the app makes itself"))
check("iOS 16 notice is in the catalog", source("Localizable.xcstrings").contains("\"On iOS 16, requests the app makes itself - AI models, sign-ins, downloads and the browser - always connect directly; iOS 16 cannot route them. The shell, MCP servers and backups follow these routes.\" : {"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
