// [T-copied-bang-ios] Tapping the URL capsule in the tool live sheet copies the
// URL and swaps the capsule text to a "copied" label for 1.5 s. That label was
// `Text(showCopied ? "Copied!" : url)`: a ternary yields a String, which SwiftUI
// never localizes, and the catalog has no "Copied!" key anyway - so every
// language saw English. Owner decision: reuse the existing "Copied" key (23
// locales) through AppLocalized and drop the exclamation mark; no new strings.
//
// Checks:
//   1. source guard: no "Copied!" literal left, the capsule uses
//      AppLocalized("Copied"), and the URL branch stays a raw string;
//   2. the key exists in the string catalog with a zh-Hans translation;
//   3. when a Debug build is present, the COMPILED zh-Hans.lproj / ja.lproj in
//      Minis.app resolve "Copied" - the lookup AppLocalized makes once the
//      in-app language is set. Skipped (not failed) when no build exists.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift ToolLiveSheetCopiedLocalizedTests.swift`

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

let sheet = source("Views/Chat/ToolLiveSheet.swift")

print("1. Source guard: the URL capsule's copied label is localized")
check("ToolLiveSheet.swift is readable", !sheet.isEmpty)
check("no hard-coded \"Copied!\" literal", !sheet.contains("\"Copied!\""))
check("CopyableURLCapsule shows AppLocalized(\"Copied\") after a tap",
      sheet.contains("Text(showCopied ? AppLocalized(\"Copied\") : url)"))
check("the URL branch is still the raw URL (never looked up as a key)",
      !sheet.contains("Text(showCopied ? AppLocalized(\"Copied\") : AppLocalized"))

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
