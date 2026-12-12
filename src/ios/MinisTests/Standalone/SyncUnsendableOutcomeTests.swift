#!/usr/bin/env swift
// [FIX-261107-12] (INV-261107-04) Duo's upload queue was stuck for a week:
// 100 SessionFileV2 rows from 10-31 (paths under workspace/livedev/build/...,
// record names over CloudKit's 255-byte limit) were skipped by the transport
// with NO outcome on every send. Their dirty rows were never cleared, the next
// batch (oldest first) took the same 100 again every 20 s, and the 26k rows
// behind them - a restored SOUL.md and GLOBAL.md among them - never left.
//
// Now every record the transport can never send (invalid name, no zone,
// CKRecord.ID rejecting the name), save or delete, is reported as
// .permanentFailure, which SyncCore already answers by clearing the dirty row.
//
// Run: swift SyncUnsendableOutcomeTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ begin: String, _ end: String) -> String? {
    guard let b = s.range(of: begin), let e = s.range(of: end, range: b.upperBound..<s.endIndex) else { return nil }
    return String(s[b.upperBound..<e.lowerBound])
}
let transport = source("Agent/Sync/V2/ICloudSharedZoneTransport.swift")
let core = source("Agent/Sync/V2/SyncCore.swift")

print("▶️  the name that got stuck is really invalid")
guard let validator = between(transport, "    static func isValidCKRecordName(_ name: String) -> Bool {", "\n    }\n") else {
    print("❌ isValidCKRecordName not found"); exit(1)
}
// Re-evaluate the shipping rule on a Duo-shaped name (a 36-char session id and a deep path).
let path = "workspace/livedev/build/guests/" + String(repeating: "AwesomeGuestModule/", count: 12) + "main.o"
let name = "SessionFileV2:1FDA3A7B-A7B0-439D-8988-B16F98C929AD:" + path
check("the shipping rule still caps names at 255 bytes", validator.contains("name.utf8.count <= 255"))
check("a Duo-shaped SessionFile name is over the cap (\(name.utf8.count) bytes)", name.utf8.count > 255)

print("\n▶️  every skip reports a permanent failure")
guard let send = between(transport, "func send(_ batch: SyncOutboundBatch, trigger: SyncSendTrigger) async throws -> [SyncOutcome] {",
                         "let recordCount = pendingRecords.count") else {
    print("❌ send(_:trigger:) not found"); exit(1)
}
let skips: [(String, String)] = [
    ("no zone mapping for type=", "Self.recordUnsendable(portable.id, reason: \"no zone mapping\", into: &pendingOutcomes)"),
    ("skipping invalid recordName for save:", "Self.recordUnsendable(portable.id, reason: \"invalid record name"),
    ("CKRecord.ID threw for save recordName", "Self.recordUnsendable(portable.id, reason: \"CKRecord.ID rejected the name\""),
    ("delete: no zone mapping for type=", "Self.recordUnsendable(d, reason: \"no zone mapping\", into: &pendingOutcomes)"),
    ("skipping invalid recordName for delete:", "Self.recordUnsendable(d, reason: \"invalid record name"),
    ("CKRecord.ID threw for delete recordName", "Self.recordUnsendable(d, reason: \"CKRecord.ID rejected the name\""),
]
for (log, call) in skips {
    guard let l = send.range(of: log) else { check("site '\(log)' found", false); continue }
    let after = send[l.upperBound...]
    let next = after.range(of: "continue")
    let c = after.range(of: call)
    check("'\(log)' reports before it continues", c != nil && next != nil && c!.lowerBound < next!.lowerBound)
}
check("a duplicate id in one batch is still skipped silently (its twin carries the outcome)",
      send.contains("if !seenIDs.insert(recordName).inserted { continue }"))
guard let helper = between(transport, "// BEGIN UnsendableOutcome\n", "// END UnsendableOutcome") else {
    print("❌ UnsendableOutcome block not found"); exit(1)
}
check("keyed by \"type:id\", the same key the CloudKit failure path uses",
      helper.contains("outcomes[id.description] = .permanentFailure(id, reason: reason)")
      && transport.contains("pendingOutcomes[failed.record.recordID.recordName] = .permanentFailure("))
check("completeSend returns pendingOutcomes (so the skips reach SyncCore even when nothing was sent)",
      transport.contains("private func completeSend() {\n        let outcomes = Array(pendingOutcomes.values)"))

print("\n▶️  SyncCore clears the row on a permanent failure")
check("permanentFailure -> clearDirtyRecord",
      core.contains("case .permanentFailure(let id, let reason):\n                permanent += 1\n                logger.error(\"[SyncCore] permanent failure \\(id) via \\(transport): \\(reason)\")\n                await ChatStore.shared.clearDirtyRecord(recordName: id.description,"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
