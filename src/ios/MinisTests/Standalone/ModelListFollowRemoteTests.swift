// Tests for [FIX-261103-02]: a refresh follows the provider's list.
//
// A real, complete answer aligns the stored list with it: listed models are
// added or updated, unlisted ones are deleted at once. Failures, empty lists,
// lists that are not the provider's and lists that are not whole delete nothing.
// User-added models and voice seeds are never deleted. References follow, except
// when the list more than halved. A selector whose group lost its last member is
// repaired.
//
// Compiles the real ModelListReconcile block and ModelListParsing.
// Standalone: `swift ModelListFollowRemoteTests.swift` from this directory.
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

let store = source("Providers/ProviderConfigStore.swift")
let openai = source("Providers/OpenAI/OpenAIModelsAPI.swift")
let reconcile = block(store, "ModelListReconcile")
let parsing = block(openai, "ModelListParsing")
let outcome = block(store, "ModelRefreshOutcome")
check("blocks found", !reconcile.isEmpty && !parsing.isEmpty && !outcome.isEmpty)

let harness = "import Foundation\nstruct LLMModel {}\n" + parsing + "\n" + reconcile + "\n" + outcome + #"""

typealias R = ModelListReconcile
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "FAIL \(l)"); if !ok { fails += 1 } }
func S(_ id: String, custom: Bool = false) -> R.Stored { R.Stored(modelId: id, isCustom: custom) }
func del(_ stored: [R.Stored], _ listed: [String], seeds: Set<String> = [], _ a: ModelListAuthority = .complete) -> Set<String> {
    R.modelIdsToDelete(stored: stored, listed: Set(listed), seeds: seeds, authority: a)
}

