#!/usr/bin/env swift
// [FIX-261102-18] After a cancelled back swipe the bar host keeps the title
// layout's ideal width, and the title must still land in the real gap.
// [UI-261102-07] The chat page's first frame has the session's title.
// [FIX-261102-19] A chat's first fill waits for the push to end.
//
//   [1] the shipping ChatNavGap rules
//   [2] source guards on the layout and the seed
//
// UIKit's bar is not run here; the swipe itself was reproduced on the iPhone VM.
//
// Run: swift ChatNavTitleGapTests.swift   (needs swiftc)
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

let titleSrc = source("Views/Chat/AIChatView/AIChatView+NavigationTitle.swift")
let block = between(titleSrc, "// BEGIN ChatNavGap", "// END ChatNavGap") ?? ""
check("the shipping rules are found", !block.isEmpty)

print("[1] the shipping rules")
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("navgap-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
let program = """
import Foundation
\(block)
func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }
p("real", ChatNavGap.width(bounds: 278, lastGap: nil, barWidth: 430))
p("realOverLast", ChatNavGap.width(bounds: 300, lastGap: 278, barWidth: 430))
p("stale", ChatNavGap.width(bounds: ChatNavGap.greedyWidth, lastGap: 278, barWidth: 430))
p("staleWide", ChatNavGap.width(bounds: ChatNavGap.greedyWidth, lastGap: 391, barWidth: 669))
p("first", ChatNavGap.width(bounds: ChatNavGap.greedyWidth, lastGap: nil, barWidth: 430))
p("firstNarrow", ChatNavGap.width(bounds: ChatNavGap.greedyWidth, lastGap: nil, barWidth: 200))
p("gap278", ChatNavGap.isRealGap(278))
p("gapStale", ChatNavGap.isRealGap(ChatNavGap.greedyWidth))
"""
try! program.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
check("the rules compile", cc == 0, ccOut.components(separatedBy: "\n").filter { $0.contains("error:") }.prefix(3).joined(separator: " "))
var out: [String: String] = [:]
for line in run([exe]).1.split(separator: "\n") {
    let kv = line.split(separator: "=", maxSplits: 1).map(String.init)
    if kv.count == 2 { out[kv[0]] = kv[1] }
}
func eq(_ label: String, _ key: String, _ want: String) { check(label, out[key] == want, "got \(out[key] ?? "nil")") }
eq("a real gap is used as it is", "real", "278.0")
eq("a new real gap replaces the last one", "realOverLast", "300.0")
eq("bounds at the ideal width use the last real gap", "stale", "278.0")
eq("…on a wider bar too", "staleWide", "391.0")
eq("no gap on record: the bar less its buttons", "first", "278.0")
eq("…never under the title's minimum", "firstNarrow", "120.0")
eq("278 pt is a real gap", "gap278", "true")
eq("the ideal width is not", "gapStale", "false")

print("[2] source guards")
let layout = between(titleSrc, "private struct ChatNavGapCentredLayout: Layout {", "// BEGIN ChatNavGap") ?? ""
check("the title is not centred on the bounds", !layout.contains("bounds.midX"))
check("it is centred in the gap, from the leading edge", layout.contains("CGPoint(x: bounds.minX + gap / 2, y: bounds.midY)"))
check("the child is offered the gap", layout.contains("ProposedViewSize(width: gap, height: bounds.height)"))
check("only a real gap is remembered", layout.contains("if ChatNavGap.isRealGap(bounds.width) { cache.gapWidth = gap }"))
check("the gap survives a cache update", layout.contains("func updateCache(_ cache: inout Cache, subviews: Subviews) {}"))
check("UIKit still gets the ideal width", layout.contains("?? ChatNavGap.greedyWidth"))
let lifecycle = source("Agent/Chat/ChatLifecycleSupport.swift")
let view = source("Views/Chat/AIChatView/AIChatView.swift")
check("the list keeps a copy per session", lifecycle.contains("sessionSeeds = Dictionary(visible.map { ($0.id, $0) }"))
check("the page starts from it", view.contains("_titlePillSession = State(initialValue: sessionId.flatMap { ViewModelCache.sessionSeeds[$0] })"))
let refresh = between(titleSrc, "func refreshTitlePillSession()", "\n    }\n}") ?? ""
check("the page's own query still takes over", refresh.contains("await ChatStore.shared.getSession(sid)") && refresh.contains("titlePillSession = next"))

// [FIX-261102-19] Filling an empty list during a push froze the transition.
let snap = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
let hold = between(snap, "private func holdFirstFillForPush(", "func applySnapshot(messages rawMessages") ?? ""
check("every apply goes through the hold", snap.contains("guard let vm, !vm.isLoadingSession else { return }\n            if holdFirstFillForPush(rawMessages) { return }"))
check("only a first fill waits", hold.contains("dataSource?.snapshot().itemIdentifiers.isEmpty == true") && hold.contains("!messages.isEmpty"))
check("only an animated transition is waited for", hold.contains("let transition = viewController?.transitionCoordinator, transition.isAnimated else { return false }"))
check("the fill runs when it ends, with the latest messages", hold.contains("transition.animate(alongsideTransition: nil)")
      && hold.contains("self.firstFillHeld = false") && hold.contains("self.applySnapshot(messages: latest, caller: \"after-push\")"))

// [PERF-261103-01] The loading dots stay until the list shows rows, and the
// first fill no longer does O(n^2) work or re-measures a reopened chat.
let area = source("Views/Chat/AIChatView/AIChatView+MessagesArea.swift")
let rep = source("Agent/MessageList/CollectionViewMessageListV3/CollectionViewMessageListV3.swift")
let coord = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator.swift")
let report = between(snap, "func reportFirstFillIfNeeded(", "func applySnapshot(messages rawMessages") ?? ""
check("the dots wait for the list, not for vm.messages",
      view.contains("|| awaitingList {") && view.contains("&& listFilledSessionId != (vm.sessionId ?? \"nil-session\")"))
check("the list reports its first rows once per session, async",
      report.contains("guard itemCount > 0") && report.contains("guard firstFillSessionId != sid else { return }")
      && report.contains("DispatchQueue.main.async { onFirstFill(sid) }"))
check("the report follows the apply and its layout",
      snap.contains("cv.layoutIfNeeded()\n                snapshotLayout?.suppressContentOffsetAdjustment = false\n                isFlushing = false\n                reportFirstFillIfNeeded(itemCount: newItems.count)"))
check("a fill before the closure was set is handed over once",
      rep.contains("if coord.firstFillUndelivered, let onFirstFill, let filled = coord.firstFillSessionId {"))
check("the page takes the report without a fade", area.contains("t.disablesAnimations = true") && area.contains("withTransaction(t) { listFilledSessionId = sid }"))
check("a missing report cannot keep the dots up", area.contains("func armListFillFallback()") && area.contains(".now() + 3")
      && view.contains(".onAppear { armListFillFallback() }"))
check("the TextKit height cache is one per process", coord.contains("static var attrStringHeightCache = HeightLRU(capacity: 4000)"))
check("inserted rows are found by index, not by search",
      snap.contains("if let idx = itemToIndex[item] {") && !snap.contains("newItems.firstIndex(of: item)"))
check("footers are invalidated in one pass", snap.contains("invalidateFooterHeightCaches(messageIds: footerDirtyMessageIds)"))

try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
