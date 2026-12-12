// Tests for Shared/Platform/LocalOnlyProviders.swift: provider items kept on
// this device (MinisMac's DEBUG `--dev-provider`) never leave it.
//
// - The rules: which instances, entries and groups stay, and that their keys
//   are not synchronizable; the marker persists and adds each id once.
// - Every provider upload path applies them: v1 (CloudSyncEngine's
//   ProviderConfig record and its secrets), v2 (the ProviderConfigV2
//   builder) and v3 (the per-record instance / entry / group builders).
// - The keychain write takes `kSecAttrSynchronizable` from the rules.
// - `--dev-provider` marks the provider before its key is written and never
//   puts the key in the import JSON (that path saves a synchronizable item).
//
// These read the sources. The live proof is MinisMac's DEBUG
// `--selftest-local-only-sync` (src/macos/Integration/LocalOnlySyncSelfTest):
// real stores in a throwaway data root, every provider row dirty, the real
// SyncCore.assembleOutbound - see its header for how to run it.
//
// Standalone: `swift LocalOnlyProvidersTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)")
    if !ok { failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ path: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)) ?? "" }

let harness = #"""
import Foundation

let suite = "LocalOnlyProvidersTests-\(UUID().uuidString)"
LocalOnlyProviders.defaults = UserDefaults(suiteName: suite)!
defer { UserDefaults().removePersistentDomain(forName: suite) }

print("emptyKeepsAll=\(LocalOnlyProviders.rules.isEmpty && LocalOnlyProviders.rules.keepsInstance("I1") && LocalOnlyProviders.rules.keySynchronizable(instanceID: "I1"))")
LocalOnlyProviders.mark("DEV")
LocalOnlyProviders.mark("DEVGROUP")
LocalOnlyProviders.mark("DEV")
print("markedOnce=\(LocalOnlyProviders.defaults.stringArray(forKey: LocalOnlyProviders.defaultsKey) == ["DEV", "DEVGROUP"])")

