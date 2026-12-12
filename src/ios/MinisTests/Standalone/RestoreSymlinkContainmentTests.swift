// Regression test for [T-ios-restore-symlink-containment] — a restore
// destination must never resolve outside its category root, including via a
// symlink planted in the root (a parent component or the leaf itself).
//
// [FIX-261030-02] Two passes, as on Windows (tree.rs contained_join +
// really_inside): `BackupPath.lexical` refuses `..`, absolute, drive / UNC,
// empty-segment and over-long package paths as TEXT (tested here with no
// filesystem), then `BackupPath.isContained` compares realpath(3) forms
// (tested against REAL directories and symlinks under a temp dir).
// [FIX-261029-11] isContained replaced a `resolvingSymlinksInPath()` pair
// that rejected every not-yet-existing file under a /private/var root (9).
//
// The BackupPath block is cut out of BackupFileTreeExporter.swift and
// compiled with this harness, so the shipped code is what runs.
//
// Run: swift RestoreSymlinkContainmentTests.swift   (needs swiftc)

import Foundation

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
func read(_ rel: String) -> String { (try? String(contentsOf: here.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
let shipped = read("../../Agent/Backup/BackupFileTreeExporter.swift")
guard let a = shipped.range(of: "// BEGIN Backup" + "Path"), let b = shipped.range(of: "// END Backup" + "Path") else {
    print("❌ BackupPath block not found"); exit(1)
}
let block = String(shipped[a.lowerBound..<b.upperBound])

// The drift guard: the rules Windows' contained_join shares with iOS, and
// where iOS is deliberately stricter. Checked against tree.rs as written.
let windowsTree = read("../../../windows/crates/minis-sync/src/backup/tree.rs")
let windowsJoin = windowsTree.range(of: "pub fn contained_join").map { String(windowsTree[$0.lowerBound...].prefix(700)) } ?? ""
let sharedRules: [(rule: String, windows: String)] = [
    ("both separators", #"rel.replace('\\', "/").split('/')"#),
    ("\".\" dropped", #"*p != ".""#),
    ("\"..\" refused", #"part == "..""#),
    ("drive / root / UNC refused", "!matches!(c, Component::Normal(_))"),
    ("nothing left refused", "any.then_some(out)"),
]
// Windows filters empty segments and so reads "/x" and "\\\\h\\s" as
// relative, has no length rule, and sees a drive letter only when built for
// Windows. iOS refuses those outright: no Minis writes them.
let iosStricter = ["empty segment", "absolute", "path too long"]
var guardFailures = 0
print("Drift guard: iOS lexical rules vs Windows contained_join")
for r in sharedRules {
    let found = windowsJoin.contains(r.windows)
    print(found ? "  ✅ shared: \(r.rule)" : "  ❌ shared: \(r.rule) - tree.rs no longer has \(r.windows)")
    if !found { guardFailures += 1 }
}
let names = ["empty path", "empty segment", "contains \"..\"", "absolute", "drive prefix", "path too long", "escapes its folder"]
let declared = names.allSatisfy { block.contains("= \"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"") }
print(declared ? "  ✅ iOS declares exactly these reasons (iOS-only: \(iosStricter.joined(separator: ", ")))" : "  ❌ iOS reasons changed")
if !declared { guardFailures += 1 }

let harness = "import Foundation\n" + block + "\nfunc isContained(_ url: URL, within root: URL) -> Bool {\n    BackupPath.isContained(url, within: root)\n}\n\n" + #"""
// MARK: - Harness

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool) {
    if actual == expected {
        print("  ✅ \(label)")
    } else {
        print("  ❌ \(label) — expected \(expected), got \(actual)")
        failures += 1
    }
}

let fm = FileManager.default
// Deliberately under /var/folders (the real temp dir), which on Darwin is
// itself reached through /var -> /private/var. That is what makes case 8 a
// genuine test of the symmetry requirement rather than a synthetic one.
let sandbox = fm.temporaryDirectory
    .appendingPathComponent("restore-containment-\(UUID().uuidString)")
let root = sandbox.appendingPathComponent("category-root")
let outside = sandbox.appendingPathComponent("outside")

try! fm.createDirectory(at: root, withIntermediateDirectories: true)
try! fm.createDirectory(at: outside, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: sandbox) }

// A real file outside the root — the thing an attacker would want to clobber.
let victim = outside.appendingPathComponent("victim.txt")
try! "victim".write(to: victim, atomically: true, encoding: .utf8)

// A normal subdirectory inside the root (the legitimate shape).
let normalDir = root.appendingPathComponent("sessions")
try! fm.createDirectory(at: normalDir, withIntermediateDirectories: true)

// A parent-component symlink INSIDE the root pointing OUT of it.
let escapeDir = root.appendingPathComponent("escape-dir")
try! fm.createSymbolicLink(at: escapeDir, withDestinationURL: outside)

// A leaf symlink INSIDE the root pointing at a file OUT of it.
let escapeLeaf = root.appendingPathComponent("escape-leaf.txt")
try! fm.createSymbolicLink(at: escapeLeaf, withDestinationURL: victim)

print("Path traversal (must still be rejected — no regression)")
// 1. `..` traversal
check("1. ../ escapes root",
      isContained(root.appendingPathComponent("a/../../etc/passwd"), within: root), false)
// 2. absolute path outside
check("2. absolute /etc/passwd",
      isContained(URL(fileURLWithPath: "/etc/passwd"), within: root), false)
// 6. cross-category / sibling root
check("6. sibling directory outside root",
      isContained(outside.appendingPathComponent("f.txt"), within: root), false)
// 7. prefix impostor: /a/b-evil must not count as inside /a/b
let impostor = sandbox.appendingPathComponent("category-root-evil")
try! fm.createDirectory(at: impostor, withIntermediateDirectories: true)
check("7. prefix impostor (root-evil)",
      isContained(impostor.appendingPathComponent("f.txt"), within: root), false)

print("\nSymlink containment (the fix)")
// 3. parent-component symlink inside root pointing outside
check("3. parent symlink escaping root",
      isContained(escapeDir.appendingPathComponent("victim.txt"), within: root), false)
// 4. leaf symlink pointing outside
check("4. leaf symlink escaping root",
      isContained(escapeLeaf, within: root), false)
// A symlink that stays INSIDE the root is still fine.
let innerLink = root.appendingPathComponent("inner-link")
try! fm.createSymbolicLink(at: innerLink, withDestinationURL: normalDir)
check("4b. symlink staying inside root is allowed",
      isContained(innerLink.appendingPathComponent("f.txt"), within: root), true)

print("\nLegitimate restores (must NOT be rejected — the regression that matters)")
// 5. non-existent leaf: the normal case for every file being written.
check("5. non-existent leaf inside root",
      isContained(normalDir.appendingPathComponent("not-created-yet.json"), within: root), true)
check("5b. deep non-existent path inside root",
      isContained(root.appendingPathComponent("a/b/c/d.json"), within: root), true)
check("5c. root itself",
      isContained(root, within: root), true)
check("5d. existing directory inside root",
      isContained(normalDir, within: root), true)

// 8. /var vs /private/var symmetry. On Darwin the temp dir already sits behind
// that system symlink, so resolving only one side would make EVERY case above
// fail. Assert it explicitly with both spellings of the same location.
print("\n/var <-> /private/var symmetry (asymmetric resolution would break all restores)")
let varRoot = URL(fileURLWithPath: "/var/folders")
let privateVarRoot = URL(fileURLWithPath: "/private/var/folders")
// IMPORTANT — what `resolvingSymlinksInPath()` actually does, verified with a
// probe rather than assumed: it resolves only the portion of the path that
// EXISTS. A non-existent trailing component is left exactly as written, so
// `<symlinked-root>/not-yet.txt` does NOT get rewritten to
// `<real-root>/not-yet.txt`. That is precisely the behaviour the production
// call site relies on (case 5: writing a file that is not there yet must be
// allowed), so the assertions below deliberately use paths that EXIST on both
// spellings. Asserting interchangeability for a non-existent leaf would be
// testing something Foundation does not promise — and the real caller always
// passes `containmentRoot(for:)`, i.e. both sides come from the same API and
// therefore the same spelling.
if fm.fileExists(atPath: varRoot.path), fm.fileExists(atPath: privateVarRoot.path) {
    check("8. /var/... root and /private/var/... root are the same place",
          isContained(varRoot, within: privateVarRoot), true)
    check("8b. and symmetrically",
          isContained(privateVarRoot, within: varRoot), true)
    // An existing path reached through the /var spelling is inside the
    // /private/var root. This is the case that fails outright if only one
    // side of isContained() is resolved.
    check("8c. existing /var/folders/... target inside /private/var/folders root",
          isContained(fm.temporaryDirectory, within: privateVarRoot), true)
} else {
    print("  ⏭  skipped — no /var -> /private/var symlink on this host")
}
// Same property, proven without depending on any system layout: a symlinked
// root and the real root it points at must be interchangeable for paths that
// exist.
let linkedRoot = sandbox.appendingPathComponent("linked-root")
try! fm.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
check("8d. symlinked root accepts an existing target under the real root",
      isContained(normalDir, within: linkedRoot), true)
check("8e. real root accepts an existing target reached via the symlinked root",
      isContained(linkedRoot.appendingPathComponent("sessions"), within: root), true)

// 9. [FIX-261029-11] The root in the /private/var form - what the App Group
// container hands back - and a file that does not exist yet, several levels
// down. `resolvingSymlinksInPath()` stripped /private from the existing root
// but not from the missing file, so this was "outside" and a restored skill
// kept only its SKILL.md.
print("\n/private/var root, file not written yet (the skill restore)")
let unresolvedSandbox = sandbox.standardizedFileURL.path.hasPrefix("/private/")
    ? String(sandbox.standardizedFileURL.path.dropFirst("/private".count)) : sandbox.standardizedFileURL.path
if unresolvedSandbox.hasPrefix("/var/") {
    let privRoot = URL(fileURLWithPath: "/private" + unresolvedSandbox).appendingPathComponent("category-root")
    let varRoot2 = URL(fileURLWithPath: unresolvedSandbox).appendingPathComponent("category-root")
    check("9. new scripts/run.sh under a /private/var root",
          isContained(privRoot.appendingPathComponent("skill/scripts/run.sh"), within: privRoot), true)
    check("9b. new file under the /var spelling of the same root",
          isContained(varRoot2.appendingPathComponent("skill/scripts/run.sh"), within: varRoot2), true)
    check("9c. new file spelled /var inside the /private/var root, and the reverse",
          isContained(varRoot2.appendingPathComponent("a/b.txt"), within: privRoot)
          && isContained(privRoot.appendingPathComponent("a/b.txt"), within: varRoot2), true)
    check("9d. ../ out of a /private/var root is still outside",
          isContained(privRoot.appendingPathComponent("x/../../outside/v.txt"), within: privRoot), false)
} else {
    print("  ⏭  skipped — temp dir is not under /var on this host")
}


// [FIX-261030-02] The first pass: text only, no filesystem.
print("\nLexical pass (pure function, no filesystem)")
func rej(_ s: String) -> BackupPath.Rejection? { if case .failure(let r) = BackupPath.lexical(s) { return r }; return nil }
func ok(_ s: String) -> String? { if case .success(let p) = BackupPath.lexical(s) { return p }; return nil }
check("L1. ../x: contains \"..\"", rej("../x") == .parent, true)
check("L2. a/../../x: contains \"..\"", rej("a/../../x") == .parent, true)
check("L3. a/b/.. (even when it would stay inside): contains \"..\"", rej("skills/s/a/..") == .parent, true)
check("L4. /etc/passwd: absolute", rej("/etc/passwd") == .absolute, true)
check("L5. \\etc\\passwd: absolute", rej("\\etc\\passwd") == .absolute, true)
check("L6. C:\\Windows\\x: drive prefix", rej("C:\\Windows\\x") == .drivePrefix, true)
check("L7. c:/x and z:x: drive prefix", rej("c:/x") == .drivePrefix && rej("z:x") == .drivePrefix, true)
check("L8. \\\\server\\share\\x: drive prefix (UNC)", rej("\\\\server\\share\\x") == .drivePrefix, true)
check("L9. //server/share/x: drive prefix (UNC)", rej("//server/share/x") == .drivePrefix, true)
check("L10. ./C:/x: still the start", rej("./C:/x") == .drivePrefix, true)
check("L11. a//b, a/, a\\\\b: empty segment", rej("a//b") == .emptySegment && rej("a/") == .emptySegment && rej("a\\\\b") == .emptySegment, true)
check("L12. empty, \".\" and \"./.\": empty path", rej("") == .empty && rej(".") == .empty && rej("./.") == .empty, true)
check("L13. a/./b -> a/b, ./a -> a", ok("a/./b") == "a/b" && ok("./a") == "a", true)
check("L14. a\\b\\c.md (a hand-edited package) -> a/b/c.md", ok("skills\\s\\c.md") == "skills/s/c.md", true)
check("L15. a deep normal path is kept as written",
      ok("skills/my-skill/references/api/v2/notes/deep.md") == "skills/my-skill/references/api/v2/notes/deep.md", true)
check("L16. Chinese and emoji names are kept", ok("skills/技能/说明文档 🚀.md") == "skills/技能/说明文档 🚀.md", true)
check("L17. a colon further down is an ordinary name (c:notes.md, 12:30.txt)",
      ok("skills/s/c:notes.md") == "skills/s/c:notes.md" && ok("shared/12:30.txt") == "shared/12:30.txt", true)
check("L18. dotfiles and ... are names, not ..", ok("skills/s/.env") == "skills/s/.env" && ok("skills/s/...") == "skills/s/...", true)
let n255 = String(repeating: "a", count: 255), n256 = String(repeating: "a", count: 256)
check("L19. a 255-byte segment is fine, 256 is too long", ok("skills/" + n255) != nil && rej("skills/" + n256) == .tooLong, true)
let cjk85 = String(repeating: "文", count: 85), cjk86 = String(repeating: "文", count: 86)
check("L20. 85 CJK characters (255 bytes) fine, 86 (258 bytes) too long",
      ok("skills/s/" + cjk85) != nil && rej("skills/s/" + cjk86) == .tooLong, true)
let longPath = (0..<120).map { _ in "abcdefgh" }.joined(separator: "/")
check("L21. a path over 1024 bytes is too long", longPath.utf8.count > 1024 && rej(longPath) == .tooLong, true)
check("L22. the reasons the report shows",
      BackupPath.Rejection.allCases.map(\.rawValue)
        == ["empty path", "empty segment", "contains \"..\"", "absolute", "drive prefix", "path too long", "escapes its folder"], true)

print("\nBoth passes together")
check("B1. skill/./scripts/run.sh: normalized, then inside the root",
      ok("s/./scripts/run.sh").map { isContained(root.appendingPathComponent($0), within: root) } == true, true)
check("B2. the parent symlink is caught by the second pass, not the first",
      ok("escape-dir/victim.txt") != nil && !isContained(root.appendingPathComponent("escape-dir/victim.txt"), within: root), true)

print(failures == 0 ? "\n✅ all checks passed" : "\n❌ \(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)

"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("containment-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
guard cc == 0 else { print("❌ the shipped BackupPath does not compile standalone\n\(ccOut)"); exit(1) }
let (status, out) = run(bin, [])
print(out, terminator: "")
exit(status == 0 && guardFailures == 0 ? 0 : 1)
