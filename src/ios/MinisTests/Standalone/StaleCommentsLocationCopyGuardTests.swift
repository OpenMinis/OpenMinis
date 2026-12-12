#!/usr/bin/env swift
// [FIX-261106-08] Source guards: comments that contradicted the code are
// corrected (unencrypted backups do carry credentials, the Soul limit is 2000
// units, model custom params are applied to OpenAI-compatible requests), and
// the Location Tracking / Live Activity footers describe what the switch
// really does (it does not gate the keep-alive location session).
//
// Run: swift StaleCommentsLocationCopyGuardTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }

let backup = source("Views/Settings/BackupSettingsView.swift")
check("backup comments: credentials travel unencrypted too",
      !backup.contains("package carries no credentials") && !backup.contains("ships without credentials")
      && backup.contains("includeCredentials: true,"))
check("Soul limit comment says 2000 units", !source("Agent/Session/SoulStore.swift").contains("500 EN words / 800 CN chars"))
let entry = source("Providers/ModelEntry.swift")
check("model params comment names where they are applied",
      !entry.contains("nothing reads them into a request yet") && entry.contains("LLMProviderFactory.applyModelOverrides"))
let bg = source("Views/Settings/EnhancedBackgroundSettingsView.swift")
check("Location Tracking footer says it does not gate the keep-alive session",
      bg.contains("It does not decide whether Minis uses location to stay alive")
      && !bg.contains("Lets the agent keep working in the background and keeps the task Live Activity refreshing"))
check("Live Activity tip points at location access, not the switch", !bg.contains("enable Location Tracking below"))
let bka = source("Agent/Background/BackgroundKeepAliveManager.swift")
check("behaviour unchanged: the session still ignores the switch",
      bka.contains("&& !continuedReplacesLocation && enhancedBackgroundEnabled && hasPermission"))

if failures == 0 { print("🎉 all checks passed") } else { print("❌ \(failures) FAILED"); exit(1) }
