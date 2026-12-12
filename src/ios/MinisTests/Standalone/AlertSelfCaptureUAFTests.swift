// [FIX-261020-13] Guards for the 1.16(5) crash on iOS 16.0.1 (iPhone15,2,
// incident 1D935B09): EXC_BAD_ACCESS, possible pointer authentication
// failure, all frames SwiftUI. Symbolicated against the 16.0.1 (20A371)
// SwiftUI, the stack is the destroy of AIChatView's body value - a
// ModifiedContent chain whose `.onReceive` positions match AIChatView.body
// exactly - and the fault is inside `destroy for AlertModifier` of the
// "Context Full" alert, right after it released its `isPresented` location.
// That location's get / set closures captured `self`, i.e. whole AIChatView
// copies: the stale-copy UAF family of CrashBatch0924Tests and
// NavMenuInstallerUAFTests.
//
//   [1] no alert binding or alert action in AIChatView's body captures self
//   [2] inputTextBinding captures the view model, not self
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift AlertSelfCaptureUAFTests.swift`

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

let view = source("Views/Chat/AIChatView/AIChatView.swift")

print("[1] the alert cluster captures no AIChatView copy")
let alerts = slice(view, from: ".alert(\"Enhanced Cache\"", to: ".fullScreenCover(item: $imageGallery)")
check("alert cluster found", !alerts.isEmpty)
for title in ["Context Near Capacity", "Context Full", "Task Running", "Clear Chat", "Compact Above", "File Not Found"] {
    check("\(title) alert is in the cluster", alerts.contains("AppLocalized(\"\(title)\")"))
}
let lines = alerts.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
let bindings = lines.filter { $0.contains("Binding(get:") }
check("the two view-model bindings remain", bindings.count == 2)
for b in bindings {
    check("binding captures [vm]: \(b.prefix(70))",
          b.contains("get: { [vm] in") && b.contains("set: { [vm] in"))
}
check("no multi-line Binding( left (those captured self)", !lines.contains { $0.hasSuffix("Binding(") })
check("optional-state alerts use presence()", alerts.components(separatedBy: "Self.presence($").count - 1 == 2)
let buttons = lines.filter { $0.hasPrefix("Button(") && ($0.hasSuffix("{") || $0.hasSuffix(" in")) }
check("found the alert buttons with bodies", buttons.count >= 10)
for b in buttons {
    check("button closure has a capture list: \(b.prefix(70))", b.contains("{ [") || b.hasSuffix("{}"))
}
let oneLine = lines.filter { $0.hasPrefix("Button(") && $0.contains("{ ") && $0.hasSuffix("}") }
for b in oneLine {
    check("one-line button captures no self: \(b.prefix(70))", b.contains("{ [") || b.hasSuffix("{}"))
}
check("no cached.vm reach-through in the cluster", !alerts.contains("cached.vm"))

print("[2] inputTextBinding")
let input = slice(view, from: "var inputTextBinding: Binding<String> {", to: "\n    }\n")
check("inputTextBinding found", !input.isEmpty)
check("binds through a local vm", input.contains("let vm = cached.vm") && input.contains("get: { vm.inputText }"))
check("closures do not reach through self", !input.contains("{ cached."))

let presence = slice(view, from: "static func presence<T>(_ item: Binding<T?>) -> Binding<Bool> {", to: "\n    }\n")
check("presence() is built from the projected Binding only",
      presence.contains("item.wrappedValue != nil") && presence.contains("item.wrappedValue = nil"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
