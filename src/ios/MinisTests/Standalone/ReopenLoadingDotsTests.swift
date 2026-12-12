#!/usr/bin/env swift
// [FIX-261104-14] Reopening a chat whose view model is cached shows no
// loading dots while its first fill only waits for the push; a first open
// keeps them until the rows are drawn (PERF-261103-01).
//
//   [1] the shipping SessionLoadingDots rule
//   [2] the main-queue order the reopen grace relies on: a fill that holds
//       the main thread past the grace still reports before the grace check
//   [3] source guards on the page, the list and the view model wrapper
//
// The page itself was checked on the iPhone VM (20 fps frames, reopen and
// first open of a 463-message and a 297-message chat).
//
// Run: swift ReopenLoadingDotsTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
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
func run(_ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let area = source("Views/Chat/AIChatView/AIChatView+MessagesArea.swift")
let view = source("Views/Chat/AIChatView/AIChatView.swift")
let snap = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
let rep = source("Agent/MessageList/CollectionViewMessageListV3/CollectionViewMessageListV3.swift")
let rule = between(area, "// BEGIN SessionLoadingDots", "// END SessionLoadingDots") ?? ""
check("the shipping rule is found", !rule.isEmpty)

// [1] + [2] in one compiled program. [2] mirrors armReopenDots' two-step
// dispatch and blocks the main thread the way a first fill does.
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reopendots-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
let program = """
import Foundation
\(rule)
func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }
p("firstOpen", SessionLoadingDots.reopenMayShow(sid: "A", openedWithMessagesSid: nil, dueSid: nil))
p("reopen", SessionLoadingDots.reopenMayShow(sid: "A", openedWithMessagesSid: "A", dueSid: nil))
p("reopenDue", SessionLoadingDots.reopenMayShow(sid: "A", openedWithMessagesSid: "A", dueSid: "A"))
p("reopenOtherDue", SessionLoadingDots.reopenMayShow(sid: "A", openedWithMessagesSid: "A", dueSid: "B"))
p("otherSession", SessionLoadingDots.reopenMayShow(sid: "B", openedWithMessagesSid: "A", dueSid: nil))
p("grace", SessionLoadingDots.reopenGrace)

// A fill of `fillMs` that reports rows (or not) at its end, the way
// reportFirstFillIfNeeded does: DispatchQueue.main.async from inside the apply.
func scenario(_ name: String, fillMs: Int, reports: Bool, then next: @escaping () -> Void) {
    var filled = false, dotsOn = false
    // fill due: armReopenDots schedules first, then the fill runs.
    DispatchQueue.main.asyncAfter(deadline: .now() + SessionLoadingDots.reopenGrace) {
        DispatchQueue.main.async { if !filled { dotsOn = true } }
    }
    let end = Date().addingTimeInterval(Double(fillMs) / 1000)
    while Date() < end {}   // the fill holds the main thread
    if reports { DispatchQueue.main.async { filled = true } }
    DispatchQueue.main.asyncAfter(deadline: .now() + SessionLoadingDots.reopenGrace + 0.2) {
        p(name, dotsOn); next()
    }
}
DispatchQueue.main.async {
    scenario("longFill", fillMs: 600, reports: true) {
        scenario("shortFill", fillMs: 40, reports: true) {
            scenario("noRows", fillMs: 40, reports: false) { exit(0) }
        }
    }
}
dispatchMain()
"""
try! program.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
check("the rule compiles", cc == 0, ccOut.components(separatedBy: "\n").filter { $0.contains("error:") }.prefix(3).joined(separator: " "))
var out: [String: String] = [:]
for line in run([exe]).1.split(separator: "\n") {
    let kv = line.split(separator: "=", maxSplits: 1).map(String.init)
    if kv.count == 2 { out[kv[0]] = kv[1] }
}
func eq(_ label: String, _ key: String, _ want: String) { check(label, out[key] == want, "got \(out[key] ?? "nil")") }

print("[1] the shipping rule")
eq("a first open shows the dots at once", "firstOpen", "true")
eq("a reopen does not, while its fill waits", "reopen", "false")
eq("a reopen does once its fill ran the grace without rows", "reopenDue", "true")
eq("another session's grace does not count", "reopenOtherDue", "false")
eq("the reopen flag belongs to its own session", "otherSession", "true")
eq("the grace is 300 ms", "grace", "0.3")

print("[2] main-queue order")
eq("a fill longer than the grace reports before the check: no dots", "longFill", "false")
eq("a short fill: no dots", "shortFill", "false")
eq("a fill that puts no rows on screen: dots after the grace", "noRows", "true")

print("[3] source guards")
let arm = between(area, "func armReopenDots(_ sid: String) {", "// BEGIN SessionLoadingDots") ?? ""
check("only the reopened session is held back", arm.contains("guard cached.openedWithMessagesSid == sid else { return }"))
check("the check waits the grace, then one more main-queue turn",
      arm.contains("DispatchQueue.main.asyncAfter(deadline: .now() + SessionLoadingDots.reopenGrace) {\n            DispatchQueue.main.async {"))
check("rows on screen win", arm.contains("guard listFilledSessionId != sid, reopenDotsDueSessionId != sid"))
check("the list's fill start arms it", area.contains("onFirstFillDue: { sid in armReopenDots(sid) }"))
check("a reload arms it", view.contains(".onChange(of: vm.isLoadingSession) { loading in\n                        if loading { armReopenDots(vm.sessionId ?? \"nil-session\") }"))
check("the dots condition asks the rule",
      view.contains("&& listFilledSessionId != (vm.sessionId ?? \"nil-session\")\n                            && SessionLoadingDots.reopenMayShow("))
check("a reopen is a cache hit with messages, not loading",
      view.contains("openedWithMessagesSid = !isNew && !vm.messages.isEmpty && !vm.isLoadingSession ? vm.sessionId : nil"))
check("the fill start is noted after the push hold, before the fill",
      snap.contains("if holdFirstFillForPush(rawMessages) { return }\n            noteFirstFillDue(rawMessages)"))
let due = between(snap, "func noteFirstFillDue(", "func applySnapshot(messages rawMessages") ?? ""
check("once per session, and not after the rows are up",
      due.contains("guard firstFillSessionId != sid, firstFillDueSessionId != sid else { return }"))
check("the representable hands the closure over", rep.contains("coord.onFirstFillDue = onFirstFillDue"))
check("a first open still waits for the rows (PERF-261103-01)", view.contains("|| awaitingList {"))

try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
