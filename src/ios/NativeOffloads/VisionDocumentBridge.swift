//
//  VisionDocumentBridge.swift
//  MinisApp
//
//  [FEAT-261110-01] Swift side of `apple-vision document` (OpenMinis#553,
//  narrowed scope P0-b of INV-261110-01): structured extraction from an image
//  or a PDF with Vision's RecognizeDocumentsRequest (iOS / macOS 26+).
//  RecognizeDocumentsRequest is a Swift-only async API, so VisionOffload.m
//  calls this class the same way WeatherOffload.m calls WeatherOffloadBridge.
//
//  What it does, page by page:
//    - PDF: reads the page's text layer (PDFKit) when there is one, renders the
//      page into an 8-bit grayscale bitmap whose long edge is at most
//      `maxEdge` px, and runs the request on it. Mixed PDFs (some pages
//      scanned, some digital) work the same: every page is recognized, and a
//      page that also has a text layer carries it as `text_layer`.
//    - Image (including multi-frame TIFF): every frame is one page, decoded
//      through ImageIO as a bounded thumbnail with its EXIF orientation
//      applied, so a 48 MP photo never decodes at full size.
//  One page is in memory at a time; each page's bitmap is released before the
//  next one is rendered. A page that fails is reported with its error and the
//  run goes on. The source file is only read, never written.
//
//  Coordinates: `bbox` is [x, y, width, height] normalized to the page image,
//  origin bottom-left - the same convention as `apple-vision ocr`.
//

import CoreGraphics
import CoreML
import Foundation
import ImageIO
import PDFKit
import Vision

private let logger = AppLogger(category: "VisionDocument")

// BEGIN VisionDocumentFormat
/// Pure helpers (no Vision, no PDFKit): page selection and text rendering.
/// Compiled on their own by MinisTests/Standalone/VisionDocumentFormatTests.swift.
enum VisionDocumentFormat {
    enum PageSpecError: Error, Equatable {
        case invalid(String)
    }

    /// Parses `--pages`: "all", "3", "1-3", "2,5,7-9", "4-" (to the end).
    /// Pages are 1-based; the result is sorted, without duplicates, and only
    /// holds pages that exist. A page past the end is an error, so a typo is
    /// not silently read as "nothing".
    static func parsePages(_ spec: String?, pageCount: Int) -> Result<[Int], PageSpecError> {
        guard pageCount > 0 else { return .success([]) }
        let raw = (spec ?? "all").trimmingCharacters(in: .whitespaces).lowercased()
        if raw.isEmpty || raw == "all" { return .success(Array(1...pageCount)) }
        var pages = Set<Int>()
        for part in raw.split(separator: ",", omittingEmptySubsequences: false) {
            let item = part.trimmingCharacters(in: .whitespaces)
            let bounds = item.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let lo: Int?
            let hi: Int?
            if bounds.count == 1 {
                lo = Int(bounds[0]); hi = lo
            } else {
                lo = Int(bounds[0]); hi = bounds[1].isEmpty ? pageCount : Int(bounds[1])
            }
            guard let a = lo, let b = hi, a >= 1, b >= a else {
                return .failure(.invalid("Invalid --pages item '\(item)'. Use e.g. 1-3,5 or 4- (pages start at 1)."))
            }
            guard b <= pageCount else {
                return .failure(.invalid("--pages asks for page \(b), but the document has \(pageCount) page\(pageCount == 1 ? "" : "s")."))
            }
            for p in a...b { pages.insert(p) }
        }
        return .success(pages.sorted())
    }

    /// Compact range text for a page list: [1,2,3,7,9,10] -> "1-3,7,9-10".
    static func rangeText(_ pages: [Int]) -> String {
        var parts: [String] = []
        var i = 0
        while i < pages.count {
            var j = i
            while j + 1 < pages.count, pages[j + 1] == pages[j] + 1 { j += 1 }
            parts.append(i == j ? "\(pages[i])" : "\(pages[i])-\(pages[j])")
            i = j + 1
        }
        return parts.joined(separator: ",")
    }

