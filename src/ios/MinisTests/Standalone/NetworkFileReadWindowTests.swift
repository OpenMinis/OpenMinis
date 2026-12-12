#!/usr/bin/env swift
// [T-netmount-read-window] file_read on a network file fetches only what the
// call returns. NetworkFileWindow (cut from AIChatViewModel+FileTools.swift and
// compiled as-is) is run against an in-memory "remote file":
//   tail reads from the end, head stops early, UTF-8 is never cut, partial
//   reads are flagged; plus source guards for the header it feeds.
//
// Run: swift NetworkFileReadWindowTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let src = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Chat/AIChatViewModel+FileTools.swift"), encoding: .utf8)) ?? ""
guard let a = src.range(of: "// BEGIN network-file-window"), let b = src.range(of: "// END network-file-window") else {
    print("❌ network-file-window block not found"); exit(1)
}
let block = String(src[a.upperBound..<b.lowerBound])
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
struct E: Error {}
final class Remote {
    let bytes: Data; var fetched = 0; var calls = 0
    init(_ d: Data) { bytes = d }
    func readAt(_ off: Int64, _ len: Int) -> Result<Data, E> {
        calls += 1
        let s = Int(min(off, Int64(bytes.count))); let e = min(s + len, bytes.count)
        fetched += e - s
        return .success(bytes.subdata(in: s..<e))
    }
}
let limit = 16 << 20
func req(tail: Bool, offset: Int = 1, lines: Int?, maxChars: Int = 80_000) -> NetworkFileWindow.Request {
    .init(tail: tail, offset: offset, lines: lines, maxChars: maxChars)
}
// A 40 MB log: "line N\\n" x many.
var log = ""; var n = 0
while log.utf8.count < 40 << 20 { n += 1; log += "line \\(n) " + String(repeating: "x", count: 60) + "\\n" }
let big = Data(log.utf8)

// tail
var r = Remote(big)
let t = try! NetworkFileWindow.read(request: req(tail: true, lines: 20), fileSize: Int64(big.count), limit: limit, readAt: r.readAt).get()
let tText = String(data: t.data, encoding: .utf8) ?? ""
let tLines = tText.split(separator: "\\n", omittingEmptySubsequences: false)
CHECK("tail 20 of 40 MB: fetches only the end (\\(r.fetched) bytes)", r.fetched <= 256 << 10)
CHECK("tail: the real last line is there", tText.hasSuffix("line \\(n) " + String(repeating: "x", count: 60) + "\\n"))
CHECK("tail: starts on a line boundary", tText.hasPrefix("line "))
CHECK("tail: >= 20 whole lines, flagged as not from the start", tLines.count >= 21 && !t.fromStart && t.toEOF && t.fileSize == Int64(big.count))

// head with a line limit
r = Remote(big)
let h = try! NetworkFileWindow.read(request: req(tail: false, lines: 50), fileSize: Int64(big.count), limit: limit, readAt: r.readAt).get()
CHECK("head 50 lines: one 1 MB chunk, not 16 MB (\\(r.fetched) bytes)", r.fetched <= 1 << 20 && r.calls == 1)
CHECK("head: partial read ends on a newline and is flagged", h.data.last == 0x0A && h.fromStart && !h.toEOF)
// head paging deep into the file
r = Remote(big)
let deep = try! NetworkFileWindow.read(request: req(tail: false, offset: 200_000, lines: 10), fileSize: Int64(big.count), limit: limit, readAt: r.readAt).get()
CHECK("head offset 200000: reads just far enough", NetworkFileWindow.newlineCount(deep.data) >= 200_009 && r.fetched < 16 << 20)
// head with no line limit stops after max_length worth
r = Remote(big)
_ = try! NetworkFileWindow.read(request: req(tail: false, lines: nil, maxChars: 1000), fileSize: Int64(big.count), limit: limit, readAt: r.readAt).get()
CHECK("head without lines stops at the first chunk for a 1000-char max", r.fetched == 1 << 20)
// whole small file
let small = Data("a\\nb\\nc\\n".utf8)
r = Remote(small)
let s1 = try! NetworkFileWindow.read(request: req(tail: false, lines: 50), fileSize: Int64(small.count), limit: limit, readAt: r.readAt).get()
CHECK("small file: whole, from start to EOF", s1.data == small && s1.fromStart && s1.toEOF)
r = Remote(small)
let s2 = try! NetworkFileWindow.read(request: req(tail: true, lines: 2), fileSize: Int64(small.count), limit: limit, readAt: r.readAt).get()
CHECK("small file tail: whole file, line numbers real", s2.data == small && s2.fromStart && s2.toEOF)
// unknown size: tail falls back to reading from the start
r = Remote(small)
let s3 = try! NetworkFileWindow.read(request: req(tail: true, lines: 2), fileSize: 0, limit: limit, readAt: r.readAt).get()
CHECK("unknown size: tail reads from the start", s3.data == small && s3.fromStart && s3.toEOF)

// UTF-8: a head cut and a tail window inside 3-byte characters
var cjk = ""; while cjk.utf8.count < (3 << 20) { cjk += "中文测试行，第\\(cjk.count)个\\n" }
let cjkData = Data(cjk.utf8)
r = Remote(cjkData)
let hc = try! NetworkFileWindow.read(request: req(tail: false, lines: nil, maxChars: 300_000), fileSize: Int64(cjkData.count), limit: limit, readAt: r.readAt).get()
CHECK("head cut inside CJK text still decodes as UTF-8", !hc.toEOF && String(data: hc.data, encoding: .utf8) != nil)
r = Remote(cjkData)
let tc = try! NetworkFileWindow.read(request: req(tail: true, lines: 30), fileSize: Int64(cjkData.count), limit: limit, readAt: r.readAt).get()
CHECK("tail window inside CJK text decodes as UTF-8", String(data: tc.data, encoding: .utf8) != nil && !tc.fromStart)
CHECK("trimIncompleteUTF8Tail drops a cut 3-byte char", NetworkFileWindow.trimIncompleteUTF8Tail(Data("ab中".utf8).dropLast(1)) == Data("ab".utf8))
CHECK("trimIncompleteUTF8Tail keeps whole text", NetworkFileWindow.trimIncompleteUTF8Tail(Data("ab中".utf8)) == Data("ab中".utf8))
CHECK("trimLeadingContinuation drops a cut char's tail", NetworkFileWindow.trimLeadingContinuation(Data("中b".utf8).dropFirst(1)) == Data("b".utf8))
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("netwin-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-O", main.path, "-o", bin])
check("block compiles standalone", cc == 0)
if cc != 0 { print(ccOut.prefix(3000)) } else {
    let (st, out) = run(bin, []); print(out, terminator: "")
    check("window checks pass", st == 0 && !out.contains("❌"))
}
let body = src.components(separatedBy: "func executeFileRead(from json: String)").dropFirst().first?
    .components(separatedBy: "func executeFileWrite(").first ?? ""
check("file_read asks for the call's window, not a fixed prefix",
      body.contains("let ask = NetworkFileWindow.Request(") && body.contains("request: ask, limit: Self.networkFileReadLimit"))
check("partial reads never claim a total line count",
      body.contains("of at least \\(totalLines) (file continues)") && body.contains("showing the last \\(shown) lines (read from the end; earlier lines not counted)"))
check("a partial head always offers next_offset", body.contains("if partialHead, nextOffset == nil, direction != \"tail\" { nextOffset = effectiveEnd + 1 }"))
check("an offset past what was read says so instead of returning nothing", body.contains("is past the first \\(fileData.count) bytes file_read reads of a network file"))
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
