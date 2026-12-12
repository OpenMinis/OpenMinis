#!/usr/bin/env swift
// [T-minis-config-coverage] minis-config gained the settings added over the
// last month that it did not cover yet. These are source guards over the
// registrations: each new field is wired to the SAME store the Settings UI
// writes (so the CLI and the UI can never disagree), validates its value, and
// the things that must stay out of minis-config stay out.
//
// Fields: chat.autoExpandThinking, chat.autoGrouping, chat.speedTier,
// files.showHidden, background.privacyMode,
// providers.<id>.responseIdleTimeout, models.<id>.temperatureOverride,
// models.<id>.topPOverride.
//
// Run: swift MinisConfigCoverageTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
/// The registration that declares `path`, up to the closing of its call.
func registration(_ s: String, path: String) -> String {
    guard let r = s.range(of: "path: \"\(path)\"") else { return "" }
    let tail = s[r.lowerBound...]
    guard let end = tail.range(of: "\n        ))") else { return String(tail.prefix(1500)) }
    return String(tail[..<end.upperBound])
}

let builtins = source("Shared/Config/ConfigRegistry+Builtins.swift")
let providers = source("Shared/Config/Collections/ProvidersCollection.swift")
let models = source("Shared/Config/Collections/ModelsCollection.swift")

print("[1] plain switches use the key the Settings UI uses")
let expand = registration(builtins, path: "chat.autoExpandThinking")
check("chat.autoExpandThinking -> chat.autoExpandThinking, default true",
      expand.contains("userDefaultsKey: \"chat.autoExpandThinking\"") && expand.contains("defaultValue: true")
      && source("Views/Settings/AppearanceSettingsView.swift").contains("@AppStorage(\"chat.autoExpandThinking\") private var autoExpandThinking: Bool = true")
      && source("Views/Chat/AssistantBlockView.swift").contains("static let key = \"chat.autoExpandThinking\""))
let grouping = registration(builtins, path: "chat.autoGrouping")
// [FIX-261108-01] One key and one default, shared through AutoGroupingSetting
// by minis-config, MinisApp's registration and both switches.
let groupingSetting = source("Agent/Chat/ChatStoreModels.swift")
check("chat.autoGrouping -> AutoGroupingSetting (autoGroupingEnabled, default false), as MinisApp registers it",
      grouping.contains("userDefaultsKey: AutoGroupingSetting.key") && grouping.contains("defaultValue: AutoGroupingSetting.defaultValue")
      && groupingSetting.contains("static let key = \"autoGroupingEnabled\"")
      && groupingSetting.contains("static let defaultValue = false")
      && source("MinisApp.swift").contains(".register(defaults: [AutoGroupingSetting.key: AutoGroupingSetting.defaultValue])"))
let hidden = registration(builtins, path: "files.showHidden")
check("files.showHidden -> fileBrowser.showHidden, default false",
      hidden.contains("userDefaultsKey: \"fileBrowser.showHidden\"") && hidden.contains("defaultValue: false")
      && source("Views/Rootfs/FileBrowserView.swift").contains("@AppStorage(\"fileBrowser.showHidden\") private var showHidden: Bool = false"))

print("[2] settings with side effects go through their owner")
let speed = registration(builtins, path: "chat.speedTier")
check("chat.speedTier reads and writes through SpeedTierSettings (keeps the legacy flag in step)",
      speed.contains("SpeedTierSettings.storedTier().rawValue") && speed.contains("SpeedTierSettings.setTier(tier)")
      && !speed.contains("UserDefaults"))
check("chat.speedTier accepts exactly the SpeedTier cases, each with a label",
      speed.contains(".stringEnum(SpeedTier.allCases.map(\\.rawValue))")
      && speed.contains("[\"standard\": \"Standard\", \"fast\": \"Fast\", \"ultrafast\": \"Ultrafast\"]")
      && source("Providers/OpenAI/SpeedTier.swift").contains("case standard\n    case fast\n    case ultrafast"))
