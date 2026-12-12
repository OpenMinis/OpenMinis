#!/usr/bin/env swift
// [OpenMinis#445] `minis-scheduled create --model` only took a bare entry id
// (`<instanceId>/<modelId>`) and stored it unchecked: `entry:<id>` (the form
// `minis-config get session.primaryModel` prints) or a bare model id matched
// no entry and the fire quietly ran on the default model. Android had the
// mirror bug. Both now accept the same forms and refuse the rest at create time.
//
//   [1] the shipping ModelSourceRef block, compiled standalone: every input form
//   [2] source guards: minis-scheduled create resolves through it, --model is
//       refused for non-new targets, the runner reads old jobs through it,
//       minis-config still parses through it, help and list say the same thing
//
// Run: swift ScheduledModelSourceTests.swift   (needs swiftc)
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
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let builtins = source("Shared/Config/ConfigRegistry+Builtins.swift")
guard let block = between(builtins, "// BEGIN ModelSourceRef", "// END ModelSourceRef") else {
    print("❌ ModelSourceRef block not found in ConfigRegistry+Builtins.swift"); exit(1)
}

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(label)"); if !ok { fails += 1 } }

let entries = [
    ModelSourceRef.Entry(id: "inst-oauth/claude-opus", modelId: "claude-opus", visible: true),
    ModelSourceRef.Entry(id: "inst-key/claude-opus", modelId: "claude-opus", visible: true),
    ModelSourceRef.Entry(id: "inst-key/flash", modelId: "flash", visible: true),
    ModelSourceRef.Entry(id: "inst-key/old", modelId: "old", visible: false),
]
let groups = ["g1"]
// A legacy random uuid that the store maps to its current composite id.
let normalize: (String) -> String = { $0 == "LEGACY-UUID" ? "inst-key/flash" : $0 }
func sched(_ raw: String) -> Result<ModelSourceRef, ModelSourceRef.Failure> {
    ModelSourceRef.resolve(raw, entries: entries, groupIds: groups, normalize: normalize, allowBare: true)
}
func config(_ raw: String) -> Result<ModelSourceRef, ModelSourceRef.Failure> {
    ModelSourceRef.resolve(raw, entries: entries, groupIds: groups, normalize: normalize, allowBare: false)
}
func message(_ r: Result<ModelSourceRef, ModelSourceRef.Failure>) -> String {
    if case .failure(let f) = r { return f.message }
    return ""
}

print("[1] minis-scheduled --model")
CHECK("entry: pins that exact entry", (try? sched("entry:inst-key/claude-opus").get()) == .entry("inst-key/claude-opus"))
CHECK("a bare entry id is the same", (try? sched("inst-oauth/claude-opus").get()) == .entry("inst-oauth/claude-opus"))
CHECK("a legacy entry ref is normalized", (try? sched("entry:LEGACY-UUID").get()) == .entry("inst-key/flash"))
CHECK("a hidden entry named exactly is accepted", (try? sched("entry:inst-key/old").get()) == .entry("inst-key/old"))
CHECK("a bare model id served by one visible entry pins it", (try? sched("flash").get()) == .entry("inst-key/flash"))
let amb = message(sched("claude-opus"))
CHECK("a bare model id served by two instances is refused, listing both",
      amb.contains("2 model entries") && amb.contains("entry:inst-oauth/claude-opus") && amb.contains("entry:inst-key/claude-opus"))
CHECK("a model id only a hidden entry serves is not guessed", message(sched("old")).contains("minis-config get models"))
CHECK("group: names a group", (try? sched("group:g1").get()) == .group("g1"))
CHECK("unknown entry is refused", message(sched("entry:nope/x")).contains("nope/x"))
CHECK("unknown group is refused", message(sched("group:nope")).contains("nope"))
CHECK("unknown bare id is refused", message(sched("no-such")).contains("minis-config get models"))
CHECK("empty forms are refused", !message(sched("entry:")).isEmpty && !message(sched("group:")).isEmpty && !message(sched("  ")).isEmpty)
CHECK("surrounding whitespace is ignored", (try? sched(" entry:inst-key/flash ").get()) == .entry("inst-key/flash"))
CHECK("display reads back in the CLI's words", ModelSourceRef.entry("a/b").display == "entry:a/b" && ModelSourceRef.group("g").display == "group:g")

print("[1b] minis-config session.primaryModel keeps its grammar")
CHECK("entry: still accepted", (try? config("entry:inst-key/flash").get()) == .entry("inst-key/flash"))
CHECK("group: still accepted", (try? config("group:g1").get()) == .group("g1"))
CHECK("a bare form is still refused", message(config("inst-key/flash")).contains("Expected `entry:<uuid>` or `group:<id>`"))
CHECK("unknown entry message unchanged", message(config("entry:zz")).hasPrefix("Unknown model entry id: zz"))
CHECK("unknown group message unchanged", message(config("group:zz")) == "Unknown group id: zz")
exit(fails == 0 ? 0 : 1)
"""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("model-source-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("ModelSourceRef block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("resolver checks all pass", status == 0 && !out.contains("❌"))
}

print("[2] source guards")
let bridge = source("NativeOffloads/ScheduledOffloadBridge.swift")
check("create resolves --model through ModelSourceRef", bridge.contains("ModelSourceRef.resolve("))
check("the raw flag is no longer stored as the entry id", !bridge.contains("let modelEntryId = str(\"model\")"))
check("--model is refused for targets other than new", bridge.contains("--model only applies to --target new"))
check("group: is refused on iOS until a job can carry a group", bridge.contains("group:<id> is not supported for scheduled tasks on iOS yet"))
let runner = source("Agent/Jobs/ScheduledJobRunner.swift")
check("the runner reads an older job's --model through ModelSourceRef", runner.contains("ModelSourceRef.resolve("))
check("the binding is written for the entry actually resolved", runner.contains("primarySource: .directEntry(modelEntryId: pinned.id)"))
check("minis-config parses through the same block", builtins.contains("ModelSourceRef.resolve(s,"))
check("help names the accepted forms", source("NativeOffloads/ScheduledOffload.m").contains("[--model entry:<id>|<entry_id>|<model_id>]"))
check("list shows the model in the CLI's words", source("Agent/Jobs/AgentJobRegistry.swift").contains("d[\"model\"] = \"entry:\\(entryId)\""))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
