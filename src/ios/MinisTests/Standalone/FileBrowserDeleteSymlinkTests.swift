#!/usr/bin/env swift
// [T-filebrowser-delete-symlink-target] Deleting a row in Browse Files that is
// a symlink also deleted what the link pointed to. Every bind mount is a
// symlink in the rootfs data/ folder, so deleting a writable external mount's
// row under /var/minis/mounts erased the user's real folder in the Files app
// (and /var/minis/shared, skills, memory, mcp-servers the same way).
//
// Manual repro on a build before the fix: Settings › Mount External Folders,
// add a writable folder with a test file in it; open Browse Files at
// /var/minis/mounts, swipe-delete the mount's row, confirm. The folder and its
// file are gone from the Files app.
//
//   [1] the old and new delete strategies against a real temp tree: the old
//       one (resolve the link, delete that) removes the target folder; the new
//       one (FileManager.removeItem on the link path) removes only the link
//   [2] the shipping FileBrowserDeletePolicy block (BEGIN/END in
//       Views/Rootfs/FileBrowserView.swift), compiled standalone: mount points
//       are refused, other symlinks lose only the link, plain items are deleted
//   [3] source guards: deleteItem uses the policy, no longer resolves the
//       link to delete it, the fixed mount points match the bind mounts the
//       app sets up, and the refusal message is localized
//
// Run: swift FileBrowserDeleteSymlinkTests.swift   (needs swiftc)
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

let fm = FileManager.default
let browser = source("Views/Rootfs/FileBrowserView.swift")
let misc = source("Agent/Chat/AIChatViewModel+Misc.swift")
let kernel = source("iSH/ISHKernel.m")
let catalog = source("Localizable.xcstrings")

print("[1] delete strategies on a real tree")
do {
    let root = fm.temporaryDirectory.appendingPathComponent("fbdel-\(getpid())")
    try? fm.removeItem(at: root)
    // data/var/minis/mounts/Notes -> external/Notes (what a bind mount looks like)
    func makeTree() -> (link: URL, target: URL) {
        try? fm.removeItem(at: root)
        let target = root.appendingPathComponent("external/Notes")
        let mounts = root.appendingPathComponent("data/var/minis/mounts")
        try! fm.createDirectory(at: target, withIntermediateDirectories: true)
        try! fm.createDirectory(at: mounts, withIntermediateDirectories: true)
        try! "keep me".write(to: target.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        let link = mounts.appendingPathComponent("Notes")
        try! fm.createSymbolicLink(at: link, withDestinationURL: target)
        return (link, target)
    }
    func linkExists(_ u: URL) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: u.path)) != nil }

    // Old: `try? remove(at: item.url.resolvingSymlinksInPath())`, then the link.
    var t = makeTree()
    try? fm.removeItem(at: t.link.resolvingSymlinksInPath())
    try? fm.removeItem(at: t.link)
    check("repro: the old strategy deletes the real folder behind the link",
          !fm.fileExists(atPath: t.target.path))

    // New: removeItem on the link path only.
    t = makeTree()
    try? fm.removeItem(at: t.link)
    check("new strategy removes the link", !linkExists(t.link))
    check("new strategy leaves the target folder and its file",
          fm.fileExists(atPath: t.target.appendingPathComponent("note.md").path))
    try? fm.removeItem(at: root)
}

print("[2] policy")
if let block = between(browser, "// BEGIN FileBrowserDeletePolicy", "// END FileBrowserDeletePolicy") {
    let harness = #"""
    import Foundation
    \#(block)

    func t(_ name: String, _ path: String?, _ link: Bool) {
        let a: String
        switch FileBrowserDeletePolicy.action(linuxPath: path, isSymlink: link) {
        case .deleteItem: a = "item"
        case .deleteLinkOnly: a = "link"
        case .refuseMountPoint: a = "refuse"
        }
        print("R \(name) \(a)")
    }
    t("mount_root", "/var/minis/mounts/Notes", true)
    t("mount_root_trailing", "/var/minis/mounts/Notes/", true)
    t("mount_root_not_link", "/var/minis/mounts/Notes", false)
    t("shared", "/var/minis/shared", true)
    t("memory", "/var/minis/memory", true)
    t("skills", "/var/minis/skills", true)
    t("mcp", "/var/minis/mcp-servers", true)
    t("resolv", "/etc/resolv.conf", true)
    t("inside_shared", "/var/minis/shared/proj/a.txt", false)
    t("inside_mount_dir", "/var/minis/mounts/Notes/sub", false)
    t("user_link_workspace", "/root/link-to-notes", true)
    t("mounts_dir_itself", "/var/minis/mounts", false)
    t("plain_file", "/root/a.txt", false)
    t("outside_rootfs_link", nil, true)
    t("outside_rootfs_file", nil, false)
    """#
    let dir = fm.temporaryDirectory.appendingPathComponent("fbpol-\(getpid())")
    try? fm.removeItem(at: dir)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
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
    check("external mount root is refused", r["mount_root"] == "refuse" && r["mount_root_trailing"] == "refuse")
    check("mount root is refused even if not currently a link", r["mount_root_not_link"] == "refuse")
    check("fixed binds are refused (shared, memory, skills, mcp-servers, resolv.conf)",
          ["shared", "memory", "skills", "mcp", "resolv"].allSatisfy { r[$0] == "refuse" })
    check("files inside a bind are deleted normally", r["inside_shared"] == "item" && r["inside_mount_dir"] == "item")
    check("a user's own symlink loses only the link", r["user_link_workspace"] == "link")
    check("the /var/minis/mounts folder itself is not treated as a mount", r["mounts_dir_itself"] == "item")
    check("plain file is deleted", r["plain_file"] == "item")
    check("outside the rootfs: links lose only the link, files are deleted",
          r["outside_rootfs_link"] == "link" && r["outside_rootfs_file"] == "item")
} else {
    check("// BEGIN FileBrowserDeletePolicy block present in FileBrowserView.swift", false)
}

print("[3] source guards")
let del = between(browser, "func deleteItem(_ item: FileItem) {", "/// Maps a Linux path under") ?? ""
check("deleteItem asks FileBrowserDeletePolicy", del.contains("FileBrowserDeletePolicy.action(linuxPath: logicalLinux, isSymlink: item.isSymlink)"))
check("deleteItem no longer deletes the resolved symlink target",
      !del.contains("resolvingSymlinksInPath()\n                try? MountedFolderCoordinator.remove(at: resolved)")
      && !del.contains("remove(at: resolved)"))
check("a link is removed with FileManager.removeItem on the link path", del.contains("try fm.removeItem(at: logicalURL)"))
check("mount points stop before anything is removed",
      (between(del, "if action == .refuseMountPoint {", "do {") ?? "").contains("return"))
check("refusal text is localized", del.contains("String(localized: \"\\\"%@\\\" is a folder Minis mounts here"))
check("refusal text has a catalog entry",
      catalog.contains("\"\\\"%@\\\" is a folder Minis mounts here, so it can't be deleted from the file browser."))
for name in ["minisMemoryLinuxDir", "minisSkillsLinuxDir", "minisSharedLinuxDir", "minisMcpServersLinuxDir"] {
    let value = between(misc, "static let \(name) = \"", "\"") ?? "?"
    check("fixed mount points include \(name) (\(value))", browser.contains("\"\(value)\",") && value != "?")
}
check("fixed mount points include the resolv.conf bind", kernel.contains("/etc/resolv.conf") && browser.contains("\"/etc/resolv.conf\","))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
