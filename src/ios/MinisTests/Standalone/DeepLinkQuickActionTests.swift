#!/usr/bin/env swift
// [T-deeplink-quick-action] OpenMinis#446: `minis://action/<name>` runs the
// same flow as the app-icon long-press Quick Actions, so a Shortcut ("Open
// URL") or any other app can start a voice chat. Same names as Android's
// DeepLinkHandler: new_chat, voice_chat, camera_chat.
//
//   [1] the shipping MinisQuickAction block (BEGIN/END in
//       Shared/QuickActionModels.swift), compiled standalone: the three names
//       map to their actions, trailing/leading slashes are tolerated, unknown
//       names and wrong case are ignored
//   [2] source guards: DeepLinkRouter routes `action` through
//       QuickActionRouter.perform, the long-press path uses the same perform,
//       voice/camera start QuickActionWorkflow and new chat resets it, the
//       existing hosts are all still routed, and in-chat taps reach the router
//
// Run: swift DeepLinkQuickActionTests.swift   (needs swiftc)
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

// The router, plus the action enums it uses (moved to Shared/QuickActionModels.swift).
let router = source("Shared/QuickActionRouter.swift") + "\n" + source("Shared/QuickActionRouter+ShortcutItems.swift") + "\n" + source("Shared/QuickActionModels.swift")
let deepLink = source("Shared/DeepLinkRouter.swift")
let chatLinks = source("Views/Chat/AIChatView/AIChatView+LinkAndDrop.swift")
let app = source("MinisApp.swift")

print("[1] action names")
if let block = between(router, "// BEGIN MinisQuickAction", "// END MinisQuickAction") {
    let harness = #"""
    import Foundation
    \#(block)

    func t(_ name: String, _ link: String) {
        let path = URL(string: link)?.path ?? ""
        print("R \(name) \(MinisQuickAction.fromActionPath(path)?.rawValue ?? "nil")")
    }
    t("new", "minis://action/new_chat")
    t("voice", "minis://action/voice_chat")
    t("camera", "minis://action/camera_chat")
    t("trailing", "minis://action/voice_chat/")
    t("query", "minis://action/voice_chat?x=1")
    t("unknown", "minis://action/dance")
    t("empty", "minis://action")
    t("root", "minis://action/")
    t("upper", "minis://action/VOICE_CHAT")
    t("nested", "minis://action/voice_chat/extra")
    print("R cases \(MinisQuickAction.allCases.map(\.rawValue).sorted().joined(separator: ","))")
    """#
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qa-\(getpid())")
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
    check("new_chat → newChat", r["new"] == "new_chat")
    check("voice_chat → voiceChat", r["voice"] == "voice_chat")
    check("camera_chat → cameraChat", r["camera"] == "camera_chat")
    check("trailing slash tolerated", r["trailing"] == "voice_chat")
    check("query string does not change the action", r["query"] == "voice_chat")
    check("unknown name ignored", r["unknown"] == "nil")
    check("missing name ignored", r["empty"] == "nil" && r["root"] == "nil")
    check("names are case-sensitive, as on Android", r["upper"] == "nil")
    check("extra path segment ignored", r["nested"] == "nil")
    check("exactly the three Android names", r["cases"] == "camera_chat,new_chat,voice_chat")
} else {
    check("// BEGIN MinisQuickAction block present in QuickActionModels.swift", false)
}

print("[2] source guards")
let actionCase = between(deepLink, "case \"action\":", "case ") ?? ""
check("DeepLinkRouter has an `action` host", !actionCase.isEmpty)
check("`action` parses with MinisQuickAction and runs QuickActionRouter.perform",
      actionCase.contains("MinisQuickAction.fromActionPath(url.path)")
      && actionCase.contains("QuickActionRouter.shared.perform("))
check("unknown action is logged and ignored", actionCase.contains("deepLinkLog.info(\"unknown action"))
let hostSwitch = between(deepLink, "switch host {", "// MARK: - Settings sub-router") ?? ""
for host in ["\"share\"", "\"views\"", "\"open_terminal\"", "\"open\"", "\"session\", \"sessions\"", "\"settings\""] {
    check("existing host \(host) still routed", hostSwitch.contains("case \(host):"))
}
let perform = between(router, "func perform(_ action: MinisQuickAction, source: String) {", "\n    }") ?? ""
check("voice_chat = start(.startVoice) + new chat",
      perform.contains("case .voiceChat:\n            QuickActionWorkflow.shared.start(.startVoice)\n            postNewChat()"))
check("camera_chat = start(.openCamera) + new chat",
      perform.contains("case .cameraChat:\n            QuickActionWorkflow.shared.start(.openCamera)\n            postNewChat()"))
check("new_chat = reset workflow + new chat",
      perform.contains("case .newChat:\n            QuickActionWorkflow.shared.reset(")
      && perform.contains("postNewChat()"))
let handle = between(router, "func handle(_ shortcutItem: UIApplicationShortcutItem) -> Bool {", "\n    }") ?? ""
check("long-press Quick Actions go through the same perform",
      handle.contains("perform(action, source: \"shortcutItem\")"))
check("long-press still reports unknown types as unhandled", handle.contains("return false"))
check("in-chat taps on minis://action reach DeepLinkRouter (no file-not-found alert)",
      (between(chatLinks, "if url.host == \"settings\" || url.host == \"action\" {", "return .handled") ?? "")
        .contains("DeepLinkRouter.handle(url: url, shareCoordinator: shareCoordinator)"))
// [T-deeplink-dedupe-lock] Both delivery paths go through IncomingURLRouter,
// which holds URLs while the app is locked, so `action` inherits the lock.
// (DeepLinkDedupeLockTests covers the router itself.)
check("onOpenURL hands URLs to IncomingURLRouter, which parks them while locked",
      app.contains("IncomingURLRouter.shared.receive(url, from: .swiftUI)")
      && app.contains("IncomingURLRouter.shared.appLockChanged(locked: locked)")
      && deepLink.contains("DeepLinkRouter.handle(url: url, shareCoordinator: coordinator)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
