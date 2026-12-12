// [T-a5-inline-code-copied-toast] Tapping inline code (backtick-highlighted text)
// copies it and shows a small "Copied" label above it. That label was the
// hard-coded English literal `toast.text = "Copied"`, so it stayed English in
// every language, while selection copy follows the app language. The key
// "Copied" is already translated in Localizable.xcstrings; the toast now reads
// it through AppLocalized, which follows the in-app language override.
//
// Checks:
//   1. source guard: neither inline-code tap path keeps the English literal, and
//      both use AppLocalized("Copied");
//   2. the key exists in the string catalog with a zh-Hans translation (no new
//      strings were needed);
//   3. when a Debug build is present, the COMPILED zh-Hans.lproj in Minis.app
//      resolves "Copied" to the Chinese text - the same lookup AppLocalized makes
//      once the in-app language bundle is zh-Hans. Skipped (not failed) when no
//      build exists.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift InlineCodeCopiedToastLocalizedTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

let paths = [
    "Views/Chat/Markdown/TextKit/SelectableMarkdownTextView.swift",  // live path
    "Views/Chat/MarkdownRenderView.swift",                           // same feature, older view
]

print("1. Source guard: the inline-code toast is localized")
for rel in paths {
    let s = source(rel)
    let name = (rel as NSString).lastPathComponent
    check("\(name) is readable", !s.isEmpty)
    check("\(name): no hard-coded toast.text = \"Copied\"", !s.contains("toast.text = \"Copied\""))
    check("\(name): toast.text = AppLocalized(\"Copied\")", s.contains("toast.text = AppLocalized(\"Copied\")"))
}

print("\n2. String catalog already has the key")
let catalogURL = iosRoot.appendingPathComponent("Localizable.xcstrings")
let catalog = (try? Data(contentsOf: catalogURL))
    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
let entry = (catalog?["strings"] as? [String: Any])?["Copied"] as? [String: Any]
let locs = entry?["localizations"] as? [String: Any] ?? [:]
func value(_ locale: String) -> String? {
    ((locs[locale] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
}
check("\"Copied\" is a key in Localizable.xcstrings", entry != nil)
check("it has a zh-Hans translation (已复制)", value("zh-Hans") == "已复制")
check("it is translated for at least 20 locales", locs.count >= 20)

print("\n3. Compiled bundle resolves the key (closest to device without one)")
let app = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("build/DerivedData/Build/Products/Debug-iphoneos/Minis.app")
if let zh = Bundle(path: app.appendingPathComponent("zh-Hans.lproj").path) {
    let resolved = zh.localizedString(forKey: "Copied", value: "<missing>", table: nil)
    check("Minis.app/zh-Hans.lproj: \"Copied\" → \(resolved)", resolved == "已复制")
    if let ja = Bundle(path: app.appendingPathComponent("ja.lproj").path) {
        let r = ja.localizedString(forKey: "Copied", value: "<missing>", table: nil)
        check("Minis.app/ja.lproj: \"Copied\" → \(r)", r == value("ja"))
    }
} else {
    print("  ⏭️  no Debug build at \(app.path) - skipped")
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
