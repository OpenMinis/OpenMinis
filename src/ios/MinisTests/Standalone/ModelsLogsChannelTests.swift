#!/usr/bin/env swift
// [FIX-261106-07] DistributionChannel.detect (TestFlight / App Store / direct /
// Debug), LogRedaction.sanitizedCopies (what Settings > Logs > Share sends),
// plus source guards: the retry pill shows the running ladder's length, daily
// auto-refresh no longer skips providers with hand-added models, both log
// share buttons send redacted copies, About shows the channel.
//
// Run: swift ModelsLogsChannelTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let stubs = """
import Foundation
func AppLocalized(_ key: String, comment: StaticString? = nil) -> String { key }
"""
let main = #"""
import Foundation
func r(_ name: String, _ ok: Bool, _ why: @autoclosure () -> String = "") { print("R \(name)=\(ok ? "ok" : why())") }
let tf = URL(fileURLWithPath: "/var/containers/Bundle/Application/X/StoreKit/sandboxReceipt")
let store = URL(fileURLWithPath: "/var/containers/Bundle/Application/X/StoreKit/receipt")
r("debug_wins", DistributionChannel.detect(isDebugBuild: true, receiptURL: tf, receiptExists: true) == .debug)
r("testflight", DistributionChannel.detect(isDebugBuild: false, receiptURL: tf, receiptExists: true) == .testFlight)
r("app_store", DistributionChannel.detect(isDebugBuild: false, receiptURL: store, receiptExists: true) == .appStore)
r("no_receipt_direct", DistributionChannel.detect(isDebugBuild: false, receiptURL: store, receiptExists: false) == .direct)
r("no_url_direct", DistributionChannel.detect(isDebugBuild: false, receiptURL: nil, receiptExists: false) == .direct)

let fm = FileManager.default
let dir = fm.temporaryDirectory.appendingPathComponent("logshare-\(UUID().uuidString)")
try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir) }
let log = dir.appendingPathComponent("minis-2026-11-06.log")
let raw = """
[10:00:00] 2026-11-06 10:00:00 [Provider] key sk-abcdef1234567890 Authorization: Bearer eyJhbGciOi.token
[10:00:01] 2026-11-06 10:00:01 [Net] GET https://api.example.com/v1/models?key=SECRET&x=1 from user@example.com
[10:00:02] 2026-11-06 10:00:02 📤 Anthropic Request Body (1200 bytes):
  {"messages":[{"role":"user","content":"private chat text"}]}
  more body
[10:00:03] 2026-11-06 10:00:03 [Chat] done
"""
try! raw.write(to: log, atomically: true, encoding: .utf8)
let copies = LogRedaction.sanitizedCopies(of: [log, dir.appendingPathComponent("missing.log")], in: dir)
r("one_copy_unreadable_skipped", copies.count == 1, "\(copies.count)")
let out = (try? String(contentsOf: copies[0], encoding: .utf8)) ?? ""
r("same_name", copies.first?.lastPathComponent == "minis-2026-11-06.log")
r("not_the_original", copies.first?.path != log.path && (try? String(contentsOf: log, encoding: .utf8)) == raw)
r("keys_gone", !out.contains("sk-abcdef1234567890") && !out.contains("eyJhbGciOi"))
r("query_and_email_gone", !out.contains("SECRET") && !out.contains("user@example.com"))
r("request_body_dropped", !out.contains("private chat text") && out.contains("request body omitted"))
r("other_lines_kept", out.contains("[Chat] done"))
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mlc-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
var paths: [String] = []
for (n, t) in [("main.swift", main), ("stubs.swift", stubs),
               ("a.swift", source("Shared/Platform/DistributionChannel.swift")), ("b.swift", source("Shared/LogRedaction.swift"))] {
    let u = tmp.appendingPathComponent(n); try! t.write(to: u, atomically: true, encoding: .utf8); paths.append(u.path)
}
let bin = tmp.appendingPathComponent("bin").path
let (cc, cout) = run("/usr/bin/xcrun", ["swiftc"] + paths + ["-o", bin])
check("DistributionChannel + LogRedaction compile alone", cc == 0, String(cout.prefix(3000)))
let (rc, out) = run(bin, [])
check("run exits 0", rc == 0, String(out.prefix(2000)))
let lines = out.split(separator: "\n").filter { $0.hasPrefix("R ") }
check("checks ran", lines.count >= 12, "\(lines.count)")
for l in lines {
    let kv = l.dropFirst(2).split(separator: "=", maxSplits: 1)
    check(String(kv[0]), kv.count == 2 && kv[1] == "ok", kv.count == 2 ? String(kv[1]) : "")
}

print("\n[guards]")
let footer = source("Agent/MessageList/CollectionViewMessageListV3/Cells/BridgedAssistantFooterV3.swift")
let fallback = source("Agent/Chat/AIChatViewModel+Fallback.swift")
let store = source("Providers/ProviderConfigStore.swift")
let logs = source("Views/Settings/LogManagementView.swift")
let about = source("Views/Settings/AboutView.swift")
check("retry pill uses the running ladder", footer.contains("bridge.autoRetryMax > 0 ? bridge.autoRetryMax") && !footer.contains("/\\(AIChatViewModel.retryDelays.count))\")"))
check("ladder length set with each attempt", fallback.contains("self.autoRetryMax = retryDelays.count") && fallback.contains("self.autoRetryMax = 1"))
check("daily refresh no longer skips custom models", !store.contains("SKIP — user has custom models"))
check("list share sends redacted copies", logs.contains("LogShareSheet(urls: shareURLs)") && logs.contains("LogRedaction.sanitizedCopies(of: urls)"))
check("single-file share sends a redacted copy", logs.contains("ShareLink(item: shareCopy)") && !logs.contains("ShareLink(item: url)"))
check("About shows the channel", about.contains("DistributionChannel.current.label"))

if failures == 0 { print("🎉 all checks passed") } else { print("❌ \(failures) FAILED"); exit(1) }
