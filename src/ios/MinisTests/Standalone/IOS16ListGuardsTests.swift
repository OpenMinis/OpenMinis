#!/usr/bin/env swift
// [FIX-261107-10] iOS 16 sidebar guards (INV-261107-07, crash B):
//
//   [1] IOS16ListGuardsCore, compiled from the app source and run:
//       the 1 pt write threshold, the mini-bar's hidden test, the accordion's
//       scroll decision, the transaction probe's throttle and thresholds
//   [2] source guards: folder header positions on iOS 16 go into the box,
//       synchronously, and the accordion reads them through folderHeaderY; the
//       list edges on iOS 16 are deferred, thresholded and unanimated; deletes
//       on iOS 16 are unanimated; iOS 17+ keeps every old write; the probe is
//       on both sidebar Lists and does nothing on iOS 17+; the gauges line up
//
// Run: swift IOS16ListGuardsTests.swift   (needs swiftc)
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
func count(_ s: String, _ needle: String) -> Int { s.components(separatedBy: needle).count - 1 }
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(data: d, encoding: .utf8) ?? "")
}

let guards = source("Views/ContentView/Sidebar/IOS16ListGuards.swift")
let grouping = source("Views/ContentView/ContentView+SidebarGrouping.swift")
let headers = source("Views/ContentView/ContentView+SectionHeaders.swift")
let actions = source("Views/ContentView/ContentView+SessionActions.swift")
let list = source("Views/ContentView/ContentView+SessionList.swift")
let surfaces = source("Views/ContentView/Sidebar/SidebarSurfaces.swift")
let handlerH = source("Diagnostics/CrashSignalHandler.h")
let handlerM = source("Diagnostics/CrashSignalHandler.m")

