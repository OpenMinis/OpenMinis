#!/usr/bin/env swift
// [T-deeplink-dedupe-lock] Every opened minis:// URL ran twice: on iOS 26
// SwiftUI's .onOpenURL and the custom scene delegate's URL contexts both
// deliver the same open (seen on vphone, iOS 26.6: cold 13:45:15.512/.515,
// warm 13:49:03.525/.526). The scene path also skipped the app-lock hold, so
// a cold-launch link ran behind the lock screen.
//
//   [1] the shipping IncomingURLGate block (BEGIN/END in
//       Shared/DeepLinkRouter.swift), compiled standalone: both paths at once
//       → one open; two real taps → two opens; one-path systems never drop;
//       locked → parked and handled once on unlock; distinct URLs independent
//   [2] source guards: both delivery paths go through IncomingURLRouter, the
//       old per-path routing and pending slot are gone, unlock drains the
//       router, dispatch keeps the old order, DeepLinkRouter's hosts intact
//
// Run: swift DeepLinkDedupeLockTests.swift   (needs swiftc)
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

let deepLink = source("Shared/DeepLinkRouter.swift")
let appDelegate = source("AppDelegate.swift")
let app = source("MinisApp.swift")

print("[1] gate")
if let block = between(deepLink, "// BEGIN IncomingURLGate", "// END IncomingURLGate") {
    // Each scenario prints `R <name> <decisions...> | parked=<urls>`.
    let harness = #"""
    import Foundation
    \#(block)

    let a = URL(string: "minis://action/voice_chat")!
    let b = URL(string: "minis://settings/appearance")!
    func code(_ d: IncomingURLGate.Decision) -> String {
        switch d { case .handle: return "H"; case .park: return "P"; case .dropDuplicate: return "D" }
    }
    func scenario(_ name: String, _ steps: [(URL, IncomingURLSource, TimeInterval, Bool)], unlock: Bool = false) {
        var g = IncomingURLGate()
        var out: [String] = []
        for (u, s, t, locked) in steps { out.append(code(g.receive(u, from: s, now: t, locked: locked))) }
        var handledAfterUnlock = 0
        if unlock { handledAfterUnlock = g.takeParked().count }
        let again = g.takeParked().count
        print("R \(name) \(out.joined()) unlock=\(handledAfterUnlock) again=\(again)")
    }
    // same open delivered by both paths, either order
    scenario("both_paths", [(a, .scene, 10.000, false), (a, .swiftUI, 10.003, false)])
    scenario("both_paths_reversed", [(a, .swiftUI, 10.000, false), (a, .scene, 10.007, false)])
    // two real taps on the same link, each delivered by both paths
    scenario("two_taps_both_paths", [(a, .scene, 10.0, false), (a, .swiftUI, 10.0, false),
                                     (a, .scene, 10.8, false), (a, .swiftUI, 10.8, false)])
    // a system that delivers through one path only: nothing is dropped
    scenario("one_path_two_quick_taps", [(a, .scene, 10.0, false), (a, .scene, 10.5, false)])
    scenario("one_path_swiftui", [(a, .swiftUI, 10.0, false), (a, .swiftUI, 10.2, false)])
    // the same link again long after: a new open
    scenario("same_url_later", [(a, .scene, 10.0, false), (a, .swiftUI, 10.0, false),
                                (a, .swiftUI, 30.0, false)])
    // the other path's copy arriving after the window is not swallowed
    scenario("other_path_after_window", [(a, .scene, 10.0, false), (a, .swiftUI, 12.5, false)])
    // distinct URLs never affect each other
    scenario("distinct_urls", [(a, .scene, 10.0, false), (b, .swiftUI, 10.001, false),
                               (b, .scene, 10.002, false), (a, .swiftUI, 10.003, false)])
    // locked: parked, handled once on unlock, not again
    scenario("locked_one_path", [(a, .swiftUI, 10.0, true)], unlock: true)
    scenario("locked_both_paths", [(a, .scene, 10.0, true), (a, .swiftUI, 10.004, true)], unlock: true)
    scenario("locked_two_taps", [(a, .scene, 10.0, true), (a, .swiftUI, 10.0, true),
                                 (a, .scene, 11.0, true), (a, .swiftUI, 11.0, true)], unlock: true)
    scenario("locked_two_urls", [(a, .scene, 10.0, true), (b, .scene, 10.1, true),
                                 (a, .swiftUI, 10.2, true)], unlock: true)
    // unlocked: no parking at all
    scenario("unlocked_nothing_parked", [(a, .scene, 10.0, false), (b, .swiftUI, 10.0, false)], unlock: true)
    // the duplicate of a parked open is dropped even if it lands after unlock
    scenario("dup_lands_after_unlock", [(a, .scene, 10.0, true), (a, .swiftUI, 10.01, false)], unlock: true)

    var order = IncomingURLGate()
    _ = order.receive(b, from: .scene, now: 1, locked: true)
    _ = order.receive(a, from: .scene, now: 1.1, locked: true)
    print("R parked_order \(order.takeParked().map(\.absoluteString).joined(separator: ","))")
    print("R window \(IncomingURLGate.duplicateWindow)")
    """#
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("urlgate-\(getpid())")
    try? FileManager.default.removeItem(at: dir)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let src = dir.appendingPathComponent("main.swift"), exe = dir.appendingPathComponent("h")
    try! harness.write(to: src, atomically: true, encoding: .utf8)
    let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", exe.path])
    check("block compiles standalone", cs == 0)
    if cs != 0 { print(cout) }
    let (rs, out) = cs == 0 ? run(exe.path, []) : (-1, "")
    check("harness ran", rs == 0)
    var r: [String: String] = [:]
    for line in out.split(separator: "\n") where line.hasPrefix("R ") {
        let kv = line.dropFirst(2).split(separator: " ", maxSplits: 1).map(String.init)
        if kv.count == 2 { r[kv[0]] = kv[1] }
    }
    check("same URL from both paths at once → handled once", r["both_paths"] == "HD unlock=0 again=0")
    check("…in either order", r["both_paths_reversed"] == "HD unlock=0 again=0")
    check("two real taps within the window → two opens, each copy dropped once",
          r["two_taps_both_paths"] == "HDHD unlock=0 again=0")
    check("one-path system: two quick taps both handled (scene)", r["one_path_two_quick_taps"] == "HH unlock=0 again=0")
    check("one-path system: two quick taps both handled (swiftUI)", r["one_path_swiftui"] == "HH unlock=0 again=0")
    check("same URL long after → handled again", r["same_url_later"] == "HDH unlock=0 again=0")
    check("other path's copy after the window is treated as a new open", r["other_path_after_window"] == "HH unlock=0 again=0")
    check("distinct URLs do not affect each other", r["distinct_urls"] == "HHDD unlock=0 again=0")
    check("locked: parked, handled once on unlock, not again", r["locked_one_path"] == "P unlock=1 again=0")
    check("locked, both paths: parked once, handled once on unlock", r["locked_both_paths"] == "PD unlock=1 again=0")
    check("locked, same link tapped twice: still one open after unlock", r["locked_two_taps"] == "PDPD unlock=1 again=0")
    check("locked, two different links: both handled after unlock", r["locked_two_urls"] == "PPD unlock=2 again=0")
    check("unlocked: nothing is parked", r["unlocked_nothing_parked"] == "HH unlock=0 again=0")
    check("the other copy of a parked open is dropped even after unlock", r["dup_lands_after_unlock"] == "PD unlock=1 again=0")
    check("parked URLs are handled in arrival order",
          r["parked_order"] == "minis://settings/appearance,minis://action/voice_chat")
    check("duplicate window is 2 s", r["window"] == "2.0")
} else {
    check("// BEGIN IncomingURLGate block present in Shared/DeepLinkRouter.swift", false)
}

print("[2] source guards")
let contexts = between(appDelegate, "private static func handleURLContexts(", "\n    }\n") ?? ""
check("scene delegate URLs go to IncomingURLRouter as .scene",
      contexts.contains("IncomingURLRouter.shared.receive(url, from: .scene)"))
check("scene delegate no longer routes on its own (no direct DeepLinkRouter / importer)",
      !contexts.contains("DeepLinkRouter.handle") && !contexts.contains("ExternalFileImporter.ingest"))
check("cold launch still forwards connectionOptions.urlContexts",
      appDelegate.contains("Self.handleURLContexts(connectionOptions.urlContexts, phase: \"willConnectTo\")"))
check("warm launch still forwards openURLContexts",
      appDelegate.contains("Self.handleURLContexts(URLContexts, phase: \"openURLContexts\")"))
let onOpen = between(app, ".onOpenURL { url in", "\n                }") ?? ""
check(".onOpenURL goes to IncomingURLRouter as .swiftUI", onOpen.contains("IncomingURLRouter.shared.receive(url, from: .swiftUI)"))
check(".onOpenURL no longer routes on its own", !onOpen.contains("DeepLinkRouter.handle") && !onOpen.contains("pendingURLWhileLocked"))
check("the old single pending slot is gone", !app.contains("pendingURLWhileLocked"))
check("unlock drains the router", app.contains("IncomingURLRouter.shared.appLockChanged(locked: locked)"))
let router = between(deepLink, "final class IncomingURLRouter {", "// END") ?? (between(deepLink, "final class IncomingURLRouter {", "\n}\n") ?? "")
check("router reads the existing lock state (SessionLockStore unchanged)",
      router.contains("SessionLockStore.shared.appIsLocked"))
let dispatch = between(router, "private func dispatch(_ url: URL) {", "\n    }") ?? ""
if let backup = dispatch.range(of: "BackupOpenRouter.handle(url)"),
   let importer = dispatch.range(of: "ExternalFileImporter.canIngest(url)"),
   let links = dispatch.range(of: "DeepLinkRouter.handle(url: url, shareCoordinator: coordinator)") {
    check("dispatch keeps the old order: backup → file import → deep link",
          backup.lowerBound < importer.lowerBound && importer.lowerBound < links.lowerBound)
} else {
    check("dispatch keeps the old order: backup → file import → deep link", false)
}
let hosts = between(deepLink, "switch host {", "// MARK: - Settings sub-router") ?? ""
for host in ["\"share\"", "\"views\"", "\"open_terminal\"", "\"open\"", "\"session\", \"sessions\"", "\"settings\"", "\"action\""] {
    check("DeepLinkRouter still routes \(host)", hosts.contains("case \(host):"))
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