    /// A table cell as the formatter needs it (0-based rows / columns).
    struct Cell: Equatable {
        var row: Int
        var col: Int
        var rowSpan: Int
        var colSpan: Int
        var text: String
    }

    /// Lays cells out on a grid. A merged cell's text sits in its top-left
    /// slot; the other slots it covers stay empty (JSON keeps the spans).
    static func grid(_ cells: [Cell]) -> [[String]] {
        let rows = cells.map { $0.row + max(1, $0.rowSpan) }.max() ?? 0
        let cols = cells.map { $0.col + max(1, $0.colSpan) }.max() ?? 0
        guard rows > 0, cols > 0 else { return [] }
        var g = Array(repeating: Array(repeating: "", count: cols), count: rows)
        for c in cells where c.row >= 0 && c.col >= 0 {
            g[c.row][c.col] = c.text
        }
        return g
    }

    /// One table as Markdown, the first row as the header. Pipes and line
    /// breaks inside a cell are escaped so the table stays one row per line.
    static func markdownTable(_ cells: [Cell]) -> String {
        let g = grid(cells)
        guard let header = g.first else { return "" }
        func line(_ row: [String]) -> String {
            "| " + row.map { cellText($0) }.joined(separator: " | ") + " |"
        }
        var out = [line(header), "|" + String(repeating: " --- |", count: header.count)]
        out += g.dropFirst().map(line)
        return out.joined(separator: "\n")
    }

    static func cellText(_ s: String) -> String {
        s.replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// What `--format text` prints for one page.
    struct PageText {
        var page: Int
        var pageCount: Int
        var kind: String
        var error: String?
        var title: String?
        var paragraphs: [String]
        var lists: [[String]]
        var tables: [[Cell]]
        var textLayer: String?
    }

    static func pageText(_ p: PageText) -> String {
        var out = ["=== Page \(p.page)/\(p.pageCount) (\(p.kind)) ==="]
        if let err = p.error {
            out.append("[page failed: \(err)]")
            if let layer = p.textLayer, !layer.isEmpty { out += ["[text layer]", layer] }
            return out.joined(separator: "\n")
        }
        if let t = p.title, !t.isEmpty { out.append("# " + t) }
        let paragraphs = p.paragraphs.filter { !$0.isEmpty && $0 != p.title }
        out += paragraphs
        for list in p.lists where !list.isEmpty {
            out.append(list.joined(separator: "\n"))
        }
        for (i, table) in p.tables.enumerated() {
            let g = grid(table)
            out.append("[Table \(i + 1): \(g.count) rows x \(g.first?.count ?? 0) columns]")
            out.append(markdownTable(table))
        }
        if p.title == nil, paragraphs.isEmpty, p.lists.isEmpty, p.tables.isEmpty {
            out.append("[no text recognized]")
        }
        return out.joined(separator: "\n\n")
    }
}
// END VisionDocumentFormat

/// Lets the ObjC handler stop a run it gave up waiting for.
@objc public final class VisionDocumentJob: NSObject {
    fileprivate var task: Task<Void, Never>?
    @objc public func cancel() { task?.cancel() }
}

@objc public final class VisionDocumentBridge: NSObject {

    /// RecognizeDocumentsRequest exists on this OS.
    @objc public static var isAvailable: Bool {
        if #available(iOS 26.0, macOS 26.0, *) { return true }
        return false
    }