let r = LocalOnlyProviders.rules
print("instance=\(!r.keepsInstance("DEV") && r.keepsInstance("REAL"))")
print("entryByInstance=\(!r.keepsEntry(instanceID: "DEV") && r.keepsEntry(instanceID: "REAL"))")
print("entryByComposite=\(!r.keepsEntry(compositeID: "DEV/deepseek-flash") && r.keepsEntry(compositeID: "REAL/deepseek-flash") && r.keepsEntry(compositeID: "DEVX/m") && r.keepsEntry(compositeID: "no-slash-uuid"))")
print("group=\(!r.keepsGroup("DEVGROUP") && r.keepsGroup("G1"))")
print("groupRef=\(r.groupReference("DEVGROUP") == nil && r.groupReference("G1") == "G1" && r.groupReference(nil) == nil)")
print("keySync=\(!r.keySynchronizable(instanceID: "DEV") && r.keySynchronizable(instanceID: "REAL"))")
"""#

let path = ios.appendingPathComponent("Shared/Platform/LocalOnlyProviders.swift").path
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lop-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run(); p.waitUntilExit()
    return (p.terminationStatus, String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, path, main.path])
check("LocalOnlyProviders compiles standalone", cs == 0)
if cs != 0 { print(cout); exit(1) }
let (_, o) = run(bin, [])
let lines = Set(o.split(separator: "\n").map(String.init))
func has(_ l: String) -> Bool { lines.contains(l) }

print("▶️  the rules")
check("nothing marked: everything uploads and syncs its key", has("emptyKeepsAll=true"))
check("marking persists each id once", has("markedOnce=true"))
check("a marked instance stays, others go", has("instance=true"))
check("its entries stay, by instance id", has("entryByInstance=true"))
check("... and by composite id, without matching a longer id", has("entryByComposite=true"))
check("a marked group stays", has("group=true"))
check("a setting pointing at it reads as unset", has("groupRef=true"))
check("its key is not synchronizable, others' are", has("keySync=true"))

/// The body of the first function in `src` whose declaration contains `signature`.
func body(_ src: String, _ signature: String) -> String {
    guard let start = src.range(of: signature) else { return "" }
    guard let open = src[start.upperBound...].firstIndex(of: "{") else { return "" }
    var depth = 0
    var i = open
    while i < src.endIndex {
        if src[i] == "{" { depth += 1 }
        if src[i] == "}" { depth -= 1; if depth == 0 { return String(src[open...i]) } }
        i = src.index(after: i)
    }
    return ""
}

print("▶️  every provider upload path applies them")
let engine = read("Agent/Sync/CloudSyncEngine.swift")
let hydrators = read("Agent/Sync/V2/ChatStoreSyncHydrators.swift")
// The record builder's case: the one that decodes `uploadConfig`.
let v1Record = engine.components(separatedBy: "case \"ProviderConfig\":").first { $0.contains("var uploadConfig") } ?? ""
let v1Upload = v1Record.components(separatedBy: "case \"EnvVar\"").first ?? ""
check("v1 ProviderConfig record: filtered before it is encoded", v1Upload.contains("uploadConfig = uploadConfig.withoutLocalOnly()")
      && v1Upload.range(of: "withoutLocalOnly()")!.lowerBound < v1Upload.range(of: "JSONEncoder().encode(uploadConfig)")!.lowerBound)
check("v1/v2 secrets: a local-only provider's key is not exported",
      body(engine, "static func exportProviderSecrets").contains("for instance in config.instances where localOnly.keepsInstance(instance.id)"))
let withoutLocalOnly = body(engine, "func withoutLocalOnly(")
check("withoutLocalOnly drops the instances, their entries and the groups",
      withoutLocalOnly.contains("config.instances.removeAll { !rules.keepsInstance($0.id) }")
          && withoutLocalOnly.contains("config.modelEntries.removeAll { !rules.keepsEntry(instanceID: $0.providerInstanceId) }")
          && withoutLocalOnly.contains("config.modelGroups.removeAll { !rules.keepsGroup($0.id) }"))
check("... and clears the per-device settings that point at them",
      ["defaultPrimaryGroupId", "defaultSubGroupId", "voiceInputGroupId", "voiceOutputGroupId", "visionGroupId"]
          .allSatisfy { withoutLocalOnly.contains("config.\($0) = rules.groupReference(config.\($0))") }
          && withoutLocalOnly.contains("config.agentLoopGroupIds.removeAll")
          && withoutLocalOnly.contains("config.agentLoopModelEntryIds.removeAll")
          && withoutLocalOnly.contains("config.sessionBindings = config.sessionBindings.filter"))
let v2 = body(hydrators, "private static func buildProviderConfig()")
check("v2 ProviderConfigV2: the uploaded JSON is the filtered config",
      v2.contains("config.withoutLocalOnly(localOnly)") && v2.contains("data = filtered")
          && v2.range(of: "data = filtered")!.lowerBound < v2.range(of: "let json = String(data: data")!.lowerBound)
check("v3 instance builder skips a local-only provider",
      body(hydrators, "private static func buildProviderInstanceV3(").contains("guard LocalOnlyProviders.rules.keepsInstance(id) else { return nil }"))
check("v3 entry builder skips its entries",
      body(hydrators, "private static func buildProviderModelEntryV3(").contains("guard LocalOnlyProviders.rules.keepsEntry(instanceID: (row[\"provider_instance_id\"] as? String) ?? \"\") else { return nil }"))
check("v3 group builder skips a local-only group",
      body(hydrators, "private static func buildProviderModelGroupV3(").contains("guard LocalOnlyProviders.rules.keepsGroup(id) else { return nil }"))

print("▶️  the keychain")
let save = body(read("Providers/ProviderConfigStore.swift"), "static func saveAPIKey(")
check("saveAPIKey asks the rules", save.contains("let synchronizable = LocalOnlyProviders.rules.keySynchronizable(instanceID: instanceId)"))
check("... and adds the item with that, not a constant true",
      save.contains("addQuery[kSecAttrSynchronizable as String] = synchronizable") && !save.contains("addQuery[kSecAttrSynchronizable as String] = true"))

print("▶️  --dev-provider (MinisMac)")
let seed = read("../macos/Integration/DevProviderSeed.swift")
let apply = body(seed, "static func apply(")
check("DevProviderSeed is readable", !apply.isEmpty)
check("the import JSON carries no key", !apply.contains("\"apiKey\""))
if let mark = apply.range(of: "LocalOnlyProviders.mark(instance.id)"), let save = apply.range(of: "ProviderKeychainHelper.saveAPIKey(") {
    check("the provider is marked before its key is written", mark.lowerBound < save.lowerBound)
} else {
    check("the provider is marked before its key is written", false)
}
if let mark = apply.range(of: "LocalOnlyProviders.mark(group.id)\n            store.addGroup(group)") {
    check("the group it makes is marked before it is added", !mark.isEmpty)
} else {
    check("the group it makes is marked before it is added", false)
}

try? FileManager.default.removeItem(at: tmp)
print(failures == 0 ? "🎉 LocalOnlyProvidersTests passed" : "💥 \(failures) failed")
exit(failures == 0 ? 0 : 1)
