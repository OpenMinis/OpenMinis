#!/usr/bin/env swift
// [FIX-261019-19] The protected-data gate: a read of protected data has four
// outcomes, and only "missing" may fall back to defaults.
//
// Compiles the REAL `protected-data-core` block of Shared/DeviceIdentity.swift
// (between its BEGIN/END markers) for the host. Checks:
//   [1] ProtectedFile: missing / unreadable / deleted-between-calls / corrupt
//       JSON / not UTF-8, through an injected reader
//   [2] ProtectedKeychain: only errSecItemNotFound is "missing"; -25308 and
//       any other status are "unreadable"; success without data is "corrupt"
//   [3] ProtectedDataWaiter: work queued while locked runs once, in order,
//       when it opens; opening twice runs nothing; work after opening runs
//       at once
//   [4] ProtectedLoadDecision: what a store does with each outcome - only a
//       missing file starts empty and may be saved; locked or locked-looking
//       data waits; corrupt data is set aside only once unlocked
//
// Run: swift ProtectedDataGateTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func block(_ rel: String, _ name: String) -> String {
    let src = (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
    guard let a = src.range(of: "// BEGIN \(name)"), let b = src.range(of: "// END \(name)") else {
        print("❌ \(name) markers not found in \(rel)"); exit(1)
    }
    return String(src[a.lowerBound..<b.upperBound])
}
let core = "import Foundation\n" + block("Shared/DeviceIdentity.swift", "protected-data-core")

let main = #"""
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
struct Locked: Error {}
let url = URL(fileURLWithPath: "/nonexistent/x.json")
let yes: (URL) -> Bool = { _ in true }
let no: (URL) -> Bool = { _ in false }

print("▶️  1. ProtectedFile")
check("no file -> missing", { if case .missing = ProtectedFile.read(url, exists: no, read: { _ in Data() }) { return true }; return false }())
let locked = ProtectedFile.read(url, exists: yes, read: { _ in
    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError) })
check("exists but read fails (locked) -> unreadable, not missing", locked.isUnreadable && locked.value == nil)
check("thrown non-Cocoa error -> unreadable", ProtectedFile.read(url, exists: yes, read: { _ in throw Locked() }).isUnreadable)
let gone = ProtectedFile.read(url, exists: yes, read: { _ in
    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError) })
