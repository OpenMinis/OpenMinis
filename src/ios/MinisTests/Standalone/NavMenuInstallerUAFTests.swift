// [T-ios-crash-navmenu-installer-uaf] Guards for the 1.16(4) crash on iOS 16.2
// (crashpoint BSew_MBpHa49KG00joB3lH): EXC_BAD_ACCESS under
// `destroy for ChatNavMenuBarItemInstaller` -> the outlined destroy of an
// AIChatView copy (its first call is AIChatView's metadata accessor) -> a jump
// into freed memory. The installer (d3b711f21) stores ChatTrailingMenuButton,
// whose closures captured AIChatView; releasing one during graph teardown
// destroyed that stale copy after its @State boxes were gone. Same family as
// CrashBatch0924Tests [1].
//
//   [1] every closure handed to ChatTrailingMenuButton captures only
//       composerActions and sends a .menu action
//   [2] handleMenuAction handles every ChatMenuAction case, and the
//       composerActions handler routes .menu to it
//   [3] the bar-item installer only runs on iOS 26+ (older systems keep the
//       ToolbarItem-hosted button)
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift NavMenuInstallerUAFTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func slice(_ s: String, from a: String, to b: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.lowerBound..<r1.upperBound])
}

let menu = source("Views/Chat/AIChatView/AIChatView+TrailingMenu.swift")
let channel = source("Views/Chat/AIChatView/Composer/ComposerActionChannel.swift")
let inputBar = source("Views/Chat/AIChatView/AIChatView+InputBar.swift")
let host = source("Views/Chat/AIChatView/Toolbar/ChatToolbarHost.swift")

print("[1] menu closures capture only composerActions")
let builder = slice(menu, from: "var trailingMenuButton: ChatTrailingMenuButton {", to: "\n        )\n    }\n")
check("trailingMenuButton found", !builder.isEmpty)
let button = slice(host, from: "struct ChatTrailingMenuButton: UIViewRepresentable {", to: "func makeCoordinator()")
let closureFields = button.split(separator: "\n").compactMap { line -> String? in
    let t = line.trimmingCharacters(in: .whitespaces)
    guard t.hasPrefix("let "), t.contains("-> Void") else { return nil }
    return String(t.dropFirst(4).prefix { $0 != ":" })
}
check("ChatTrailingMenuButton has its 21 closure fields", closureFields.count == 21)
for field in closureFields {
    let line = builder.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("\(field): {") }
    let text = line.map(String.init) ?? ""
    check("\(field) captures [composerActions] and sends .menu",
          text.contains("{ [composerActions]") && text.contains("composerActions.send(.menu(."))
}
let argLines = builder.split(separator: "\n").filter { line in
    closureFields.contains { line.trimmingCharacters(in: .whitespaces).hasPrefix("\($0): ") }
}
check("no menu closure spans several lines (no inline body left)", argLines.allSatisfy { $0.hasSuffix("},") || $0.hasSuffix("}") })

print("[2] the handler covers every action")
let enumBody = slice(channel, from: "enum ChatMenuAction {", to: "\n}")
let cases = enumBody.split(separator: "\n")
    .filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("case ") }
    .flatMap { $0.trimmingCharacters(in: .whitespaces).dropFirst(5).split(separator: ",") }
    .map { String($0.trimmingCharacters(in: .whitespaces).prefix { $0 != "(" }) }
check("ChatMenuAction has 21 cases (one per closure)", cases.count == 21)
let handler = slice(menu, from: "func handleMenuAction(_ action: ChatMenuAction) {", to: "\n    }\n")
for c in cases {
    check("handleMenuAction handles .\(c)", handler.contains("case .\(c):") || handler.contains("case .\(c)("))
}
check("channel carries .menu", channel.contains("case menu(ChatMenuAction)"))
check("composerActions handler routes .menu", inputBar.contains("case .menu(let menuAction): handleMenuAction(menuAction); return true"))

print("[3] bar-item path is iOS 26+ only")
let enabled = slice(host, from: "static var isEnabled: Bool {", to: "\n    }")
check("isEnabled returns false before iOS 26", enabled.contains("guard #available(iOS 26, *) else { return false }"))
// [FIX-261030-15] The trailing button now always stays in the toolbar; it is
// collapsed only while the installer is on AND its item is in place.
check("toolbar keeps the trailing button when the installer is off",
      source("Views/Chat/AIChatView/AIChatView.swift").contains("trailingCollapsed: ChatNavMenuBarItem.isEnabled && !navMenuFallbackShown"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