    @objc public static var osVersionText: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion)"
    }

    /// Languages the recognizer supports on this device: [{id, name}].
    @objc public static func supportedLanguages() -> [NSDictionary] {
        guard #available(iOS 26.0, macOS 26.0, *) else { return [] }
        let names = Locale(identifier: "en")
        return RecognizeDocumentsRequest().supportedRecognitionLanguages.map { lang in
            let id = lang.minimalIdentifier
            return ["id": id, "name": names.localizedString(forIdentifier: id) ?? id] as NSDictionary
        }
    }

    /// Runs the extraction. `completion` gets the data dictionary, or nil, a
    /// message and an error code when nothing could be processed at all:
    /// "invalid_args" (file missing or unreadable, not a PDF / image, locked
    /// PDF, bad --pages) or "internal_error" (every page failed). Called once,
    /// on a background queue.
    @objc public static func extract(path: String, pages: String?, languages: String?,
                                     maxPages: Int, maxEdge: Int,
                                     completion: @escaping (NSDictionary?, String?, String?) -> Void) -> VisionDocumentJob {
        let job = VisionDocumentJob()
        guard #available(iOS 26.0, macOS 26.0, *) else {
            completion(nil, "apple-vision document needs iOS 26 or later.", "not_available")
            return job
        }
        job.task = Task.detached(priority: .userInitiated) {
            let r = await Runner(path: path, pageSpec: pages, languages: languages,
                                 maxPages: max(1, maxPages), maxEdge: min(max(maxEdge, 512), 4096)).run()
            completion(r.data, r.error, r.code)
        }
        return job
    }
}

// MARK: - Runner

@available(iOS 26.0, macOS 26.0, *)
private struct Runner {
    let path: String
    let pageSpec: String?
    let languages: String?
    let maxPages: Int
    let maxEdge: Int

    /// The page source: a PDF, or an image file whose frames are the pages.
    enum Source {
        case pdf(PDFDocument)
        case image(CGImageSource)

        var pageCount: Int {
            switch self {
            case .pdf(let d): return d.pageCount
            case .image(let s): return CGImageSourceGetCount(s)
            }
        }
        var typeName: String {
            switch self {
            case .pdf: return "pdf"
            case .image: return "image"
            }
        }
    }

    struct PageError: Error { let message: String }

    typealias Outcome = (data: NSDictionary?, error: String?, code: String?)

    static func invalid(_ message: String) -> Outcome { (nil, message, "invalid_args") }

    func run() async -> Outcome {
        let url = URL(fileURLWithPath: path)
        // The guest never sees host paths: name the file only.
        let name = url.lastPathComponent
        guard FileManager.default.isReadableFile(atPath: path) else {
            return Self.invalid("File not found or not readable: \(name)")
        }
        guard let source = openSource(url) else {
            return Self.invalid("Not a PDF or an image Vision can read: \(name)")
        }
        if case .pdf(let doc) = source, doc.isLocked {
            return Self.invalid("The PDF is password-protected; unlock it first (this tool never asks for or removes a password).")
        }
        let total = source.pageCount
        guard total > 0 else { return Self.invalid("The file has no pages: \(name)") }

        let selected: [Int]
        switch VisionDocumentFormat.parsePages(pageSpec, pageCount: total) {
        case .success(let p): selected = p
        case .failure(.invalid(let msg)): return Self.invalid(msg)
        }
        let toRun = Array(selected.prefix(maxPages))
        let skipped = Array(selected.dropFirst(maxPages))

        var request = RecognizeDocumentsRequest()
        var usingCPU = false
        var warnings: [String] = []
        if let langs = languages?.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).filter({ !$0.isEmpty }),
           !langs.isEmpty {
            let supported = request.supportedRecognitionLanguages
            var chosen: [Locale.Language] = []
            for id in langs {
                let lang = Locale.Language(identifier: id)
                if let match = supported.first(where: { $0.isEquivalent(to: lang) || $0.minimalIdentifier == lang.minimalIdentifier }) {
                    chosen.append(match)
                } else {
                    warnings.append("Language '\(id)' is not supported by the document recognizer on this device; ignored. Run `apple-vision document --list-languages` for the list.")
                }
            }
            if !chosen.isEmpty {
                request.textRecognitionOptions.recognitionLanguages = chosen
                request.textRecognitionOptions.automaticallyDetectLanguage = false
            }
        }
        if !skipped.isEmpty {
            warnings.append("Only the first \(maxPages) selected pages were processed; skipped pages: \(VisionDocumentFormat.rangeText(skipped)). Use --pages (and --max-pages) to read them.")
        }

        let start = Date()
        logger.info("[VisionDocument] start type=\(source.typeName) pages=\(total) run=\(toRun.count) skipped=\(skipped.count) maxEdge=\(maxEdge) footprintMB=\(Self.footprintMB())")
        var pageDicts: [NSDictionary] = []
        var texts: [String] = []
        var failed: [Int] = []
        var tableCount = 0
        var peakMB = Self.footprintMB()