// MARK: [1] the core, compiled and run
print("[1] IOS16ListGuardsCore")
if let core = between(guards, "// BEGIN IOS16ListGuardsCore (IOS16ListGuardsTests compiles this block)", "// END IOS16ListGuardsCore") {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ios16guards-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let driver = #"""
    import Foundation
    var bad = 0
    func t(_ name: String, _ ok: Bool) { print(ok ? "OK \(name)" : "FAIL \(name)"); if !ok { bad += 1 } }

    // [INV-261110-02] H2: the txn field of the crash-info thread name
    t("txn field", TxnCrashInfo.field(maxLength: 24_567, maxTurn: 310, site: .deleteRows) == "24k/310/del")
    t("txn field fits 16 characters for every site at its widest",
      [TxnSite.none, .headerTopY, .miniBarGeometry, .deleteRows, .headerProbe, .composerHeight, .scenePhase, .unreadFlash, .folderPages, .selection]
        .allSatisfy { TxnCrashInfo.field(maxLength: 999_999, maxTurn: 1_000_000, site: $0).count <= 16 })

    // 1 pt threshold
    t("0 -> 0.5 not written", !IOS16GeometryPolicy.shouldWrite(old: 0, new: 0.5))
    t("0 -> 0.99 not written", !IOS16GeometryPolicy.shouldWrite(old: 0, new: 0.99))
    t("0 -> 1 written", IOS16GeometryPolicy.shouldWrite(old: 0, new: 1))
    t("100 -> 99 written (either direction)", IOS16GeometryPolicy.shouldWrite(old: 100, new: 99))
    t("100 -> 100 not written", !IOS16GeometryPolicy.shouldWrite(old: 100, new: 100))
    t("non-finite old -> written", IOS16GeometryPolicy.shouldWrite(old: .infinity, new: 3))
    t("non-finite new -> not written", !IOS16GeometryPolicy.shouldWrite(old: 3, new: .nan))

    // mini-bar trigger: header bottom above the list top
    t("bottom 1 pt above the top: hidden", FolderHeaderVisibility.isHidden(headerMaxY: 99, thresholdY: 100))
    t("bottom on the top: visible", !FolderHeaderVisibility.isHidden(headerMaxY: 100, thresholdY: 100))
    t("bottom below the top: visible", !FolderHeaderVisibility.isHidden(headerMaxY: 140, thresholdY: 100))
    t("threshold 0 (not measured yet): visible", !FolderHeaderVisibility.isHidden(headerMaxY: 50, thresholdY: 0))

    // accordion
    t("no reading: scroll", FolderAccordionScroll.needsCorrection(headerY: nil, topEdge: 100, bottomEdge: 800))
    t("no viewport: scroll", FolderAccordionScroll.needsCorrection(headerY: 300, topEdge: 100, bottomEdge: 100))
    t("inside: stay", !FolderAccordionScroll.needsCorrection(headerY: 300, topEdge: 100, bottomEdge: 800))
    t("7 pt under the top: scroll", FolderAccordionScroll.needsCorrection(headerY: 107, topEdge: 100, bottomEdge: 800))
    t("8 pt under the top: stay", !FolderAccordionScroll.needsCorrection(headerY: 108, topEdge: 100, bottomEdge: 800))
    t("above the top: scroll", FolderAccordionScroll.needsCorrection(headerY: 20, topEdge: 100, bottomEdge: 800))
    t("8 pt over the bottom: stay", !FolderAccordionScroll.needsCorrection(headerY: 792, topEdge: 100, bottomEdge: 800))
    t("7 pt over the bottom: scroll", FolderAccordionScroll.needsCorrection(headerY: 793, topEdge: 100, bottomEdge: 800))

    // sampler throttle
    var s = TxnSampler()
    t("first sample", s.shouldSample(nowMs: 1_000))
    t("100 ms later: throttled", !s.shouldSample(nowMs: 1_100))
    t("499 ms later: throttled", !s.shouldSample(nowMs: 1_499))
    t("500 ms later: sampled", s.shouldSample(nowMs: 1_500))
    var samples = 0
    for ms in stride(from: Int64(2_000), to: 12_000, by: 16) where s.shouldSample(nowMs: ms) { samples += 1 }
    t("60 fps for 10 s: at most 20 samples (\(samples))", samples <= 20 && samples >= 19)

    // length crumbs: first crossing, then doublings only
    t("short: no crumb", !s.noteLength(800))
    t("19999: no crumb", !s.noteLength(19_999))
    t("20000: crumb", s.noteLength(20_000))
    t("30000: no crumb", !s.noteLength(30_000))
    t("40000: crumb", s.noteLength(40_000))
    t("41000: no crumb", !s.noteLength(41_000))
    t("200000 jumps: one crumb", s.noteLength(200_000))
    t("200001: no crumb", !s.noteLength(200_001))
    t("max kept", s.maxLength == 200_001)
    var crumbs = 0
    var g = TxnSampler()
    for len in stride(from: 0, through: 1_000_000, by: 500) where g.noteLength(len) { crumbs += 1 }
    t("steady growth to 1M chars: \(crumbs) crumbs (<= 6)", crumbs <= 6 && crumbs >= 5)

    // per-turn crumbs
    var u = TxnSampler()
    t("150 in a turn: no crumb", !u.noteTurn(150))
    t("200 in a turn: crumb", u.noteTurn(200))
    t("300 in a turn: no crumb", !u.noteTurn(300))
    t("400 in a turn: crumb", u.noteTurn(400))
    t("turn max kept", u.maxTurn == 400)

    // the box publishes nothing and keeps the newest value
    let box = FolderGeometryBox()
    box.headerTopY["f"] = 10; box.headerTopY["f"] = 42
    t("box keeps the newest write", box.headerTopY["f"] == 42)

    // site raw values are stable (crash context gauge)
    t("site codes", TxnSite.headerTopY.rawValue == 1 && TxnSite.miniBarGeometry.rawValue == 2 && TxnSite.deleteRows.rawValue == 3 && TxnSite.unreadFlash.rawValue == 7)
    exit(bad == 0 ? 0 : 1)
    """#
    let corePath = dir.appendingPathComponent("core.swift")
    let mainPath = dir.appendingPathComponent("main.swift")
    try? ("import Foundation\nimport CoreGraphics\n" + core).write(to: corePath, atomically: true, encoding: .utf8)
    try? driver.write(to: mainPath, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("t").path
    let (rc, out) = run("/usr/bin/xcrun", ["swiftc", "-O", corePath.path, mainPath.path, "-o", exe])
    check("core compiles", rc == 0, out)
    if rc == 0 {
        let (rrc, rout) = run(exe, [])
        for line in rout.split(separator: "\n") {
            if line.hasPrefix("OK ") { check(String(line.dropFirst(3)), true) }
            else if line.hasPrefix("FAIL ") { check(String(line.dropFirst(5)), false) }
        }
        check("core run exits 0", rrc == 0, rout)
    }
} else {
    check("core block present", false)
}

// MARK: [2] source guards
print("[2] source guards")
check("headers write positions only through noteFolderHeaderTopY (onAppear + onChange)",
      count(headers, "noteFolderHeaderTopY(fid,") == 2 && !headers.contains("folderHeaderTopY[fid] ="))
if let note = between(grouping, "func noteFolderHeaderTopY(", "func folderHeaderY(") {
    let ios16 = between(note, "if #unavailable(iOS 17) {", "return") ?? ""
    check("iOS 16: the box is written synchronously (a tap reads the newest value)",
          ios16.contains("folderGeometryBox.headerTopY[folderId] = y") && !note.contains("DispatchQueue") && !note.contains("withAnimation"))
    check("iOS 17+: the @State dictionary, as before", note.contains("folderHeaderTopY[folderId] = y"))
} else { check("noteFolderHeaderTopY present", false) }
if let read = between(grouping, "func folderHeaderY(", "func noteFolderListEdges(") {
    check("folderHeaderY: box on iOS 16, dictionary on 17+",
          read.contains("#unavailable(iOS 17)") && read.contains("folderGeometryBox.headerTopY[folderId]") && read.contains("folderHeaderTopY[folderId]"))
}
if let accordion = between(grouping, "if willExpand, let scrollProxy {", "func noteFolderHeaderTopY(") {
    check("accordion reads through folderHeaderY and FolderAccordionScroll",
          accordion.contains("folderHeaderY(folderId)") && accordion.contains("FolderAccordionScroll.needsCorrection(")
          && !accordion.contains("folderHeaderTopY[folderId]"))
    check("accordion still defers one turn and scrolls to the header anchor",
          accordion.contains("DispatchQueue.main.async") && accordion.contains("scrollTo(\"folderHeader-\\(folderId)\", anchor: .top)"))
} else { check("accordion block present", false) }
if let edges = between(grouping, "func noteFolderListEdges(", "/// Probe report sink") ?? between(grouping, "func noteFolderListEdges(", "func setFolderHeaderOffscreen") {
    let ios16 = between(edges, "if #unavailable(iOS 17) {", "            return\n        }") ?? ""
    check("iOS 16 edges: next main-loop turn", ios16.contains("DispatchQueue.main.async"))
    check("iOS 16 edges: 1 pt threshold on both", count(ios16, "IOS16GeometryPolicy.shouldWrite(") == 2)
    check("iOS 16 edges: no animation", ios16.contains("withTransaction(Transaction(animation: nil))") && !ios16.contains("withAnimation"))
    check("iOS 17+ edges: written at once", edges.contains("if let top { folderMiniBarTopY = top }") && edges.contains("if let bottom { folderListBottomY = bottom }"))
} else { check("noteFolderListEdges present", false) }
check("mini-bar overlay writes the edges only through noteFolderListEdges",
      count(grouping, "noteFolderListEdges(top:") == 4  // the function + onAppear + two onChange
      && count(grouping, "folderMiniBarTopY = ") == 2 && count(grouping, "folderListBottomY = ") == 2,
      "calls=\(count(grouping, "noteFolderListEdges(top:")) top=\(count(grouping, "folderMiniBarTopY = ")) bottom=\(count(grouping, "folderListBottomY = "))")
check("probe: hidden test through FolderHeaderVisibility (update + disappear)",
      count(surfaces, "FolderHeaderVisibility.isHidden(") == 2 && !surfaces.contains("maxY < thresholdY"))
check("FIX-261107-07 probe write still deferred on iOS 16",
      (between(grouping, "func setFolderHeaderOffscreen", "withAnimation(.easeInOut(duration: 0.2))") ?? "").contains("DispatchQueue.main.async"))

if let rows = between(actions, "func removeSessionRows(", "/// [T-storage-session-cache]") {
    let ios16 = between(rows, "if #unavailable(iOS 17) {", "return") ?? ""
    check("iOS 16 delete: no animation", ios16.contains("withTransaction(Transaction(animation: nil))") && !ios16.contains("withAnimation"))
    check("iOS 17+ delete: withAnimation as before", rows.contains("withAnimation {\n            sessions.removeAll(where: shouldRemove)"))
} else { check("removeSessionRows present", false) }
check("both delete paths go through removeSessionRows",
      actions.contains("removeSessionRows { $0.id == session.id }") && actions.contains("removeSessionRows { ids.contains($0.id) }")
      && count(actions, "withAnimation {") == 1)

check("probe modifier on both sidebar Lists", count(list, ".modifier(IOS16TransactionProbeModifier())") == 2)
if let mod = between(guards, "struct IOS16TransactionProbeModifier: ViewModifier {", "\n}\n") {
    check("probe modifier: iOS 17+ returns the content untouched",
          mod.contains("if #available(iOS 17, *) {\n            content\n        } else {") && count(mod, ".transaction") == 1)
}
if let observe = between(guards, "static func observe(", "private static func flushTurn") {
    check("probe: throttled and stack-guarded before describing",
          observe.contains("sampler.shouldSample(nowMs: now), stackRoomBytes() > 256 * 1024")
          && observe.range(of: "shouldSample")!.lowerBound < observe.range(of: "String(describing: t)")!.lowerBound)
    check("probe: never mutates the transaction", !observe.contains("t.animation = ") && !observe.contains("inout"))
}
check("tag is a no-op on iOS 17+", (between(guards, "static func tag(", "site = s") ?? "").contains("if #available(iOS 17, *) { return }"))

let enumBody = between(handlerH, "typedef NS_ENUM(NSInteger, MinisDiagGauge) {", "MinisDiagGaugeCount") ?? ""
let enumCount = count(enumBody, "MinisDiagGauge")
let namesBody = between(handlerM, "g_diagGaugeNames[MinisDiagGaugeCount] = {", "};") ?? ""
let nameCount = count(namesBody, "\"") / 2
check("gauge enum and names line up (\(enumCount) / \(nameCount))", enumCount == nameCount && enumCount > 0)
check("txn gauges last, in order",
      namesBody.contains("\"txn_len\", \"txn_len_max\", \"txn_turn_max\", \"txn_site\",")
      && enumBody.hasSuffix("MinisDiagGaugeTxnSite,              // [FIX-261107-10] iOS 16: TxnSite of the last tagged write\n    "))

// [INV-261110-02] H2
let root = source("Views/ContentView/ContentView.swift")
check("H2: the selection change is tagged before the pages commit",
      root.contains("IOS16TxnProbe.tag(.selection)   // [INV-261110-02] H2\n            // [T-folder-pages] Keep pages a reveal opened for the outgoing row.\n            commitRevealedFolderPages()"))
check("H1/H2: layout and txn fields reach the crash-info thread name",
      root.contains("minis_crash_info_set_field(\"layout\", newWide ? \"split\" : \"stack\")")
      && guards.contains("minis_crash_info_set_field(\"txn\", line)"))

// [INV-261110-02] PlistReader against real SwiftUI values (macOS here; the
// layout read is the same Mirror path iOS 16 takes, field `_plist` or `plist`).
if let reader = between(guards, "// BEGIN PlistReader (IOS16ListGuardsTests compiles this block)", "// END PlistReader") {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plistreader-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let main = "import SwiftUI\n" + reader + #"""
    var bad = 0
    func t(_ name: String, _ ok: Bool) { print(ok ? "OK \(name)" : "FAIL \(name)"); if !ok { bad += 1 } }
    t("empty transaction: 0 nodes", PlistReader.length(Transaction()) == 0)
    var tx = Transaction(); tx.disablesAnimations = true
    t("one set: >= 1 node, a key type named", PlistReader.length(tx) >= 1 && !PlistReader.topKeys(tx).isEmpty)
    var env = EnvironmentValues(); env.lineLimit = 3
    t("environment: a node after a set", PlistReader.length(env) >= 1)
    t("not a PropertyList holder: -1", PlistReader.length(42) == -1)
    t("short names", PlistReader.shortName("SwiftUI.(unknown context at $1a2b).AnimationKey") == "AnimationKey"
      && PlistReader.shortName("A.B<C.D>") == "B" && PlistReader.shortName("VeryLongKeyTypeNameIndeed").count == 14)
    exit(bad == 0 ? 0 : 1)
    """#
    let file = dir.appendingPathComponent("main.swift")
    try! main.write(to: file, atomically: true, encoding: .utf8)
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["swift", file.path]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run(); let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
    check("PlistReader reads real Transaction / EnvironmentValues lengths and key names", p.terminationStatus == 0, out)
} else { check("PlistReader block found", false) }
let chat = source("Views/Chat/AIChatView/AIChatView.swift")
check("PlistProbe at the root, the sidebar Lists and the chat page; inert on iOS 17+",
      root.contains(".modifier(PlistProbeModifier(site: .root))") && chat.contains(".modifier(PlistProbeModifier(site: .chat))")
      && guards.contains("PlistProbe.observe(site: .sidebar, transaction: $0)")
      && (between(guards, "static func observe(site: PlistSite", "guard Thread.isMainThread") ?? "").contains("if #available(iOS 17, *) { return }"))
check("PlistProbe: throttled and stack-guarded, feeds the crash-info line",
      guards.contains("now - (lastSampleMs[site] ?? Int64.min / 2) >= 500, stackRoomBytes() > 256 * 1024")
      && guards.contains("minis_crash_info_set_field(\"plist\",") && guards.contains("minis_crash_info_set_field(\"top\", head)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