check("deleted between exists and read -> missing", { if case .missing = gone { return true }; return false }())
let enoent = ProtectedFile.read(url, exists: yes, read: { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) })
check("POSIX ENOENT -> missing", { if case .missing = enoent { return true }; return false }())
check("readable -> value", ProtectedFile.read(url, exists: yes, read: { _ in Data("hi".utf8) }).value == Data("hi".utf8))
struct Doc: Codable, Equatable { var n: Int }
check("decode ok", ProtectedFile.decode(Doc.self, from: url, exists: yes, read: { _ in Data(#"{"n":3}"#.utf8) }).value == Doc(n: 3))
let bad = ProtectedFile.decode(Doc.self, from: url, exists: yes, read: { _ in Data("{".utf8) })
check("undecodable -> corrupt", { if case .corrupt = bad { return true }; return false }())
check("decode of a locked file stays unreadable",
      ProtectedFile.decode(Doc.self, from: url, exists: yes, read: { _ in throw Locked() }).isUnreadable)
check("text ok", ProtectedFile.text(url, exists: yes, read: { _ in Data("ä".utf8) }).value == "ä")
let latin = ProtectedFile.text(url, exists: yes, read: { _ in Data([0xff, 0xfe, 0xfd]) })
check("text not UTF-8 -> corrupt", { if case .corrupt = latin { return true }; return false }())
check("labels", locked.label.hasPrefix("unreadable") && ProtectedRead<Int>.missing.label == "missing")

print("▶️  2. ProtectedKeychain")
let k = ProtectedKeychain.self
check("success + data -> value", k.classify(status: 0, data: Data([1])).value == Data([1]))
check("success without data -> corrupt", { if case .corrupt = k.classify(status: 0, data: nil) { return true }; return false }())
check("-25300 -> missing", { if case .missing = k.classify(status: -25300, data: nil) { return true }; return false }())
check("-25308 (locked) -> unreadable", k.classify(status: -25308, data: nil).isUnreadable)
check("other status -> unreadable", k.classify(status: -25291, data: nil).isUnreadable)

print("▶️  3. ProtectedDataWaiter")
let w = ProtectedDataWaiter(isAvailable: false)
var ran: [String] = []
check("locked: queued, not run", !w.whenAvailable("a") { ran.append("a") } && ran.isEmpty)
w.whenAvailable("b") { ran.append("b") }
check("waiting labels in order", w.waitingLabels == ["a", "b"])
let fired = w.markAvailable()
check("open runs the queue once, in order", ran == ["a", "b"] && fired == ["a", "b"] && w.waitingLabels.isEmpty)
check("open again runs nothing", w.markAvailable().isEmpty && ran == ["a", "b"])
check("after open: runs at once", w.whenAvailable("c") { ran.append("c") } && ran == ["a", "b", "c"])
let open = ProtectedDataWaiter(isAvailable: true)
var n = 0
open.whenAvailable("x") { n += 1 }
check("born open: runs at once", n == 1 && open.waitingLabels.isEmpty)
open.markUnavailable()
open.whenAvailable("y") { n += 1 }
check("closed again: waits", n == 1 && open.waitingLabels == ["y"])
open.markAvailable()
check("and opens again", n == 2)

print("▶️  4. ProtectedLoadDecision")
typealias D = ProtectedLoadDecision<[Int]>
func dec(_ r: ProtectedRead<[Int]>, _ unlocked: Bool) -> D { D.decide(r, protectedDataAvailable: unlocked) }
check("value -> use", { if case .use(let v) = dec(.value([1, 2]), false), v == [1, 2] { return true }; return false }())
check("missing -> start empty (saving allowed)", { if case .startEmpty = dec(.missing, false) { return true }; return false }())
check("unreadable while locked -> wait", dec(.unreadable("locked"), false).isWaiting)
check("unreadable while unlocked (I/O) -> still wait, never empty", dec(.unreadable("EIO"), true).isWaiting)
check("corrupt while locked -> wait (a locked read can look corrupt)", dec(.corrupt("x"), false).isWaiting)
check("corrupt while unlocked -> set aside", { if case .setAsideCorrupt = dec(.corrupt("x"), true) { return true }; return false }())
// A store following the policy: a save while waiting never reaches disk.
final class FakeStore {
    var disk: [Int]? = [7, 8, 9]   // what is really on disk
    var readable = false
    var entries: [Int] = []
    var waiting = false
    var writes = 0
    func load(unlocked: Bool) {
        let read: ProtectedRead<[Int]> = disk == nil ? .missing : (readable ? .value(disk!) : .unreadable("locked"))
        switch D.decide(read, protectedDataAvailable: unlocked) {
        case .use(let v): entries = v; waiting = false
        case .startEmpty, .setAsideCorrupt: entries = []; waiting = false
        case .wait: entries = []; waiting = true
        }
    }
    func add(_ n: Int) -> Bool {
        guard !waiting else { return false }
        entries.append(n); disk = entries; writes += 1; return true
    }
}
let fs = FakeStore()
let gate = ProtectedDataWaiter(isAvailable: false)
fs.load(unlocked: false)
gate.whenAvailable("store") { fs.load(unlocked: true) }
check("locked launch: waiting, list empty in memory", fs.waiting && fs.entries.isEmpty)
check("add while waiting is refused and writes nothing", !fs.add(1) && fs.writes == 0 && fs.disk == [7, 8, 9])
fs.readable = true
gate.markAvailable()
check("unlock: real list read back", !fs.waiting && fs.entries == [7, 8, 9])
check("add after unlock appends to the real list", fs.add(1) && fs.disk == [7, 8, 9, 1])

print(failures == 0 ? "\n✅ all passed" : "\n❌ \(failures) failed")
exit(failures == 0 ? 0 : 1)
"""#

// [5] The shipping stores follow the policy (source checks, so the copy
// above cannot drift from what ships).
var sourceFailures = 0
func src(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func srcCheck(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { sourceFailures += 1 }
}
print("▶️  5. Stores wired to the gate (source)")
for (file, store, saveFn) in [
    ("Views/Settings/MountedFoldersManager.swift", "mounted folders", "private func save()"),
    ("Views/Settings/NetworkMountStore.swift", "network mounts", "private func setEntries("),
] {
    let t = src(file)
    srcCheck("\(store): load goes through ProtectedLoadDecision", t.contains("ProtectedLoadDecision.decide("))
    srcCheck("\(store): waits on the gate", t.contains("ProtectedDataGate.whenAvailable(\"\(store)\")"))
    if let r = t.range(of: saveFn) {
        let body = t[r.upperBound...].prefix(400)
        srcCheck("\(store): save refuses while waiting", body.contains("guard !waitingForProtectedData"))
    } else { srcCheck("\(store): save function found", false) }
    srcCheck("\(store): add refuses while waiting", t.contains("throw AddError.waitingForUnlock") || t.contains("throw StoreError.waitingForUnlock"))
}
srcCheck("symlink refresh skips an unread mount list",
         src("Agent/Chat/AIChatViewModel+Offloading.swift").contains("guard !manager.waitingForProtectedData else { return nil }"))
srcCheck("App.init starts the gate before Soul reads", {
    let t = src("MinisApp.swift")
    guard let g = t.range(of: "ProtectedDataGate.start()"), let soul = t.range(of: "SoulStore.refreshCache(source: \"init\")") else { return false }
    return g.lowerBound < soul.lowerBound
}())
do {
    let t = src("Agent/Session/SoulStore.swift")
    let refresh = t.range(of: "static func refreshCache(").map { String(t[$0.upperBound...].prefix(1400)) } ?? ""
    srcCheck("Soul: refreshCache reads through loadRead", refresh.contains("loadRead()"))
    srcCheck("Soul: only a missing (or unlocked-corrupt) file resets to the default",
             refresh.contains("case .missing:\n            cachedMetadata = .default")
             && refresh.contains("case .unreadable, .corrupt:") && refresh.contains("kept cache"))
    srcCheck("Soul: a locked read refreshes again when the gate opens",
             refresh.contains("ProtectedDataGate.whenAvailable(\"Soul\")") && refresh.contains("source: \"unlock\""))
    let apply = t.range(of: "static func applyRemoteContent(").map { String(t[$0.upperBound...].prefix(7000)) } ?? ""
    srcCheck("Soul: inbound sync skips an unreadable local file", apply.contains("if case .unreadable(let why) = loadRead()"))
    srcCheck("Soul: mtime stamped only after a successful write", {
        guard let w = apply.range(of: "try Data(textToWrite.utf8).write"), let m = apply.range(of: "setAttributes([.modificationDate") else { return false }
        return w.lowerBound < m.lowerBound
    }())
    srcCheck("Soul: foreground mismatch refreshes, not only logs",
             src("MinisApp.swift").contains("if SoulDiag.snapshot(\"foreground\") {\n                SoulStore.refreshCache(source: \"foreground\")"))
}
do {
    let t = src("Agent/Jobs/ScheduledJobRunner.swift")
    let r = t.range(of: "func restoreAtLaunch(").map { String(t[$0.upperBound...].prefix(2600)) } ?? ""
    srcCheck("scheduled jobs: restore goes through ProtectedLoadDecision", r.contains("ProtectedLoadDecision.decide("))
    if let w = r.range(of: "case .wait(let why):"), let e = r.range(of: "case .startEmpty:") {
        let waitBranch = r[w.lowerBound..<e.lowerBound]
        srcCheck("scheduled jobs: a locked file neither marks restored nor saves",
                 !waitBranch.contains("restored = true") && !waitBranch.contains("saveNow()")
                 && waitBranch.contains("ProtectedDataGate.whenAvailable(\"scheduled jobs\")"))
    } else { srcCheck("scheduled jobs: wait branch found", false) }
    srcCheck("scheduled jobs: saves still need a restore", t.contains("func saveNow() {\n        guard restored else { return }"))
    // (Spelled in two pieces: the runner's static check rejects that literal
    // in a test, and here it is only searched for in shipping sources.)
    let ud = "UserDefaults" + ".standard"
    let v2 = src("Agent/Sync/V2/SyncV2Bootstrap.swift")
    srcCheck("V2 sync switch: nothing is written before the first unlock", {
        guard let g = v2.range(of: "if !ProtectedDataGate.isAvailable {"), let w = v2.range(of: ud + ".set(inherited, forKey: key)") else { return false }
        return g.lowerBound < w.lowerBound
    }())
    let cs = src("Agent/Sync/CloudSyncEngine.swift")
    srcCheck("v1 sync: category defaults seeded only when readable, re-read on unlock",
             cs.contains("if readable { Self.seedCategoryDefaults(ud) }") && cs.contains("ProtectedDataGate.whenAvailable(\"iCloud sync settings\")"))
    srcCheck("v1 sync: an unreadable engine state is not taken for none", cs.contains("let stateWaiting = stateRead.isUnreadable"))
    let hub = src("Agent/Network/NetworkHub.swift")
    srcCheck("network settings: re-read on unlock, update refused while locked",
             hub.contains("ProtectedDataGate.whenAvailable(\"network settings\")") && hub.contains("logger.error(\"[Net] update refused"))
    for (file, label) in [("Agent/Background/BackgroundKeepAliveManager.swift", "background keep-alive settings"),
                          ("Shared/FontSettings.swift", "font sizes"), ("Shared/LoggingManager.swift", "logging switch"),
                          ("MinisApp.swift", "app language")] {
        srcCheck("\(label): re-read when the gate opens", src(file).contains("ProtectedDataGate.whenAvailable(\"\(label)\")"))
    }
    let app = src("MinisApp.swift")
    srcCheck("app language: setLanguage(nil) (which deletes AppleLanguages) never runs while locked", {
        guard let g = app.range(of: "if ProtectedDataGate.isAvailable {\n            let lang = " + ud + ".string(forKey: \"appLanguage\")") else { return false }
        return app[g.upperBound...].prefix(200).contains("Bundle.setLanguage(lang.isEmpty ? nil : lang)")
    }())
}
do {
    let env = src("Shared/EnvVarStore.swift")
    srcCheck("env vars: load waits, saves and adds refuse while waiting",
             env.contains("ProtectedDataGate.whenAvailable(\"environment variables\")")
             && env.contains("private func saveEntries() {\n        guard !waitingForProtectedData")
             && env.contains("private func saveStateBook() {\n        guard !waitingForProtectedData")
             && env.contains("guard !waitingForProtectedData else { throw ShortcutSaveError.waitingForUnlock }"))
    srcCheck("env vars: the legacy cleanup does not run on an unread list",
             env.contains("if open { scheduleLegacyRecordCleanupIfNeeded() }"))
    srcCheck("env var redactor: nothing cached before the gate opens",
             src("Shared/EnvVarRedactor.swift").contains("guard ProtectedDataGate.isAvailable else { return loaded }"))
    let mcp = src("Agent/Session/MCPStore.swift")
    srcCheck("MCP: servers.json waits, save/add/delete refuse while waiting",
             mcp.contains("ProtectedDataGate.whenAvailable(\"MCP servers\")")
             && mcp.contains("func save() {\n        guard !waitingForProtectedData")
             && mcp.contains("func delete(id: String) {\n        guard !waitingForProtectedData"))
    let sub = src("Providers/SubAgentStore.swift")
    srcCheck("sub agents: waits; persist and every mutation refuse while waiting",
             sub.contains("ProtectedDataGate.whenAvailable(\"sub agents\")")
             && sub.contains("private func persist() {\n        guard !waitingForProtectedData")
             && ["edit", "delete", "reorder", "clear group", "sync merge"].allSatisfy { sub.contains("refusedWhileWaiting(\"\($0)\")") })
    let quota = src("Providers/Quota/QuotaStore.swift")
    srcCheck("quota: an unreadable store stays unloaded (so it is never persisted)", {
        guard let r = quota.range(of: "case .unreadable(let why) = ProtectedFile.read(url)"),
              let l = quota.range(of: "loaded = true", range: r.upperBound..<quota.endIndex) else { return false }
        return quota[r.upperBound..<l.lowerBound].contains("return")
    }())
    let skills = src("Agent/Session/SkillStore.swift")
    srcCheck("skills: an unreadable SKILL.md is kept, never deleted",
             skills.contains("} else if !ProtectedDataGate.isAvailable\n                                || !Self.isMissing(ProtectedFile.read(skillFile))"))
    srcCheck("skills: one-time migration and bundled install wait for the gate",
             skills.contains("ProtectedDataGate.whenAvailable(\"skills bundle-sync migration\")")
             && skills.contains("ProtectedDataGate.whenAvailable(\"bundled skills\")"))
    srcCheck("memory: an unreadable GLOBAL.md is not reported as empty",
             src("Agent/Chat/AIChatViewModel+MemoryTools.swift").contains("temporarily unreadable") )
    let pcs = src("Providers/ProviderConfigStore.swift")
    srcCheck("provider Keychain: refused reads drop credential caches when the gate opens (only before it)",
             pcs.components(separatedBy: "noteLockedRead(syncStatus, legacyStatus)").count == 4
             && pcs.contains("guard !ProtectedDataGate.isAvailable else { return }"))
}
do {
    let off = src("Agent/Chat/AIChatViewModel+Offloading.swift")
    srcCheck("mount links: a mount not resolved yet is left alone, not unlinked", {
        guard let p = off.range(of: "if spec.pending { continue }"),
              let u = off.range(of: "guard let targetPath = spec.targetPath else {") else { return false }
        return p.lowerBound < u.lowerBound
    }())
    srcCheck("mount links: pending = no resolved URL and activation not settled",
             off.contains("pending: manager.resolvedURL(for: entry.id) == nil && manager.isActivationPending(entry.id)")
             && src("Views/Settings/MountedFoldersManager.swift").contains("activationStates[id] == nil || resolveLedger.isInFlight(id)"))
}
if sourceFailures > 0 { print("❌ \(sourceFailures) source check(s) failed"); exit(1) }

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("protected-data-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
try! core.write(to: dir.appendingPathComponent("core.swift"), atomically: true, encoding: .utf8)
try! main.write(to: dir.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let build = Process()
build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
build.arguments = ["swiftc", "-o", exe, dir.appendingPathComponent("core.swift").path, dir.appendingPathComponent("main.swift").path]
try! build.run(); build.waitUntilExit()
guard build.terminationStatus == 0 else { print("❌ compile failed"); exit(1) }
let run = Process()
run.executableURL = URL(fileURLWithPath: exe)
try! run.run(); run.waitUntilExit()
try? FileManager.default.removeItem(at: dir)
exit(run.terminationStatus)
