#!/usr/bin/env swift
// [FIX-261029-10] GH #504 (owner decision D5): on Azure GPT-5.6+ / GPT-6 the
// prompt_cache_key names the model and the system prompt, so new chats that
// start with the same system prompt share its cache; every other endpoint
// keeps the per-conversation key from the first user message.
//
// 1. compiles the shipping AzureSharedPromptCacheKey block and checks which
//    models it covers;
// 2. pins the wiring in both request builders.
//
// Run: swift AzurePromptCacheKeyTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let here = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let oai = (try? String(contentsOf: here.appendingPathComponent("Providers/OpenAI/OpenAIAgentProvider.swift"), encoding: .utf8)) ?? ""
guard let b = oai.range(of: "// BEGIN AzureSharedPromptCacheKey\n"),
      let e = oai.range(of: "// END AzureSharedPromptCacheKey", range: b.upperBound..<oai.endIndex) else {
    print("❌ BEGIN/END AzureSharedPromptCacheKey not found"); exit(1)
}
let block = String(oai[b.upperBound..<e.lowerBound])

let tests = #"""
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func shares(_ azure: Bool, _ id: String) -> Bool { K.azureSharesPromptCacheKey(isAzure: azure, modelId: id) }
print("▶️  which models share the key")
for id in ["gpt-6", "gpt-6-sol", "gpt-6.1-sol", "GPT-6-Luna", "gpt-5.6-terra", "gpt-5.7", "gpt-7", "azure/gpt-6"] {
    check("Azure \(id) → shared", shares(true, id))
}
for id in ["gpt-5.5", "gpt-5", "gpt-4.1", "gpt-4o", "o3", "my-deployment", "gpt-", "gpt-x"] {
    check("Azure \(id) → per-conversation", !shares(true, id))
}
check("not Azure: gpt-6 keeps the per-conversation key", !shares(false, "gpt-6"))
exit(failures == 0 ? 0 : 1)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("azurepck-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\nenum K {\n" + block + "\n}\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring")
check("both builders gate through sendsPromptCacheKey and build the key with promptCacheKey",
      oai.components(separatedBy: "if Self.sendsPromptCacheKey(for: provider, modelId: model.id) {\n            body[\"prompt_cache_key\"] = Self.promptCacheKey(for: provider, modelId: model.id,\n                                                           systemPrompt: systemPrompt, messages: messages)").count - 1 == 2)
check("the shared key hashes model + system prompt",
      oai.contains("return cacheKey(hashing: \"azure-prefix|\\(modelId)|\\(systemPrompt ?? \"\")\")"))
check("everyone else keeps the per-conversation key", oai.contains("        return derivePromptCacheKey(from: messages)\n    }"))
check("the allowlist itself is unchanged (no blanket default)",
      oai.contains("static func shouldSendPromptCacheKey(for provider: OpenAIProvider) -> Bool {\n        if provider.customBaseURL == nil && !provider.isAzure { return true }\n        return provider.forceResponsesAPI"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
