// Tests for [FIX-261107-20]: rotating the phone while a file preview opened
// from the chat is up no longer closes the preview.
//
// On an iPhone Plus / Pro Max the size class is compact in portrait and
// regular in landscape, so a rotation swapped ContentView's stack layout for
// the split layout. Each hosts its own AIChatView, so the chat's preview state
// (previewDocumentFile -> .quickLookPreview, etc.) was torn down and the
// preview dismissed. The fix holds the current layout while a screen is
// presented and applies the swap once it is closed.
//
//   [1] decision logic, ported from ContentView.resolveWideLayout
//   [2] wiring (source guards)
//
// Standalone: `swift RotationKeepsPreviewTests.swift`.

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

// MARK: - [1] Port of the decision

func resolveWideLayout(target: Bool, current: Bool, screenPresented: Bool) -> Bool {
    guard target != current, screenPresented else { return target }
    return current
}

print("[1] decision")
check("no change requested -> keep", resolveWideLayout(target: true, current: true, screenPresented: true) == true)
check("rotate to landscape, nothing presented -> swap to split",
      resolveWideLayout(target: true, current: false, screenPresented: false) == true)
check("rotate to landscape with preview up -> stay on stack",
      resolveWideLayout(target: true, current: false, screenPresented: true) == false)
check("rotate back to portrait with preview up -> stay on split",
      resolveWideLayout(target: false, current: true, screenPresented: true) == true)
check("preview closed afterwards -> swap applies",
      resolveWideLayout(target: false, current: true, screenPresented: false) == false)

// MARK: - [2] Source guards

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
let content = source("Views/ContentView/ContentView.swift")
let layout = source("Views/ContentView/ContentView+Layout.swift")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")

print("[2] wiring")
check("body routes the size class through the presentation hold",
      content.contains("heldWideLayout ?? wideLayoutHeldForPresentation(layoutSizeClass == .regular)"))
check("body reads the recheck counter so it re-evaluates after the preview closes",
      content.contains("let _ = presentationLayoutRecheck"))
check("a task per size class waits for the preview, then rechecks",
      content.contains(".task(id: layoutSizeClass == .regular)")
        && content.contains("waitForPresentationThenRecheckLayout(target: layoutSizeClass == .regular)"))
check("the port matches the app's decision",
      layout.contains("guard target != current, screenPresented else { return target }\n        return current"))
check("the recheck bumps the counter only while the swap is still pending",
      layout.contains("guard !Task.isCancelled, target != isWideLayout else { return }\n        presentationLayoutRecheck &+= 1"))
check("presented screens are detected on the key window's controller tree",
      layout.contains("presentedViewController != nil") && layout.contains("controller.children.contains(where: presentsScreen)"))
// [FEAT-261108-03 G12] Changed: the PDF preview is now QuickLook presented
// as a controller from the app window's topmost controller (to carry a
// Floating Window button), which the presented-screen check above holds the
// layout for, and which a layout swap does not own.
check("the PDF preview is a presented controller (held by the check above), started from AIChatView",
      source("Views/Chat/AIChatView/AIChatView+LinkAndDrop.swift").contains("FloatingQuickLookController.present(safe)")
      && source("Views/Chat/AIChatView/Floating/FloatingWindowHost.swift").contains("top.present(controller, animated: true)"))

if failures > 0 { print("❌ \(failures) failure(s)"); exit(1) }
print("✅ all passed")
