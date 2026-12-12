#!/usr/bin/env swift
// [FIX-261107-23] A sub agent works in its parent's sandbox (`fsSessionId`):
// its shell already did, but its offloaded tool output was written to its own
// folder, its file tools resolved /var/minis through whichever session was
// mounted last, and starting it pointed the shared /var/minis links at the
// child. On a test iPhone Duo (2026-11-07) a sub agent saved a shell output and ten
// seconds later file_read said "No such file" for it. Source guards: write,
// read and mount all go by the sandbox's owner; a child's file saved before
// the fix is still found in its own folder.
//
// Run: swift SubAgentSandboxPathTests.swift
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
let budget = source("Agent/Chat/AIChatViewModel+RequestBudget.swift")
let offload = source("Agent/Chat/AIChatViewModel+Offloading.swift")
let files = source("Agent/Chat/AIChatViewModel+FileTools.swift")
let runner = source("Agent/Jobs/HelperRunner.swift")

print("[1] write")
check("large tool output goes to the sandbox owner's offloads",
      budget.contains("let sid = fsSessionId ?? sessionId ?? \"unknown\"\n\n        // Write to persistent storage"))
check("offloaded context text and images too",
      offload.components(separatedBy: "let sid = fsSessionId ?? sessionId ?? \"unknown\"   // [FIX-261107-23]").count - 1 == 2)
print("[2] read")
check("the mount-table lookup names this loop's sandbox, not the last mounted one",
      files.contains("ISHExecutionCoordinator.shared.hostURL(for: linuxPath, sessionId: fsSessionId)"))
check("a child's file from before the fix is found in its own folder",
      files.contains("if !exists, let own = sessionId, own != fsSessionId,")
      && files.contains("MinisFsRouter.shared.hostURL(forGuest: linuxPath, sid: own)"))
print("[3] mount")
check("mounting a sub agent mounts its parent's sandbox",
      offload.contains("let owner = sid == sessionId ? (fsSessionId ?? sid) : sid")
      && offload.contains("ensureMinisSymlinks(for: owner)")
      && offload.contains("mountForSession(owner)"))
check("a run re-mounts once it is a helper (loadSession mounted the child's own folders first)",
      runner.components(separatedBy: "child.helperConfig?.budgetMinutes = minutes\n        // [FIX-261107-23] Now that it is a helper, its /var/minis is the\n        // parent's sandbox: loadSession mounted the child's own folders.\n        child.mountMinis(for: childId)").count - 1 == 2)
check("fsSessionId is still the parent for a helper", runner.contains("var fsSessionId: String? { helperConfig?.parentSessionId ?? sessionId }"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
