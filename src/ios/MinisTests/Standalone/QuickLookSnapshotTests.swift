#!/usr/bin/env swift
// [T-ios-ql-save-to-files-assert] QuickLook's "Save to Files" aborted in UIKit
// (crash point CZZvVhy8qs_ZoybsEVk8ya) when the previewed file was no longer
// exportable. Full-screen previews now get a private copy in Caches.
//
//   [1] QuickLookSnapshot, compiled from the real source block
//   [2] both full-screen previews go through it, off the main thread
//
// Run: swift QuickLookSnapshotTests.swift   (needs swiftc)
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
guard let block = between(media, "// BEGIN QuickLookSnapshot", "// END QuickLookSnapshot") else {
    print("❌ QuickLookSnapshot block not found"); exit(1)
}

print("[1] QuickLookSnapshot")
let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("qls-\\(UUID().uuidString)")
let src = base.appendingPathComponent("src"), root = base.appendingPathComponent("snap")
try! fm.createDirectory(at: src, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: base) }
let doc = src.appendingPathComponent("report.pdf")
try! Data("hello".utf8).write(to: doc)

CHECK("missing file: nil", QuickLookSnapshot.prepare(src.appendingPathComponent("gone.pdf"), root: root) == nil)
CHECK("folder: nil", QuickLookSnapshot.prepare(src, root: root) == nil)

let copy = QuickLookSnapshot.prepare(doc, root: root)!
CHECK("copy lives under the snapshot root", copy.path.hasPrefix(root.path))
CHECK("copy keeps the name", copy.lastPathComponent == "report.pdf")
CHECK("copy has the content", (try? Data(contentsOf: copy)) == Data("hello".utf8))
try! fm.removeItem(at: doc)
CHECK("copy survives the original being deleted", fm.fileExists(atPath: copy.path))

let target = src.appendingPathComponent("real-name.pdf")
try! Data("t".utf8).write(to: target)
let link = src.appendingPathComponent("link.pdf")
try! fm.createSymbolicLink(at: link, withDestinationURL: target)
let viaLink = QuickLookSnapshot.prepare(link, root: root)!
var isLink = false
if let t = try? fm.attributesOfItem(atPath: viaLink.path)[.type] as? FileAttributeType { isLink = t == .typeSymbolicLink }
CHECK("symlink: a regular file, named as opened", !isLink && viaLink.lastPathComponent == "link.pdf"
      && (try? Data(contentsOf: viaLink)) == Data("t".utf8))

var made: [URL] = []
for i in 0..<6 {
    let f = src.appendingPathComponent("f\\(i).txt"); try! Data([UInt8(i)]).write(to: f)
    made.append(QuickLookSnapshot.prepare(f, root: root)!)
    Thread.sleep(forTimeInterval: 0.02)
}
let left = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
CHECK("prune keeps \\(QuickLookSnapshot.keep) folders", left.count == QuickLookSnapshot.keep)
CHECK("the newest snapshot is kept", fm.fileExists(atPath: made.last!.path))
CHECK("the oldest snapshots are gone", !fm.fileExists(atPath: made.first!.path))
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("qls-build-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let srcFile = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("q").path
try? harness.write(to: srcFile, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", srcFile.path, "-o", bin])
check("block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("snapshot checks all pass", status == 0 && !out.contains("❌"))
}

print("[2] wiring")
let link = source("Views/Chat/AIChatView/AIChatView+LinkAndDrop.swift")
check("chat link: documents go through presentDocumentPreview",
      link.contains("} else if minisDocumentExtensions.contains(ext) {\n                    presentDocumentPreview(fileURL)"))
check("chat link: no direct previewDocumentFile = fileURL", !link.contains("previewDocumentFile = fileURL"))
check("chat link: snapshot made off the main thread",
      link.contains("await Task.detached(priority: .userInitiated) { QuickLookSnapshot.prepare(fileURL) }.value"))
check("markdown preview: linked documents use the snapshot",
      media.contains("await Task.detached(priority: .userInitiated) { QuickLookSnapshot.prepare(local) }.value")
      && !media.contains("linkedDocument = local"))
check("snapshots live in Caches", block.contains("urls(for: .cachesDirectory, in: .userDomainMask)"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