        for page in toRun {
            if Task.isCancelled {
                warnings.append("Cancelled before page \(page).")
                break
            }
            let t0 = Date()
            var dict: [String: Any] = ["page": page]
            var text = VisionDocumentFormat.PageText(page: page, pageCount: total, kind: "image", error: nil, title: nil,
                                                    paragraphs: [], lists: [], tables: [], textLayer: nil)
            var textLayer: String?
            if case .pdf(let doc) = source {
                textLayer = autoreleasepool {
                    let layer = (doc.page(at: page - 1)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return layer.isEmpty ? nil : layer
                }
            }
            let kind: String
            switch source {
            case .pdf: kind = textLayer == nil ? "scanned" : "digital"
            case .image: kind = "image"
            }
            dict["kind"] = kind
            text.kind = kind
            if let layer = textLayer {
                dict["text_layer"] = layer
                text.textLayer = layer
            }
            do {
                // The bitmap lives only inside this scope.
                let image = try autoreleasepool { try render(source, page: page) }
                dict["image_size"] = ["width": image.width, "height": image.height]
                if case .pdf(let doc) = source, let p = doc.page(at: page - 1) {
                    let b = p.bounds(for: .cropBox)
                    let turned = abs(p.rotation) % 180 == 90
                    dict["page_size_pt"] = ["width": turned ? b.height : b.width, "height": turned ? b.width : b.height]
                }
                peakMB = max(peakMB, Self.footprintMB())
                let observations: [DocumentObservation]
                do {
                    observations = try await request.perform(on: image)
                } catch where !usingCPU {
                    // Some devices (seen on a virtual iPhone without a Neural
                    // Engine) fail the default compute path with an opaque
                    // error; retry once on the CPU and keep using it.
                    guard let cpuRequest = Self.cpuOnly(request) else { throw error }
                    logger.info("[VisionDocument] page \(page) failed on the default compute device (\(error)); retrying on the CPU")
                    request = cpuRequest
                    usingCPU = true
                    observations = try await request.perform(on: image)
                }
                peakMB = max(peakMB, Self.footprintMB())
                let doc = observations.first?.document
                let mapped = doc.map { Self.map($0) } ?? Self.emptyContainer
                dict.merge(mapped.dict) { _, new in new }
                dict["status"] = "ok"
                text.title = mapped.title
                text.paragraphs = mapped.paragraphs
                text.lists = mapped.lists
                text.tables = mapped.tables
                tableCount += mapped.tables.count
            } catch {
                let msg = (error as? PageError)?.message ?? error.localizedDescription
                dict["status"] = "error"
                dict["error"] = msg
                text.error = msg
                failed.append(page)
                logger.error("[VisionDocument] page \(page) failed: \(msg)")
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            dict["elapsed_ms"] = ms
            logger.info("[VisionDocument] page \(page)/\(total) kind=\(kind) status=\(dict["status"] ?? "?") ms=\(ms) footprintMB=\(Self.footprintMB())")
            pageDicts.append(dict as NSDictionary)
            texts.append(VisionDocumentFormat.pageText(text))
        }

        let processed = pageDicts.count
        // Every page failed: an error, unless some page still gave its PDF
        // text layer - that text is worth returning.
        let anyTextLayer = pageDicts.contains { $0["text_layer"] != nil }
        if processed > 0, failed.count == processed, !anyTextLayer {
            let first = (pageDicts.first?["error"] as? String) ?? "unknown error"
            return (nil, "Every processed page failed (\(processed)); first error: \(first). "
                + "Vision's document recognizer could not run on this file or device; `apple-vision ocr --level fast` may still read plain text from an image.",
                "internal_error")
        }
        if !failed.isEmpty {
            warnings.append(failed.count == processed
                ? "Recognition failed on every page; only the PDF text layer (text_layer) is available."
                : "Pages \(VisionDocumentFormat.rangeText(failed)) failed; see each page's error. The other pages are complete.")
        }
        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        logger.info("[VisionDocument] done processed=\(processed) failed=\(failed.count) tables=\(tableCount) ms=\(elapsed) peakFootprintMB=\(peakMB)")

        let data: [String: Any] = [
            "source": ["name": url.lastPathComponent, "type": source.typeName, "page_count": total],
            "summary": [
                "pages_selected": selected.count,
                "pages_processed": processed,
                "pages_failed": failed.count,
                "pages_skipped": skipped.count,
                "skipped_pages": VisionDocumentFormat.rangeText(skipped),
                "tables": tableCount,
                "elapsed_ms": elapsed,
            ],
            "pages": pageDicts,
            "text": texts.joined(separator: "\n\n"),
            "warnings": warnings,
            "compute": usingCPU ? "cpu" : "default",
            "coordinates": "bbox = [x, y, width, height] normalized to the page image, origin bottom-left",
        ]
        return (data as NSDictionary, nil, nil)
    }

    /// The same request with every compute stage on the CPU, or nil when the
    /// request offers no CPU device.
    static func cpuOnly(_ request: RecognizeDocumentsRequest) -> RecognizeDocumentsRequest? {
        var r = request
        var changed = false
        for (stage, devices) in request.supportedComputeStageDevices {
            guard let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) else { continue }
            r.setComputeDevice(cpu, for: stage)
            changed = true
        }
        return changed ? r : nil
    }