let privacy = registration(builtins, path: "background.privacyMode")
check("background.privacyMode goes through BackgroundKeepAliveManager's published value",
      privacy.contains("reader: { .bool(KeepAlive.LiveActivity.privacyMode) }")
      && privacy.contains("KeepAlive.LiveActivity.privacyMode = b")
      && !privacy.contains("UserDefaults"))

print("[3] providers.<id>.responseIdleTimeout")
let idle = { () -> String in
    guard let a = providers.range(of: "private func responseIdleTimeout(for id: String) -> ConfigField {"),
          let b = providers.range(of: "private func appendV1Suffix(for id: String) -> ConfigField {") else { return "" }
    return String(providers[a.lowerBound..<b.lowerBound])
}()
check("listed among the provider's fields", providers.contains("            imageEndpointMode(for: id),\n            responseIdleTimeout(for: id),"))
check("same store and bounds as the provider page",
      idle.contains("let d = ResponseIdleTimeoutSetting.self") && idle.contains("valueSchema: .int(min: d.minSeconds, max: d.maxSeconds)")
      && idle.contains("d.seconds(forInstanceId: id)") && idle.contains("d.set(seconds, forInstanceId: id)"))
// [FIX-261029-08] Both API formats of the OpenAI type.
check("only where the page shows it: OpenAI type (either API format), not ChatGPT sign-in without a custom base",
      idle.contains("(inst.providerType == .openAI || inst.providerType == .openAIResponses)\n            && !(inst.credentialType == .oauth && inst.effectiveCustomBaseURL == nil)")
      && source("Views/Providers/ProviderInstanceDetailView.swift").contains("if (instance.providerType == .openAI || instance.providerType == .openAIResponses)\n                && !(instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil) {\n                responseIdleTimeoutSection(instance)"))
check("a write to any other provider is rejected, and its read says the fixed default",
      idle.contains("guard Self.usesResponseIdleTimeout(inst) else {\n                    throw ConfigError.invalidValue(")
      && idle.contains("Self.usesResponseIdleTimeout(inst) ? d.seconds(forInstanceId: id) : d.defaultSeconds"))

print("[4] models.<id>.temperatureOverride / topPOverride")
check("both listed, with their ranges",
      models.contains("            temperatureOverrideField(for: id),\n            topPOverrideField(for: id),")
      && models.contains("path: \"models.\\(id).temperatureOverride\"") && models.contains("range: 0...2, keyPath: \\.temperature)")
      && models.contains("path: \"models.\\(id).topPOverride\"") && models.contains("range: 0...1, keyPath: \\.topP)"))
let sampling = { () -> String in
    guard let a = models.range(of: "private func samplingOverrideField("),
          let b = models.range(of: "private func supportsToolsField(for id: String) -> ConfigField {") else { return "" }
    return String(models[a.lowerBound..<b.lowerBound])
}()
check("null clears the override; integers are accepted as numbers; out of range is rejected",
      sampling.contains("case .null: value = nil") && sampling.contains("case .int(let i): value = Double(i)")
      && sampling.contains("if let value, !range.contains(value) {\n                    throw ConfigError.invalidValue("))
check("written through the store's updateEntry, like the other overrides",
      sampling.contains("try mutate(id) { $0.overrides[keyPath: keyPath] = value }") && sampling.contains("risk: .sensitive"))

print("[5] what stays out")
check("custom request headers and extra body params are not fields",
      !models.contains("customHeaders\"") && !models.contains(".customHeaders") && !models.contains("extraBodyParams\"") && !models.contains(".extraBodyParams"))
check("OAuth tokens stay hidden; API keys stay write-only",
      providers.contains("path: \"providers.\\(id).oauthToken\"") && providers.contains("reason: \"OAuth tokens are never exposed to minis-config\""))
check("no AOJIT, Copilot consent or debug keep-alive switches were added",
      !builtins.contains("aojit") && !builtins.contains("copilotProviderEnabled") && !builtins.contains("bka."))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
