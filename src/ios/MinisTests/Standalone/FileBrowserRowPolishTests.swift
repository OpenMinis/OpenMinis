#!/usr/bin/env swift
// [T-file-row-polish] File browser rows:
//   [1] FileIconKind (cut from FileBrowserView.swift and compiled as-is):
//       extension -> kind, filled glyphs, folders win over extensions
//   [2] row layout: tinted icon tile, separator under the name, chevron for
//       folders, "More" + Export round buttons (44pt hit) for files
//   [3] no action lost: one action list feeds the long-press menu AND the
//       "More" button; swipe-to-delete and the WebApp sheet stay
//
// Run: swift FileBrowserRowPolishTests.swift   (needs swiftc)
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

let browser = source("Views/Rootfs/FileBrowserView.swift")
guard let block = between(browser, "// BEGIN file-icon-kind", "// END file-icon-kind") else {
    print("❌ file-icon-kind block not found"); exit(1)
}

print("[1] icon kinds")
let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
func k(_ e: String, dir: Bool = false) -> FileIconKind { FileIconKind.of(pathExtension: e, isDirectory: dir) }
CHECK("folder, whatever its name", k("", dir: true) == .folder && k("zip", dir: true) == .folder && k("app", dir: true) == .folder)
CHECK("code: swift py js ts json c cpp html", ["swift","py","js","ts","json","c","cpp","html"].allSatisfy { k($0) == .code })
CHECK("shell scripts: sh bash zsh", ["sh","bash","zsh"].allSatisfy { k($0) == .shell })
CHECK("images: png jpg jpeg gif svg webp heic", ["png","jpg","jpeg","gif","svg","webp","heic"].allSatisfy { k($0) == .image })
CHECK("audio: mp3 wav flac m4a", ["mp3","wav","flac","m4a"].allSatisfy { k($0) == .audio })
CHECK("video: mp4 mov mkv", ["mp4","mov","mkv"].allSatisfy { k($0) == .video })
CHECK("text: txt md log csv", ["txt","md","log","csv"].allSatisfy { k($0) == .text })
CHECK("pdf", k("pdf") == .pdf)
CHECK("archives: zip tar gz tgz xz 7z", ["zip","tar","gz","tgz","xz","7z"].allSatisfy { k($0) == .archive })
CHECK("unknown / none -> other", k("") == .other && k("bin") == .other && k("db") == .other)
CHECK("extension case does not matter", k("PNG") == .image && k("Swift") == .code)
let fill: [FileIconKind: String] = [.folder: "folder.fill", .shell: "terminal.fill", .image: "photo.fill",
    .video: "film.fill", .text: "doc.text.fill", .pdf: "doc.richtext.fill", .other: "doc.fill"]
CHECK("filled glyphs", fill.allSatisfy { $0.key.symbol == $0.value })
CHECK("every kind has a glyph", FileIconKind.allCases.allSatisfy { !$0.symbol.isEmpty })
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("filerow-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("icon-kind block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("icon-kind checks all pass", status == 0 && !out.contains("❌"))
}
let tint = between(browser, "var tint: Color {", "\n    }\n}") ?? ""
check("semantic tints: folder accent, code purple, shell green, image orange, audio pink, video red, docs blue, archive brown",
      [".folder: return .accentColor", ".code: return .purple", ".shell: return .green", ".image: return .orange",
       ".audio: return .pink", ".video: return .red", ".text, .pdf: return .blue", ".archive: return .brown",
       ".other: return .gray"].allSatisfy { tint.contains($0) })
check("FileItem's icon comes from the kind", browser.contains("var iconName: String { iconKind.symbol }"))

print("[2] row layout")
let row = between(browser, "struct FileItemRow<Actions: View>: View {", "\n// MARK: - Document Export View") ?? ""
check("tinted rounded-square icon tile", row.contains("kind.tint.opacity(0.15),") && row.contains("RoundedRectangle(cornerRadius: 9, style: .continuous)"))
check("name in body, details in caption / secondary", row.contains(".font(.body)") && row.contains(".font(.caption)") && row.contains(".foregroundStyle(.secondary)"))
check("separator lines up with the name", row.contains(".alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }"))
check("row vertical padding", row.contains(".padding(.vertical, 4)"))
check("folders: soft chevron", row.contains("Image(systemName: \"chevron.right\")") && row.contains(".foregroundStyle(.tertiary)"))
check("files: More menu with the row's actions", row.contains("Menu { actions() } label: {") && row.contains("roundButtonLabel(\"ellipsis\")"))
check("files: Export as a round button, not on network-disk files",
      row.contains("if !item.isRemote {\n                        Button(action: onExport) {\n                            roundButtonLabel(\"square.and.arrow.up\")"))
check("round gray face on tertiary fill, 44pt hit", row.contains(".foregroundStyle(Color.secondary)") && row.contains(".background(Color(UIColor.tertiarySystemFill), in: Circle())")
      && row.contains("static var buttonHitSize: CGFloat { 44 }") && row.contains(".frame(width: Self.buttonHitSize, height: Self.buttonHitSize)"))
check("no bare blue export glyph left", !browser.contains("Image(systemName: \"square.and.arrow.up\")\n                        .foregroundColor(.blue)"))
check("row tap still opens / enters", row.contains(".onTapGesture {\n            onTap()"))

print("[3] actions")
let host = between(browser, "private struct FileBrowserRow: View {", "\n// MARK: - File Item Row") ?? ""
check("one action list feeds long-press menu and More", host.contains("FileItemRow(item: item, onTap: onTap, onExport: onExport) { actions }")
      && host.contains(".contextMenu { actions }"))
for (label, needle) in [("copy absolute path", "Copy Absolute Path"), ("copy to", "\"Copy to…\""), ("move to", "\"Move to…\""),
                        ("export", "Label(\"Export\""), ("add to home screen", "\"Add to Home Screen\""), ("delete", "Label(\"Delete\"")] {
    check("action kept: \(label)", (between(host, "private var actions: some View {", "\n    }\n}") ?? "").contains(needle))
}
check("swipe-to-delete kept", host.contains(".swipeActions(edge: .trailing, allowsFullSwipe: false) {"))
check("WebApp sheet kept", host.contains("WebAppAddToHomeSheet(htmlURL: item.url, sourceSessionId: nil)"))
let catalog = source("Localizable.xcstrings")
check("More / Export labels exist in the catalog", catalog.contains("\"More\" : {") && catalog.contains("\"Export\" : {"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
