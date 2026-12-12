#!/usr/bin/env swift
// [T-md-preview-links] A user opened a README from a chat link and tapped a
// link inside it to another document: nothing happened, with relative and
// absolute links alike. The markdown FILE preview sheet installed no link
// handler, so `minis://workspace/…` went to the system (DeepLinkRouter drops
// the unknown host) and `docs/guide.md` had no scheme to go anywhere.
//
//   [1] the shipping MarkdownPreviewLink block (BEGIN/END in
//       Views/Chat/MinisMediaViews.swift), compiled standalone against a
//       temp directory tree: relative, ../, %-encoded, minis://, /var/minis,
//       guest-absolute, file://, anchors, web links, missing files
//   [2] source guards: the preview routes taps through it, and the chat
//       passes its session id
//
// Run: swift MarkdownPreviewLinkTests.swift   (needs swiftc)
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

let media = source("Views/Chat/MinisMediaViews.swift")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")

print("[1] link targets")
if let block = between(media, "// BEGIN MarkdownPreviewLink", "// END MarkdownPreviewLink") {
    // The harness builds a fake session tree and prints `R <name> <result>`.
    let harness = #"""
    import Foundation
    \#(block)

    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let session = root.appendingPathComponent("session")
    let ws = session.appendingPathComponent("workspace")
    let rootfs = root.appendingPathComponent("rootfs")
    let fm = FileManager.default
    for d in [ws.appendingPathComponent("proj/docs"), rootfs.appendingPathComponent("etc")] {
        try! fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    for f in ["proj/README.md", "proj/docs/guide.md", "proj/docs/中文 指南.md", "proj/notes.txt", "top.md"] {
        try! "x".write(to: ws.appendingPathComponent(f), atomically: true, encoding: .utf8)
    }
    try! "x".write(to: rootfs.appendingPathComponent("etc/motd"), atomically: true, encoding: .utf8)
    let readme = ws.appendingPathComponent("proj/README.md")

    // Same shape as AIChatViewModel.resolveMinisURL for one session.
    func resolveMinis(_ u: URL) -> URL? {
        guard u.scheme == "minis", let host = u.host else { return nil }
        let f = session.appendingPathComponent(host).appendingPathComponent(u.path)
        return fm.fileExists(atPath: f.path) ? f : nil
    }
    func t(_ name: String, _ link: String) {
        guard let url = URL(string: link) else { print("R \(name) NOURL"); return }
        let r = MarkdownPreviewLink.target(for: url, documentURL: readme, resolveMinis: resolveMinis,
                                           rootfsRoot: rootfs, exists: { fm.fileExists(atPath: $0.path) })
        let out: String
        switch r {
        case .external: out = "external"
        case .ignore: out = "ignore"
        case .missing(let n): out = "missing:\(n)"
        case .file(let f): out = "file:" + f.standardizedFileURL.path.replacingOccurrences(of: root.standardizedFileURL.path, with: "")
        }
        print("R \(name) \(out)")
    }
    t("relative", "docs/guide.md")
    t("dot_relative", "./docs/guide.md")
    t("parent", "../top.md")
    t("encoded_cjk", "docs/%E4%B8%AD%E6%96%87%20%E6%8C%87%E5%8D%97.md")
    t("fragment", "docs/guide.md#install")
    t("anchor_only", "#install")
    t("minis", "minis://workspace/proj/docs/guide.md")
    t("minis_missing", "minis://workspace/proj/nope.md")
    t("var_minis", "/var/minis/workspace/proj/notes.txt")
    t("guest_abs", "/etc/motd")
    t("file_url", readme.absoluteString)
    t("https", "https://example.com/a.md")
    t("mailto", "mailto:a@example.com")
    t("relative_missing", "docs/missing.md")
    """#
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mdlink-\(getpid())")
    try? FileManager.default.removeItem(at: dir)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let src = dir.appendingPathComponent("main.swift"), exe = dir.appendingPathComponent("h")
    try! harness.write(to: src, atomically: true, encoding: .utf8)
    let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", exe.path])
    check("block compiles standalone", cs == 0)
    if cs != 0 { print(cout) }
    let tree = dir.appendingPathComponent("tree")
    let (rs, out) = cs == 0 ? run(exe.path, [tree.path]) : (-1, "")
    check("harness ran", rs == 0)
    if rs != 0 { print(out) }
    var r: [String: String] = [:]
    for line in out.split(separator: "\n") where line.hasPrefix("R ") {
        let kv = line.dropFirst(2).split(separator: " ", maxSplits: 1).map(String.init)
        if kv.count == 2 { r[kv[0]] = kv[1] }
    }
    let guide = "file:/session/workspace/proj/docs/guide.md"
    check("relative link resolves against the document's folder", r["relative"] == guide)
    check("./ relative link", r["dot_relative"] == guide)
    check("../ climbs out of the document's folder", r["parent"] == "file:/session/workspace/top.md")
    check("percent-encoded CJK + space filename", r["encoded_cjk"] == "file:/session/workspace/proj/docs/中文 指南.md")
    check("#fragment is dropped for the file lookup", r["fragment"] == guide)
    check("same-document #anchor is a no-op", r["anchor_only"] == "ignore")
    check("minis:// resolves through the session resolver", r["minis"] == guide)
    check("missing minis:// target is reported, not silently dropped", r["minis_missing"] == "missing:nope.md")
    check("/var/minis/<scope>/… maps to minis://", r["var_minis"] == "file:/session/workspace/proj/notes.txt")
    check("other guest absolute path lives under the rootfs", r["guest_abs"] == "file:/rootfs/etc/motd")
    check("file:// opens as-is", r["file_url"] == "file:/session/workspace/proj/README.md")
    check("https goes to the system", r["https"] == "external")
    check("mailto goes to the system", r["mailto"] == "external")
    check("missing relative target is reported", r["relative_missing"] == "missing:missing.md")
} else {
    check("// BEGIN MarkdownPreviewLink block present in MinisMediaViews.swift", false)
}

print("[2] source guards")
let preview = between(media, "struct MinisMarkdownPreviewView: View {", "// MARK: - minis:// HTML Preview") ?? ""
check("preview overrides openURL for the rendered document",
      preview.contains(".environment(\\.openURL, OpenURLAction { url in") && preview.contains("handleLink(url)"))
check("handleLink goes through MarkdownPreviewLink.target", preview.contains("MarkdownPreviewLink.target("))
check("minis:// resolution is scoped to the preview's session",
      preview.contains("AIChatViewModel.resolveMinisURL($0, sessionId: sid)"))
check("content reloads when the shown document changes", preview.contains(".task(id: filePreviewFingerprint(currentURL))"))
check("chat passes its session id to the preview",
      chat.contains("MinisMarkdownPreviewView(fileURL: fileURL, sessionId: vm.sessionId)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
