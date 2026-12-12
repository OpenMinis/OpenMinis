// [INV-261109-03] MessageListLayout's deinit self-check: the pure
// LayoutAttributesAudit block compiled from MessageListLayout.swift and run
// against real objects and a freed-and-reused stand-in, plus a source guard
// on the deinit that uses it.
//
// Run: swift LayoutAttributesAuditTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
func source(_ rel: String) -> String { (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let layout = source("Agent/MessageList/MessageListLayout.swift")
guard let block = between(layout, "// BEGIN LayoutAttributesAudit", "// END LayoutAttributesAudit") else {
    print("❌ LayoutAttributesAudit block not found"); exit(1)
}

let harness = "import Foundation\n" + block + #"""

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name) \(detail)")
    if !ok { failures += 1 }
}

final class Attr: NSObject {}
final class Other: NSObject {}
let keep: [AnyObject] = [Attr(), Attr(), Attr(), Other()]
let expected = UInt(bitPattern: unsafeBitCast(Attr.self as AnyClass, to: UnsafeRawPointer.self))

// The block an element pointed at, freed and now owned by a pthread mutex.
let reused = UnsafeMutablePointer<UInt64>.allocate(capacity: 8)
reused.initialize(repeating: 0, count: 8)
reused[0] = 0x4d555458
reused[1] = 0x1111

let refs = UnsafeMutablePointer<UInt>.allocate(capacity: 5)
refs[0] = UInt(bitPattern: Unmanaged.passUnretained(keep[0]).toOpaque())
refs[1] = UInt(bitPattern: Unmanaged.passUnretained(keep[1]).toOpaque())
refs[2] = UInt(bitPattern: reused)
refs[3] = UInt(bitPattern: Unmanaged.passUnretained(keep[2]).toOpaque())
refs[4] = UInt(bitPattern: Unmanaged.passUnretained(keep[3]).toOpaque())

print("▶️  scan")
let clean = LayoutAttributesAudit.scan(elements: UnsafeRawPointer(refs), count: 2, expectedClass: expected)
check("live objects of the class pass", clean.bad.isEmpty && clean.badCount == 0 && clean.checked == 2)
let r = LayoutAttributesAudit.scan(elements: UnsafeRawPointer(refs), count: 5, expectedClass: expected)
check("the reused block and the object of another class are found, in order",
      r.badCount == 2 && r.checked == 5 && r.bad.map(\.index) == [2, 4], "\(r.bad)")
check("the reused block's address and its MUTX word are reported",
      r.bad.first == .init(index: 2, address: UInt(bitPattern: reused), isa: 0x4d555458))
let capped = LayoutAttributesAudit.scan(elements: UnsafeRawPointer(refs), count: 5, expectedClass: 0x8, limit: 1)
check("at most `limit` details, every one counted", capped.bad.count == 1 && capped.badCount == 5)
let none = LayoutAttributesAudit.scan(elements: UnsafeRawPointer(refs), count: 0, expectedClass: expected)
check("an empty array checks nothing", none.checked == 0 && none.bad.isEmpty)

print("▶️  words")
let w = LayoutAttributesAudit.words(at: UInt(bitPattern: reused), count: 2)
check("words: hex of the block", w == "000000004d555458 0000000000001111", w)
check("words: an unmapped address says so instead of faulting", LayoutAttributesAudit.words(at: 0x10) == "unreadable")

withExtendedLifetime(keep) {}
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("layoutaudit-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let file = tmp.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", file.path]
try! p.run(); p.waitUntilExit()
var failures = p.terminationStatus == 0 ? 0 : 1

func check(_ name: String, _ ok: Bool) {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)")
    if !ok { failures += 1 }
}
print("▶️  MessageListLayout deinit (source guard)")
check("the deinit scans the attributes as raw words before they are released",
      layout.contains("    deinit {\n        // [INV-261109-03]")
      && layout.contains("itemAttributes.withUnsafeBufferPointer { buf -> LayoutAttributesAudit.Result? in")
      && layout.contains("LayoutAttributesAudit.scan(elements: UnsafeRawPointer(base), count: buf.count, expectedClass: expected)"))
check("a foreign element goes to the crash breadcrumbs and the log, nothing else",
      layout.contains("CrashBreadcrumbs.record(\"layout.attrs_bad\",")
      && layout.contains("AppLogger(category: \"LayoutAudit\").fault(\"[INV-261109-03] MessageListLayout deinit:"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ FAILED")
exit(failures == 0 ? 0 : 1)
