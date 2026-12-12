// [FEAT-261110-01] apple-vision document (OpenMinis#553): the pure parts of
// VisionDocumentBridge.swift - page selection, merged-cell grids, Markdown
// tables, the per-page text - compiled from the source block, plus source
// guards on the CLI wiring (iOS 26 gate, options, one run at a time, the
// original never written).
//
// Run: swift VisionDocumentFormatTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
func source(_ rel: String) -> String { (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let bridge = source("NativeOffloads/VisionDocumentBridge.swift")
let vision = source("NativeOffloads/VisionOffload.m")
guard let block = between(bridge, "// BEGIN VisionDocumentFormat", "// END VisionDocumentFormat") else {
    print("❌ VisionDocumentFormat block not found"); exit(1)
}

let harness = "import Foundation\n" + block + #"""

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name) \(detail)")
    if !ok { failures += 1 }
}
typealias F = VisionDocumentFormat
func pages(_ s: String?, _ n: Int) -> [Int]? { if case .success(let p) = F.parsePages(s, pageCount: n) { return p }; return nil }
func pageError(_ s: String?, _ n: Int) -> String? { if case .failure(.invalid(let m)) = F.parsePages(s, pageCount: n) { return m }; return nil }

print("▶️  --pages")
check("default and 'all' are every page", pages(nil, 3) == [1, 2, 3] && pages("all", 3) == [1, 2, 3] && pages(" ALL ", 2) == [1, 2])
check("single, range, list, open end; sorted, no duplicates", pages("3", 5) == [3] && pages("1-3", 5) == [1, 2, 3]
      && pages("5,2,4-5", 6) == [2, 4, 5] && pages("4-", 6) == [4, 5, 6] && pages(" 1 , 3 ", 4) == [1, 3])
check("page 0, reversed, junk and empty items are errors", pageError("0", 3) != nil && pageError("3-1", 5) != nil
      && pageError("a", 3) != nil && pageError("1,,2", 3) != nil && pageError("-2", 3) != nil)
check("a page past the end is an error that names the page count",
      pageError("7", 3)?.contains("has 3 pages") == true && pageError("2", 1)?.contains("has 1 page.") == true)
check("an empty document selects nothing", pages(nil, 0) == [])
check("range text", F.rangeText([1, 2, 3, 7, 9, 10]) == "1-3,7,9-10" && F.rangeText([]) == "" && F.rangeText([4]) == "4")

print("▶️  tables")
// 3x3 with a header cell spanning two columns and a cell spanning two rows.
let cells: [F.Cell] = [
    .init(row: 0, col: 0, rowSpan: 1, colSpan: 2, text: "Item"),
    .init(row: 0, col: 2, rowSpan: 1, colSpan: 1, text: "Cost"),
    .init(row: 1, col: 0, rowSpan: 2, colSpan: 1, text: "Labour"),
    .init(row: 1, col: 1, rowSpan: 1, colSpan: 1, text: "Day"),
    .init(row: 1, col: 2, rowSpan: 1, colSpan: 1, text: "100"),
    .init(row: 2, col: 1, rowSpan: 1, colSpan: 1, text: "Night|late"),
    .init(row: 2, col: 2, rowSpan: 1, colSpan: 1, text: "1\n50"),
]
let g = F.grid(cells)
check("grid size covers the spans", g.count == 3 && g.allSatisfy { $0.count == 3 })
check("a merged cell's text sits top-left, the slots it covers stay empty",
      g[0] == ["Item", "", "Cost"] && g[1][0] == "Labour" && g[2][0] == "")
let md = F.markdownTable(cells)
check("markdown: header, separator, one line per row", md.split(separator: "\n").count == 4
      && md.hasPrefix("| Item |  | Cost |\n| --- | --- | --- |"))
check("pipes escaped, line breaks flattened", md.contains("Night\\|late") && md.contains("| 1 50 |"))
check("no cells, no table", F.grid([]).isEmpty && F.markdownTable([]) == "")

print("▶️  page text")
let ok = F.pageText(.init(page: 2, pageCount: 3, kind: "scanned", error: nil, title: "Invoice",
                          paragraphs: ["Invoice", "Due 1 Dec"], lists: [["• a", "• b"]], tables: [cells], textLayer: nil))
check("header names page, count and kind", ok.hasPrefix("=== Page 2/3 (scanned) ==="))
check("title once, paragraphs, lists, then tables with their size",
      ok.contains("# Invoice") && ok.components(separatedBy: "Invoice").count == 2 && ok.contains("Due 1 Dec")
      && ok.contains("• a\n• b") && ok.contains("[Table 1: 3 rows x 3 columns]"))
let failed = F.pageText(.init(page: 1, pageCount: 1, kind: "digital", error: "boom", title: nil,
                              paragraphs: [], lists: [], tables: [], textLayer: "exact text"))
check("a failed page says so and still gives its text layer", failed.contains("[page failed: boom]") && failed.contains("exact text"))
let empty = F.pageText(.init(page: 1, pageCount: 1, kind: "image", error: nil, title: nil, paragraphs: [], lists: [], tables: [], textLayer: nil))
check("an empty page says nothing was recognized", empty.contains("[no text recognized]"))

exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vdoc-\(getpid())")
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
print("▶️  CLI wiring (source guards)")
check("document is gated on iOS 26 with a clear error that points at ocr",
      bridge.contains("if #available(iOS 26.0, macOS 26.0, *) { return true }")
      && vision.contains("if (!VisionDocumentBridge.isAvailable) {")
      && vision.contains("apple-vision document needs iOS 26 or later (this device runs %@). ")
      && vision.contains("NOFF_ERR_NOT_AVAILABLE, msg), compact, quiet);\n        return NOFF_EXIT_NOT_AVAILABLE;"))
check("every document option is in the known-options list",
      ["--format=", "--list-languages", "--max-edge=", "--max-pages=", "--output=", "--pages="].allSatisfy { vision.contains("@\"\($0)\"") })
check("one run at a time", vision.contains("return noff_run_serialized(document_lock(), 5, TOOL_NAME, action,"))
check("the original is never the output", vision.contains("--output is the input file; the original is never overwritten."))
check("the bridge only reads the source: no write call on the input path",
      !bridge.contains("write(to: url") && !bridge.contains("FileManager.default.removeItem") && !bridge.contains("doc.write("))
check("pages render one at a time as bounded grayscale bitmaps",
      bridge.contains("let image = try autoreleasepool { try render(source, page: page) }")
      && bridge.contains("space: CGColorSpaceCreateDeviceGray()")
      && bridge.contains("kCGImageSourceThumbnailMaxPixelSize: maxEdge"))
check("every page failed is an error only when no page gave a PDF text layer",
      bridge.contains("if processed > 0, failed.count == processed, !anyTextLayer {"))
check("an opaque recognizer failure is retried once on the CPU",
      bridge.contains("} catch where !usingCPU {") && bridge.contains("guard let cpuRequest = Self.cpuOnly(request) else { throw error }"))
check("a failed page is recorded and the run goes on", bridge.contains("dict[\"status\"] = \"error\"") && bridge.contains("failed.append(page)"))
check("help lists the command and its options",
      vision.contains("\"  document   Structured extraction from an image or a PDF (iOS 26+)")
      && vision.contains("\"DOCUMENT OPTIONS:\\n\""))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ FAILED")
exit(failures == 0 ? 0 : 1)