print("[1] what a complete list deletes")
CHECK("part of the list gone: exactly those", del([S("a"), S("b"), S("c")], ["a"]) == ["b", "c"])
CHECK("the same list: nothing", del([S("a"), S("b")], ["b", "a"]) == [])
CHECK("a new model deletes nothing", del([S("a")], ["a", "new"]) == [])
CHECK("a user-added model stays", del([S("a"), S("mine", custom: true)], ["a"]) == [])
CHECK("a voice seed stays", del([S("a"), S("speech")], ["a"], seeds: ["speech"]) == [])
CHECK("a listed user-added model is not a deletion", del([S("mine", custom: true)], ["mine"]) == [])
print("[2] what anything less deletes")
CHECK("a partial list deletes nothing", del([S("a"), S("b")], ["a"], .partial) == [])
CHECK("an empty list deletes nothing, even called complete", del([S("a"), S("b")], [], .complete) == [])
print("[3] shrink guard")
CHECK("4 models, 1 listed: suspicious", R.isSuspiciousShrink(existingCount: 4, listedCount: 1))
CHECK("4 models, 2 listed: exactly half is not", !R.isSuspiciousShrink(existingCount: 4, listedCount: 2))
CHECK("3 models, 1 listed: too few to judge", !R.isSuspiciousShrink(existingCount: 3, listedCount: 1))
CHECK("12 models, 11 listed: ordinary", !R.isSuspiciousShrink(existingCount: 12, listedCount: 11))
print("[4] selectors whose group emptied")
func P(_ p: R.Pointer, at: String? = "g", emptied: Set<String> = ["g"], c: [String] = [], o: [String] = []) -> R.PointerRepair {
    R.pointerRepair(p, pointsAt: at, emptied: emptied, candidates: c, otherGroups: o)
}
CHECK("a group that still has members: nothing happens", P(.main, emptied: ["x"], c: ["e"]) == .keep)
CHECK("no selector: nothing happens", P(.main, at: nil, c: ["e"]) == .keep)
CHECK("Main takes the best model left on the provider", P(.main, c: ["best", "next"], o: ["h"]) == .refill("best"))
CHECK("Main with none moves to a group with members", P(.main, o: ["h"]) == .repoint("h"))
CHECK("Main with nothing at all clears", P(.main) == .clear)
CHECK("Vision takes an image-capable model", P(.vision, c: ["see"]) == .refill("see"))
CHECK("Vision never moves to a group nobody checked for vision", P(.vision, o: ["h"]) == .clear)
CHECK("Light clears, even with candidates", P(.light, c: ["e"], o: ["h"]) == .clear)
CHECK("voice clears, back to the system voice", P(.voice, c: ["e"], o: ["h"]) == .clear)
print("[5] which failures keep the list")
typealias F = ModelRefreshFallback
for (name, threw) in [("401/timeout/parse failure", true), ("empty list", false)] {
    CHECK("\(name) with models stored: kept",
          F.decide(vendorThrew: threw, isThirdParty: false, localEntryCount: 5, catalogCount: 9, builtInCount: 9) == .kept)
}
print("[6] a list that says it is cut short")
func M(_ s: String) -> Bool { ModelListParsing.hasMorePages(Data(s.utf8)) }
CHECK("plain OpenAI shape: complete", !M(#"{"object":"list","data":[{"id":"a"}]}"#))
CHECK("Anthropic has_more false: complete", !M(#"{"data":[{"id":"a"}],"has_more":false,"last_id":"a"}"#))
CHECK("Anthropic has_more true", M(#"{"data":[{"id":"a"}],"has_more":true}"#))
CHECK("Gemini nextPageToken", M(#"{"models":[{"name":"a"}],"nextPageToken":"x"}"#))
CHECK("an empty token: complete", !M(#"{"models":[],"nextPageToken":""}"#))
CHECK("a gateway's next URL", M(#"{"data":[],"next":"https://x/models?page=2"}"#))
CHECK("null next: complete", !M(#"{"data":[{"id":"a"}],"next":null}"#))
CHECK("a total above the page", M(#"{"data":[{"id":"a"}],"total":40}"#))
CHECK("a total that matches: complete", !M(#"{"data":[{"id":"a"}],"total":1}"#))
CHECK("nested one level down", M(#"{"data":{"models":[{"id":"a"}],"has_more":true}}"#))
CHECK("a bare array: complete", !M(#"[{"id":"a"}]"#))
exit(fails == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("model-list-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("the real blocks compile standalone", cc == 0)
if cc != 0 { print(ccOut.prefix(1500)) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("rule checks all pass", status == 0 && !out.contains("FAIL "))
}

print("[7] source guards")
check("the outcome of a refresh decides the authority, not a default",
      store.contains("authority: result.authority, caller: caller)"))
check("only a non-empty provider answer is complete",
      store.contains("authority: complete ? .complete : .partial)"))
check("a substitute list is partial by default", store.contains("var authority: ModelListAuthority = .partial"))
check("deletions leave V3 tombstones and both record ids",
      store.contains("Self.recordTombstone(in: &config.deletedModelEntries, ids: Array(prunedEntryIds))")
      && store.contains("recordId: entry.id, operation: \"delete\"") && store.contains("recordId: entry.uuid, operation: \"delete\""))
check("a model that came back loses its tombstone",
      store.contains("config.deletedModelEntries.removeAll { survivingEntryIds.contains($0.id) }"))
check("group member removals are stamped for the peers' union merge",
      store.contains("config.modelGroups[i].removedMembers[id] = now"))
check("a listed user-added model stays user-added", store.contains("isCustom: prior?.isCustom ?? false,"))
check("Codex falls back to its own list, not the API-key one", store.contains("LLMModel.allOpenAICodexOAuth : instance.providerType.builtInModels"))
check("the absence grace is gone",
      !store.contains("absentSince") && !store.contains("modelAbsenceGrace")
      && !source("Providers/ModelEntry.swift").contains("absentSince")
      && !source("Views/Providers/ProviderInstanceDetailView.swift").contains("isUnavailableFromProvider")
      && !source("Localizable.xcstrings").contains("Not listed by provider"))
print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
