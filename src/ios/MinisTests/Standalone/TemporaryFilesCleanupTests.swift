#!/usr/bin/env swift
// [T-storage-clear-temp] Storage page "Clear Temporary Files".
//
//   [1] keep/remove rules for the app's tmp/ (compiled from the real source)
//   [2] guest /tmp command: runs in the guest, keeps sockets/FIFOs, -xdev
//   [3] source guards: scan splits Shell Temporary Files out of the shell
//       container, the button confirms first, shell-not-running is reported
//   [4] localization
//
// Run: swift TemporaryFilesCleanupTests.swift   (needs swiftc)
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

let view = source("Views/Settings/StorageManagementView.swift")
guard let block = between(view, "// BEGIN TemporaryFilesCleanup", "// END TemporaryFilesCleanup") else {
    print("❌ TemporaryFilesCleanup block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
let now = Date()
func rm(_ n: String, sock: Bool = false, age: TimeInterval = 3600, backup: Bool = false) -> Bool {
    TemporaryFilesCleanup.shouldRemove(name: n, isSocketOrPipe: sock, modified: now.addingTimeInterval(-age),
                                       backupActive: backup, packageExtension: "minisbak", now: now)
}
print("[1] app tmp/ rules")
CHECK("ordinary file removed", rm("ab12cd34_video.mov"))
CHECK("share dir removed", rm("share_1234"))
CHECK("ishsock kept", !rm("ishsock12.3"))
CHECK("skill-zip kept", !rm("skill-zip"))
CHECK("socket/pipe kept", !rm("anything", sock: true))
CHECK("no backup running: leftover package removed", rm("iPhone-20261018-abc.minisbak"))
CHECK("no backup running: recent file removed (no age filter)", rm("fresh.png", age: 5))
CHECK("backup running: package kept", !rm("iPhone-20261018-abc.minisbak", backup: true))
CHECK("backup running: minisbak- work dir kept", !rm("minisbak-import-1", backup: true))
CHECK("backup running: recent UUID dir kept", !rm("6F1C2D3E-0000-4000-8000-000000000000", age: 60, backup: true))
CHECK("backup running: old unrelated file removed", rm("old.txt", age: 3600, backup: true))
CHECK("missing date with backup running: removed unless backup-named", rm("x") && !rm("restore-1", backup: true))
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tmpclean-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("rules block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("rule checks all pass", status == 0 && !out.contains("❌"))
}

print("[2] guest /tmp command")
let cmd = between(block, "static let shellCommand =", "/// The guest's /tmp") ?? ""
check("keeps sockets and FIFOs", cmd.contains("! -type s ! -type p"))
check("does not cross mounts", cmd.components(separatedBy: "-xdev").count == 3)
check("directories removed only if empty (rmdir, not rm -rf)", cmd.contains("-type d -exec /bin/busybox rmdir") && !cmd.contains("rm -rf"))
// A PATH wrapper named find/rm once turned the whole clean-up into a no-op.
check("tools called by absolute busybox path, not PATH lookup",
      cmd.components(separatedBy: "/bin/busybox find /tmp").count == 3
          && cmd.contains("-exec /bin/busybox rm -f {} +")
          && !cmd.contains("\"find ") && !cmd.contains("; find "))
check("never touches /tmp itself", cmd.components(separatedBy: "-mindepth 1").count == 3)
let clear = between(view, "func clearTemporaryFiles()", "/// [T-storage-session-cache] The page's `onAppear` entry") ?? ""
check("runs through the guest executor", clear.contains("ISHShellExecutor.executeCommandSync(\n                TemporaryFilesCleanup.shellCommand"))
check("no host-side delete of the shell tmp", !clear.contains("removeItem(at: shellTmpURL"))
check("not booted -> reported, nothing run", clear.contains("guard shellBooted else { return result }"))
check("running backup consulted", clear.contains("BackupActivityLock.shared.isBusy") && clear.contains("BackupRunController.shared.isRunning"))
check("rescans after clearing", clear.contains("await load().value"))

print("[3] source guards")
check("scan splits shell tmp before the shell bucket",
      view.contains("if rel.hasPrefix(shellTmpPrefix) {\n                    shellTmp += size\n                } else if rel.hasPrefix(\"alpine-rootfs/\")"))
check("shell tmp is part of the classified sum", view.contains("let classified = shell + shellTmp + "))
check("overview row", view.contains("label: \"Shell Temporary Files\", value: vm.format(vm.shellTemporarySize)"))
check("button asks first", view.contains("showClearTempConfirmation = true"))
check("button disabled while clearing", view.contains(".disabled(vm.isClearingTemporaryFiles || vm.isLoading)"))
check("not-running message", view.contains("case .notRunning:\n            lines.append(AppLocalized(\"The Shell Container is not running yet, so its temporary files were not cleared."))

print("[4] localization")
let catalog = source("Localizable.xcstrings")
for key in ["Clear Temporary Files", "Clear Temporary Files?", "Shell Temporary Files", "Freed %@",
            "%lld items could not be removed.", "%lld items still in use were kept.", "Temporary files were cleared."] {
    let entry = between(catalog, "\"\(key)\" : {", "\n    },") ?? ""
    check("\(key): zh-Hans + zh-Hant", entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\""))
}
check("warning names running tasks", catalog.contains("\"Some temporary files may still be in use. Clearing them can disrupt tasks that are running"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