    // MARK: Source and rendering

    private func openSource(_ url: URL) -> Source? {
        if Self.looksLikePDF(url), let doc = PDFDocument(url: url) { return .pdf(doc) }
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           CGImageSourceGetCount(src) > 0, CGImageSourceGetType(src) != nil {
            return .image(src)
        }
        return nil
    }

    /// "%PDF" within the first 1 KB (the spec allows leading junk).
    static func looksLikePDF(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 1024)) ?? Data()
        return head.range(of: Data("%PDF".utf8)) != nil
    }

    private func render(_ source: Source, page: Int) throws -> CGImage {
        switch source {
        case .image(let src):
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let img = CGImageSourceCreateThumbnailAtIndex(src, page - 1, opts as CFDictionary) else {
                throw PageError(message: "Could not decode image frame \(page).")
            }
            return img
        case .pdf(let doc):
            guard let p = doc.page(at: page - 1), let ref = p.pageRef else {
                throw PageError(message: "Could not open PDF page \(page).")
            }
            let box = ref.getBoxRect(.cropBox)
            let rotation = ((Int(ref.rotationAngle) % 360) + 360) % 360
            let turned = rotation % 180 == 90
            let w0 = turned ? box.height : box.width
            let h0 = turned ? box.width : box.height
            guard w0 > 0, h0 > 0 else { throw PageError(message: "PDF page \(page) has an empty page box.") }
            // Long edge = maxEdge, but never more than 300 dpi (no gain past it).
            let scale = min(CGFloat(maxEdge) / max(w0, h0), 300.0 / 72.0)
            let w = max(1, Int((w0 * scale).rounded()))
            let h = max(1, Int((h0 * scale).rounded()))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw PageError(message: "Out of memory rendering PDF page \(page) at \(w)x\(h).")
            }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.interpolationQuality = .high
            ctx.scaleBy(x: CGFloat(w) / w0, y: CGFloat(h) / h0)
            // /Rotate is clockwise; map the crop box onto the upright page.
            switch rotation {
            case 90:
                ctx.translateBy(x: 0, y: h0); ctx.rotate(by: -.pi / 2)
            case 180:
                ctx.translateBy(x: w0, y: h0); ctx.rotate(by: .pi)
            case 270:
                ctx.translateBy(x: w0, y: 0); ctx.rotate(by: .pi / 2)
            default:
                break
            }
            ctx.translateBy(x: -box.origin.x, y: -box.origin.y)
            ctx.clip(to: box)
            ctx.drawPDFPage(ref)
            guard let img = ctx.makeImage() else { throw PageError(message: "Could not render PDF page \(page).") }
            return img
        }
    }

    // MARK: Mapping

    struct Mapped {
        var dict: [String: Any]
        var title: String?
        var paragraphs: [String]
        var lists: [[String]]
        var tables: [[VisionDocumentFormat.Cell]]
    }

    static let emptyContainer = Mapped(dict: ["title": NSNull(), "paragraphs": [], "lists": [], "tables": [], "barcodes": []],
                                       title: nil, paragraphs: [], lists: [], tables: [])

    static func bbox(_ region: NormalizedRegion) -> [Double] {
        let r = region.normalizedPath.boundingBoxOfPath
        return [r.origin.x, r.origin.y, r.size.width, r.size.height].map { (Double($0) * 10000).rounded() / 10000 }
    }

    static func map(_ c: DocumentObservation.Container) -> Mapped {
        let title = c.title?.transcript
        // Vision also lists every table cell and list item as a paragraph;
        // keep only the paragraphs outside tables and lists, so the text is
        // not given twice.
        let blocks = c.tables.map { $0.boundingRegion.normalizedPath.boundingBoxOfPath }
            + c.lists.map { $0.boundingRegion.normalizedPath.boundingBoxOfPath }
        let freeParagraphs = c.paragraphs.filter { para in
            let r = para.boundingRegion.normalizedPath.boundingBoxOfPath
            let mid = CGPoint(x: r.midX, y: r.midY)
            return !blocks.contains { $0.insetBy(dx: -0.002, dy: -0.002).contains(mid) }
        }
        let paragraphs = freeParagraphs.map { ["text": $0.transcript, "bbox": bbox($0.boundingRegion)] as [String: Any] }
        var listTexts: [[String]] = []
        let lists: [[String: Any]] = c.lists.map { list in
            var lines: [String] = []
            let items: [[String: Any]] = list.items.map { item in
                let marker = item.markerString
                let body = item.itemString
                lines.append(marker.isEmpty ? body : "\(marker) \(body)")
                return ["marker": marker, "text": body, "bbox": bbox(item.content.boundingRegion)]
            }
            listTexts.append(lines)
            return ["items": items, "bbox": bbox(list.boundingRegion)]
        }
        var tableCells: [[VisionDocumentFormat.Cell]] = []
        let tables: [[String: Any]] = c.tables.map { table in
            var cells: [VisionDocumentFormat.Cell] = []
            var cellDicts: [[String: Any]] = []
            var seen = Set<String>()
            for row in table.rows {
                for cell in row {
                    let r = cell.rowRange.lowerBound, col = cell.columnRange.lowerBound
                    // A merged cell may be listed under every row it spans.
                    guard seen.insert("\(r):\(col)").inserted else { continue }
                    let rs = cell.rowRange.count, cs = cell.columnRange.count
                    let txt = cell.content.text.transcript
                    cells.append(.init(row: r, col: col, rowSpan: rs, colSpan: cs, text: txt))
                    cellDicts.append(["row": r, "col": col, "row_span": rs, "col_span": cs,
                                      "text": txt, "bbox": bbox(cell.content.boundingRegion)])
                }
            }
            tableCells.append(cells)
            let grid = VisionDocumentFormat.grid(cells)
            return ["rows": grid.count, "columns": grid.first?.count ?? 0, "bbox": bbox(table.boundingRegion),
                    "cells": cellDicts, "grid": grid]
        }
        let barcodes: [[String: Any]] = c.barcodes.map { b in
            return ["payload": b.payloadString ?? NSNull(), "symbology": "\(b.symbology)",
                    "bbox": bbox(b.boundingRegion)]
        }
        let dict: [String: Any] = [
            "title": title ?? NSNull(),
            "transcript": c.text.transcript,
            "paragraphs": paragraphs,
            "lists": lists,
            "tables": tables,
            "barcodes": barcodes,
        ]
        return Mapped(dict: dict, title: title, paragraphs: freeParagraphs.map { $0.transcript },
                      lists: listTexts, tables: tableCells)
    }

    // MARK: Memory

    /// phys_footprint in MB (what jetsam counts), for the logs.
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}
