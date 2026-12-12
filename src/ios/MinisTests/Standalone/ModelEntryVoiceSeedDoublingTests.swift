// Tests for [T-model-entry-voice-seed-doubling].
//
// Builds from 974c19cbf to a8879e22e re-added an absent voice seed twice per
// refresh, and the next refresh preserved each copy twice: 2^n copies after n
// refreshes. On the vphone iPad a MiniMax-backed instance reached 1,048,574
// copies of `speech-2.8-hd` / `speech-2.8-turbo` (303 MB provider-config.json);
// the process then ran out of memory, and the next launch spent >19 s decoding
// the file on the main thread and was killed by the scene-create watchdog.
//
// Stores written by those builds still exist, so collapsing stays.
//
// The refresh rule is ported below; section [6] re-reads the
// sources so the port cannot drift from ProviderConfigStore.swift.
//
// Standalone (`swift ModelEntryVoiceSeedDoublingTests.swift`) like its neighbours.

import Foundation

var failures = 0
func check(_ l: String, _ a: Bool, _ e: Bool = true) {
    if a == e { print("  ✅ \(l)") } else { print("  ❌ \(l) — expected \(e), got \(a)"); failures += 1 }
}
func checkEq<T: Equatable>(_ l: String, _ a: T, _ b: T) {
    if a == b { print("  ✅ \(l)") } else { print("  ❌ \(l)\n     expected: \(b)\n     actual:   \(a)"); failures += 1 }
}

// MARK: - Ported model of the entry and the refresh rule

struct Entry: Equatable {
    var uuid: String
    var modelId: String
    var isCustom = false
    var isHidden = false
    var overrideName: String?        // stands in for ModelOverrides
}

let voiceSeeds: Set<String> = ["speech-2.8-hd", "speech-2.8-turbo"]

/// ProviderConfigStore.collapsingRepeatedEntries (one instance here).
func collapse(_ entries: [Entry]) -> [Entry] {
    var seen = Set<String>()
    return entries.filter { seen.insert($0.uuid).inserted }
}

var uuidCounter = 0
func freshUUID() -> String { uuidCounter += 1; return "NEW-\(uuidCounter)" }

/// One complete refresh of one instance (replaceEntries).
func refresh(_ all: [Entry], listed rawListed: [String]) -> [Entry] {
    var seenIds = Set<String>()
    let listed = rawListed.filter { seenIds.insert($0).inserted }
    let existing = collapse(all)
    let listedSet = Set(listed)
    var byModel: [String: Entry] = [:]
    for e in existing {
        if let prev = byModel[e.modelId], e.isCustom && !prev.isCustom { continue }
        byModel[e.modelId] = e
    }
    let out = listed.map { id -> Entry in
        let prior = byModel[id]
        return Entry(uuid: prior?.uuid ?? freshUUID(), modelId: id, isCustom: prior?.isCustom ?? false,
                     isHidden: prior?.isHidden ?? false, overrideName: prior?.overrideName)
    }
    return out + existing.filter { e in
        !listedSet.contains(e.modelId) && (e.isCustom || voiceSeeds.contains(e.modelId))
    }
}

let start: [Entry] = [
    Entry(uuid: "U-OPUS", modelId: "claude-opus", overrideName: "My Opus"),
    Entry(uuid: "U-HD", modelId: "speech-2.8-hd"),
    Entry(uuid: "U-TURBO", modelId: "speech-2.8-turbo", isHidden: true),
    Entry(uuid: "U-MINE", modelId: "my-custom", isCustom: true),
]
let listed = ["claude-opus"]          // /models never lists the speech seeds

// MARK: - 1. Repeated refreshes keep one copy

print("\n▶️  a seed stays once, however many refreshes")
var new = start
for _ in 0..<30 { new = refresh(new, listed: listed) }
checkEq("30 refreshes -> still 4 entries", new.count, 4)
checkEq("speech-2.8-hd once", new.filter { $0.modelId == "speech-2.8-hd" }.count, 1)
check("hidden flag kept", new.first { $0.uuid == "U-TURBO" }?.isHidden == true)
check("custom entry kept", new.contains { $0.uuid == "U-MINE" && $0.isCustom })
check("listed model keeps uuid and overrides", new.contains { $0.uuid == "U-OPUS" && $0.overrideName == "My Opus" })

// MARK: - 3. A bloated store heals without losing anything

print("\n▶️  a store that already holds copies heals")
let old = start + start.filter { voiceSeeds.contains($0.modelId) } + Array(repeating: start[1], count: 1024)
let healedByRefresh = refresh(old, listed: listed)
checkEq("one refresh collapses the copies", healedByRefresh.count, 4)
let healedByLoad = collapse(old)
checkEq("load keeps one entry per uuid", healedByLoad.count, 4)
check("load keeps the hidden flag", healedByLoad.first { $0.uuid == "U-TURBO" }?.isHidden == true)
let twoDistinct = [Entry(uuid: "A", modelId: "m"), Entry(uuid: "B", modelId: "m", isCustom: true)]
checkEq("distinct uuids for one model id are both kept", collapse(twoDistinct).count, 2)

