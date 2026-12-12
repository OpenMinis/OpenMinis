#!/usr/bin/env swift
// [FIX-261107-24] `minis-config set sync.enabled` must do exactly what the
// Settings "Enable iCloud Sync" toggle does.
//
// TEST-261107-03 (iPhone 11): with `cloudSync.v2.enabled=false` left over from
// an earlier test, `config.set sync.enabled true` re-enabled the LEGACY v1
// engine, because the writer branched on `syncV2Live()`, which is always false
// while v2 is off. Config could then never turn v2 back on.
//
// Pins the wiring in source:
//   [1] SyncV2Bootstrap.applyMasterSwitch exists, calls setEnabled, and stops
//       v1 only on `false`
//   [2] the Settings toggle calls applyMasterSwitch
//   [3] the sync.enabled writer calls applyMasterSwitch and no longer branches
//       on syncV2Live / writes v1's isEnabled = on
//   [4] the reader reports any enabled engine, and the description says so
//   [5] the Settings page observes the v2 key (refresh without reopening) and
//       never writes it back (FIX-261019-19 trap)
//
// Run: swift SyncMasterSwitchConfigTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func src(_ rel: String) -> String {
    guard let s = try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8) else {
        print("❌ cannot read \(rel)"); exit(1)
    }
    return s
}
/// Text from `start` up to (not including) the first `end` after it.
func slice(_ s: String, from start: String, to end: String) -> String {
    guard let a = s.range(of: start) else { return "" }
    guard let b = s.range(of: end, range: a.upperBound..<s.endIndex) else { return String(s[a.lowerBound...]) }
    return String(s[a.lowerBound..<b.lowerBound])
}

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

let boot = src("Agent/Sync/V2/SyncV2Bootstrap.swift")
let view = src("Views/Sync/CloudSyncSettingsV2View.swift")
let reg = src("Shared/Config/ConfigRegistry+Builtins.swift")

print("▶️  1. SyncV2Bootstrap.applyMasterSwitch")
let fn = slice(boot, from: "static func applyMasterSwitch(_ on: Bool)", to: "\n    }\n")
check("function exists", !fn.isEmpty)
check("calls setEnabled(on)", fn.contains("setEnabled(on)"))
check("v1 stop is gated on !on", fn.contains("guard !on, CloudSyncEngine.shared.isEnabled else { return }"))
check("stops v1 with isEnabled = false (never = on)",
      fn.contains("CloudSyncEngine.shared.isEnabled = false") && !fn.contains("CloudSyncEngine.shared.isEnabled = on"))

print("▶️  2. Settings toggle")
let toggle = slice(view, from: "Toggle(isOn: Binding(", to: "Text(\"Enable iCloud Sync\")")
check("toggle calls applyMasterSwitch", toggle.contains("SyncV2Bootstrap.applyMasterSwitch(newValue)"))
check("toggle no longer calls setEnabled directly", !toggle.contains("SyncV2Bootstrap.setEnabled("))

print("▶️  3. sync.enabled writer")
let field = slice(reg, from: "path: \"sync.enabled\"", to: "\n        ))\n")
let writer = slice(field, from: "writer: {", to: "\n            }\n")
check("field found", !field.isEmpty && !writer.isEmpty)
check("writer calls SyncV2Bootstrap.applyMasterSwitch(on)", writer.contains("SyncV2Bootstrap.applyMasterSwitch(on)"))
check("writer does not branch on syncV2Live", !writer.contains("syncV2Live"))
check("writer does not re-enable v1", !writer.contains("CloudSyncEngine.shared.isEnabled = on"))

print("▶️  4. sync.enabled reader + description")
let reader = slice(field, from: "reader: {", to: "writer: {")
check("reader uses syncAnyEngineEnabled", reader.contains("syncAnyEngineEnabled()"))
let any = slice(reg, from: "private static func syncAnyEngineEnabled() -> Bool", to: "\n    }\n")
check("v2 enabled reads true", any.contains("if SyncV2Bootstrap.isEnabled { return true }"))
check("v1 counts only when it would boot", any.contains("v1On && !SyncV2Bootstrap.shouldPauseV1()"))
check("description names the Settings toggle", field.contains("behaves exactly like the Settings toggle"))
check("stale 'Reflects the engine that is actually running' wording gone", !field.contains("Reflects the engine that is actually running"))

print("▶️  5. Settings page refreshes on external change")
check("observes cloudSync.v2.enabled via @AppStorage",
      view.contains("@AppStorage(\"cloudSync.v2.enabled\") private var v2EnabledStored"))
check("onChange re-reads SyncV2Bootstrap.isEnabled",
      view.contains(".onChange(of: v2EnabledStored)") && view.contains("v2Enabled = SyncV2Bootstrap.isEnabled"))
check("never writes the mirror back", !view.contains("v2EnabledStored = ") && !view.contains("$v2EnabledStored"))

print(failures == 0 ? "✅ all passed" : "❌ \(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
