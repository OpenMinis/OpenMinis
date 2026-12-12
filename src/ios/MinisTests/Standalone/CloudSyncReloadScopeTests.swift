// [T-sync-reload-scope] Field logs 2026-10-13: every inbound iCloud batch
// posted .cloudSyncDidFetchChanges with no detail, and the open conversation
// reloaded + decoded all of its messages (2048 rows) even for batches holding
// only provider model entries or session files (~10,700 reloads, ~630 CPU s a
// day, each ending "hashSame=true"). SyncCore now says which sessions'
// messages a batch touched; a conversation reloads only for its own.
//
// The CloudSyncChangeScope block is cut out of SyncCore.swift and compiled
// here against minimal stand-ins for PortableRecord.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift CloudSyncReloadScopeTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let core = source("Agent/Sync/V2/SyncCore.swift")
let vm = source("Agent/Chat/AIChatViewModel.swift")
guard let block = between(core, "// BEGIN CloudSyncChangeScope", "// END CloudSyncChangeScope") else {
    print("❌ CloudSyncChangeScope block not found"); exit(1)
}

let harness = """
import Foundation
enum PortableFieldValue { case null, string(String) }
struct PortableRecord { let type: String; let fields: [String: PortableFieldValue] }
\(block)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
let A = "B196D6B9-6EE8-4E41-83BA-BBAD30F7E6FC", B = "FD704863-9C1A-4A7A-BE26-652FACFFC042"
func batch(_ recs: [(String, String?)], deletes: [String] = []) -> [String: Any] {
    var s = CloudSyncChangeScope()
    for (type, sid) in recs {
        let r = PortableRecord(type: type, fields: sid.map { ["sessionId": .string($0)] } ?? [:])
        s.noteApplied(type: type, sessionId: CloudSyncChangeScope.sessionId(of: r))
    }
    for d in deletes { s.noteDeleted(type: d) }
    return s.userInfo
}
func reload(_ sid: String, _ info: [String: Any]?) -> Bool { CloudSyncChangeScope.shouldReload(sessionId: sid, userInfo: info) }
// The field case: 50 provider model entries, no messages.
let pme = batch(Array(repeating: ("ProviderModelEntryV3", nil), count: 50))
out("pmeA", reload(A, pme)); out("pmeChanged", pme[CloudSyncChangeScope.messagesChangedKey]!)
// Session files and the session row of A, no messages.
let files = batch([("SessionFileV2", A), ("SessionV2", nil)])
out("filesA", reload(A, files))
// Messages of A only.
let msgA = batch([("MessageV2", A), ("MessageV2", A), ("ProviderModelEntryV3", nil)])
out("msgA_A", reload(A, msgA)); out("msgA_B", reload(B, msgA))
// Compact marker of B.
let cmB = batch([("CompactMarkerV2", B)])
out("cmB_B", reload(B, cmB)); out("cmB_A", reload(A, cmB))
// A message delete has no session: everyone checks.
let del = batch([], deletes: ["MessageV2"])
out("delA", reload(A, del)); out("delB", reload(B, del))
// A message without a sessionId field: everyone checks.
let noSid = batch([("MessageV2", nil)])
out("noSidA", reload(A, noSid))
// Legacy posters (v1 engine, backup import, debug RPC): no userInfo.
out("legacy", reload(A, nil)); out("legacyEmpty", reload(A, [:]))
// Case of the session id does not matter.
out("case", reload(A.lowercased(), msgA))
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("syncscope_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["swift", mainFile.path]
let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
try? p.run()
let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
p.waitUntilExit()
guard p.terminationStatus == 0 else { print("❌ harness failed\n\(output)"); exit(1) }
var r: [String: String] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

print("1. Batches that do not touch a conversation's messages")
check("50 provider model entries (the field case): no reload, messagesChanged=false",
      r["pmeA"] == "false" && r["pmeChanged"] == "false")
check("session files + a session row: no reload", r["filesA"] == "false")

print("\n2. Batches that do")
check("messages of A reload A only", r["msgA_A"] == "true" && r["msgA_B"] == "false")
check("a compact marker of B reloads B only", r["cmB_B"] == "true" && r["cmB_A"] == "false")
check("a message delete (no session known) reloads everyone", r["delA"] == "true" && r["delB"] == "true")
check("a message with no sessionId field reloads everyone", r["noSidA"] == "true")
check("session id case does not matter", r["case"] == "true")

print("\n3. Fallback")
check("a post with no userInfo, or without the scope keys, reloads as before",
      r["legacy"] == "true" && r["legacyEmpty"] == "true")

print("\n4. Wiring")
check("SyncCore posts the scope as userInfo",
      core.contains("NotificationCenter.default.post(name: .cloudSyncDidFetchChanges, object: nil,\n                                                userInfo: scope.userInfo)"))
check("applied records and deletes both feed the scope",
      core.contains("scope.noteApplied(type: record.id.type, sessionId: CloudSyncChangeScope.sessionId(of: record))")
      && core.contains("scope.noteDeleted(type: deleteId.type)"))
let observer = between(vm, "forName: .cloudSyncDidFetchChanges, object: nil, queue: .main", "ChatScrollActivity.runWhenStill") ?? ""
check("the conversation checks the scope before anything else (incl. the deferred-reload flag)",
      observer.contains("CloudSyncChangeScope.shouldReload(sessionId: sid, userInfo: note.userInfo)")
      && observer.range(of: "shouldReload")!.lowerBound < observer.range(of: "pendingSyncReloadOnIdle = true")!.lowerBound)

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