// MARK: - 5. A store too big to decode in time is collapsed as raw JSON first

// Ported verbatim from ProviderConfigStore.collapsingDuplicateModelEntries.
func collapsingDuplicateModelEntries(in data: Data) -> Data? {
    guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let entries = root["modelEntries"] as? [[String: Any]] else { return nil }
    var seen = Set<String>()
    var unique: [[String: Any]] = []
    unique.reserveCapacity(entries.count)
    for entry in entries {
        guard let uuid = entry["uuid"] as? String else { unique.append(entry); continue }
        let key = "\(entry["providerInstanceId"] as? String ?? "")/\(uuid)"
        guard seen.insert(key).inserted else { continue }
        unique.append(entry)
    }
    guard unique.count != entries.count else { return nil }
    root["modelEntries"] = unique
    return try? JSONSerialization.data(withJSONObject: root)
}

print("\n▶️  raw-JSON collapse")
func entryJSON(_ uuid: String?, _ model: String, instance: String = "I") -> [String: Any] {
    var e: [String: Any] = ["providerInstanceId": instance, "isCustom": false, "isHidden": false,
                            "model": ["id": model, "displayName": "D \(model)", "modalityOverride": 128]]
    if let uuid { e["uuid"] = uuid }
    return e
}
var bloatedEntries: [[String: Any]] = [entryJSON("A", "opus"), entryJSON("B", "speech-2.8-hd")]
for _ in 0..<5000 { bloatedEntries.append(entryJSON("B", "speech-2.8-hd")) }
bloatedEntries.append(entryJSON(nil, "legacy-no-uuid"))
bloatedEntries.append(entryJSON(nil, "legacy-no-uuid"))
bloatedEntries.append(entryJSON("B", "speech-2.8-hd", instance: "J"))
let bloated: [String: Any] = ["instances": [["id": "I"]], "modelEntries": bloatedEntries, "defaultPrimaryGroupId": "G"]
let bloatedData = try! JSONSerialization.data(withJSONObject: bloated)
if let healed = collapsingDuplicateModelEntries(in: bloatedData),
   let root = try? JSONSerialization.jsonObject(with: healed) as? [String: Any],
   let entries = root["modelEntries"] as? [[String: Any]] {
    checkEq("5004 entries -> 5 (uuid-less never merged; same uuid in another instance kept)", entries.count, 5)
    checkEq("the other copy fields are untouched", (entries[1]["model"] as? [String: Any])?["displayName"] as? String, "D speech-2.8-hd")
    check("other top-level keys survive", root["defaultPrimaryGroupId"] as? String == "G" && (root["instances"] as? [Any])?.count == 1)
    check("much smaller", healed.count * 100 < bloatedData.count)
} else {
    check("collapse produced a config", false)
}
check("nothing to collapse -> nil (file left as is)",
      collapsingDuplicateModelEntries(in: try! JSONSerialization.data(withJSONObject: ["modelEntries": [entryJSON("A", "x")]])) == nil)
check("not a config -> nil", collapsingDuplicateModelEntries(in: Data("[1,2]".utf8)) == nil)
check("corrupt bytes -> nil", collapsingDuplicateModelEntries(in: Data("{\"modelEntries\": [".utf8)) == nil)

// MARK: - 6. Source invariants

print("\n▶️  source invariants")
let here = URL(fileURLWithPath: #filePath)
let iosRoot = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
guard let store = try? String(contentsOf: iosRoot.appendingPathComponent("Providers/ProviderConfigStore.swift"), encoding: .utf8) else {
    print("  ❌ could not read ProviderConfigStore.swift"); exit(1)
}
check("replaceEntries merges existing copies first",
      store.contains("let existing = Self.collapsingRepeatedEntries(\n            config.modelEntries.filter { $0.providerInstanceId == instanceId })"))
check("a seed is kept by one pass only",
      store.contains("seeds: Set(templateModalityById.keys),") && !store.contains("preservedVoice"))
check("load merges copies", store.contains("config.modelEntries = collapsingRepeatedEntries(config.modelEntries)"))
check("both merges key on instance + uuid",
      store.contains("let key = \"\\(entry.providerInstanceId)/\\(entry.uuid)\"")
      && store.contains("let key = \"\\(entry[\"providerInstanceId\"] as? String ?? \"\")/\\(uuid)\""))
check("only a file past the size gate is collapsed",
      store.contains("static let bloatedConfigThreshold = 4 * 1024 * 1024")
      && store.contains("guard data.count > bloatedConfigThreshold,"))
check("the collapsed copy must decode before it replaces the file",
      (store.range(of: "guard (try? JSONDecoder().decode(ProviderConfig.self, from: healed)) != nil else {")?.lowerBound ?? store.endIndex)
      < (store.range(of: "try healed.write(to: url, options: .atomic)")?.lowerBound ?? store.startIndex))
check("loadGuarded's validation decode reads through the collapse",
      store.contains("guard let data = readConfigData(from: url) else {\n            logger.error(\"[RebootGuard]"))
check("load reads through the collapse", store.contains("guard let data = readConfigData(from: url),\n              var config = try? JSONDecoder()"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
