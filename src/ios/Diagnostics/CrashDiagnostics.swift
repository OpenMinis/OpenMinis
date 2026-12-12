import Foundation

// MARK: - Sources [T-crash-diag-export]

/// The crash diagnostics on this device - earlier runs' breadcrumbs, the
/// minimal signal contexts, MetricKit JSON - as a list for Settings > Logs and
/// the debug RPC, and as the export bundle. Everything a caller reads through
/// here is already sanitised (LogRedaction).
enum CrashDiagnostics {
    struct Item: Identifiable, Hashable {
        enum Kind: String { case breadcrumbs, currentRun = "current", context, metricKit = "metrickit", systemReport = "ips", hang }
        let id: String          // "<kind>:<file name>"
        let kind: Kind
        let url: URL
        let title: String
        let size: Int64
        let modified: Date?
    }

    static var contextArchiveDir: URL {
        URL(fileURLWithPath: CrashBreadcrumbs.directory()).appendingPathComponent("contexts", isDirectory: true)
    }

    private static var logsDir: URL {
        AppDirectories.library
            .appendingPathComponent("Logs", isDirectory: true)
    }

    /// [FEAT-261108-04] The system's own crash and hang reports of this app
    /// (`Minis-<date>.ips`, M-27). On the Mac they are in the user's
    /// ~/Library/Logs/DiagnosticReports (and its Retired folder); on iOS, and
    /// in the sandboxed Mac build, that folder is not readable from the app
    /// and the list stays empty, so the section is not shown there.
    static var systemReportDirs: [URL] {
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        return [base, base.appendingPathComponent("Retired", isDirectory: true)]
    }

    static let systemReportLimit = 20

    /// [FEAT-261108-05] Main-thread hang records (M-27), written by the Mac's
    /// MacHangWatchdog as `hang-<date>.txt`. iOS writes none.
    static var hangDirectory: URL {
        logsDir.appendingPathComponent("hangs", isDirectory: true)
    }

    static func items() -> [Item] {
        var out: [Item] = []
        let fm = FileManager.default
        func attrs(_ url: URL) -> (Int64, Date?) {
            let a = try? fm.attributesOfItem(atPath: url.path)
            return ((a?[.size] as? NSNumber)?.int64Value ?? 0, a?[.modificationDate] as? Date)
        }
        let current = URL(fileURLWithPath: CrashBreadcrumbs.directory()).appendingPathComponent("current.bin")
        if fm.fileExists(atPath: current.path) {
            let (s, m) = attrs(current)
            out.append(Item(id: "current:current.bin", kind: .currentRun, url: current,
                            title: AppLocalized("This run"), size: s, modified: m))
        }
        for path in CrashBreadcrumbs.previousRunFiles() {
            let url = URL(fileURLWithPath: path)
            let (s, m) = attrs(url)
            out.append(Item(id: "breadcrumbs:\(url.lastPathComponent)", kind: .breadcrumbs, url: url,
                            title: runTitle(url.lastPathComponent), size: s, modified: m))
        }
        for url in files(in: contextArchiveDir, prefix: "context-", suffix: ".txt") {
            let (s, m) = attrs(url)
            out.append(Item(id: "context:\(url.lastPathComponent)", kind: .context, url: url,
                            title: url.deletingPathExtension().lastPathComponent, size: s, modified: m))
        }
        for url in files(in: logsDir, prefix: "metrickit-", suffix: ".json") {
            let (s, m) = attrs(url)
            out.append(Item(id: "metrickit:\(url.lastPathComponent)", kind: .metricKit, url: url,
                            title: url.deletingPathExtension().lastPathComponent, size: s, modified: m))
        }
        for url in files(in: hangDirectory, prefix: "hang-", suffix: ".txt") {
            let (s, m) = attrs(url)
            out.append(Item(id: "hang:\(url.lastPathComponent)", kind: .hang, url: url,
                            title: url.deletingPathExtension().lastPathComponent, size: s, modified: m))
        }
        let processName = ProcessInfo.processInfo.processName
        let reports = systemReportDirs.flatMap { files(in: $0, prefix: processName, suffix: ".ips") }
            .map { url -> (URL, Int64, Date?) in let (s, m) = attrs(url); return (url, s, m) }
            .sorted { ($0.2 ?? .distantPast) > ($1.2 ?? .distantPast) }
            .prefix(systemReportLimit)
        for (url, s, m) in reports {
            out.append(Item(id: "ips:\(url.lastPathComponent)", kind: .systemReport, url: url,
                            title: url.deletingPathExtension().lastPathComponent, size: s, modified: m))
        }
        return out
    }

    /// Sanitised text of one item; nil when the id is unknown.
    static func read(id: String) -> String? {
        guard let item = items().first(where: { $0.id == id }) else { return nil }
        return LogRedaction.sanitizeForExport(rawText(item))
    }

    private static func rawText(_ item: Item) -> String {
        switch item.kind {
        case .breadcrumbs, .currentRun:
            return CrashBreadcrumbs.renderFile(atPath: item.url.path)
        case .context, .metricKit, .systemReport, .hang:
            return (try? String(contentsOf: item.url, encoding: .utf8)) ?? ""
        }
    }

    // BEGIN CrashSummaryLines (CrashDiagnosticsExportTests compiles this block)
    /// [INV-261110-02] G: the lines of a crash report worth a short summary:
    /// its first 40 lines (type, date, phase, build, device), the signal and
    /// thread lines, the outermost frames and the x20 node, and the
    /// breadcrumbs about the page, stack headroom and the PropertyList /
    /// transaction probes. At most 160 lines; the caller sanitises.
    static func crashSummaryLines(_ report: String) -> [String] {
        let lines = report.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out = Array(lines.prefix(40))
        let prefixes = ["Type:", "Date:", "Last Phase", "signal=", "[thread]", "[fpwalk]", "[x20node]", "[regs]", "[mem] far"]
        let crumbs = [" page.", " stack.low ", " plist.", " txn.", "[page]", "[sheet]"]
        for line in lines.dropFirst(40) where out.count < 160 {
            if prefixes.contains(where: { line.hasPrefix($0) }) || crumbs.contains(where: { line.contains($0) }) {
                out.append(line)
            }
        }
        return out
    }
    // END CrashSummaryLines

    /// [INV-261110-02] G: a short text file about the newest crash report, for
    /// the share sheet (the user decides where it goes): app / system header,
    /// the report's summary lines and this run's PropertyList probe readings,
    /// sanitised like the export. nil when there is no crash report.
    static func latestCrashSummary() -> URL? {
        guard let newest = LoggingManager.shared.logFiles().filter({ $0.type == "crash" }).max(by: { $0.date < $1.date }),
              let report = try? String(contentsOf: newest.url, encoding: .utf8) else { return nil }
        let info = Bundle.main.infoDictionary
        var text = "Minis crash summary\nApp \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
            + "\nSystem \(DeviceInfo.systemName) \(DeviceInfo.systemVersion)\nReport \(newest.name)\n\n"
        text += crashSummaryLines(report).joined(separator: "\n")
        #if os(iOS)
        let probe = PlistSite.allCases.compactMap { site in PlistProbe.maxima[site].map { "\(site.rawValue): env \($0.env) [\($0.envTop.joined(separator: ","))] txn \($0.txn) [\($0.txnTop.joined(separator: ","))]" } }
        if !probe.isEmpty { text += "\n\nPropertyList probe (this run)\n" + probe.joined(separator: "\n") }
        #endif
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Minis-crash-summary-\(newest.url.deletingPathExtension().lastPathComponent).txt")
        do {
            try LogRedaction.sanitizeForExport(text).write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// Builds the zip: breadcrumbs (the current run's include its page/sheet
    /// slots), the resource samples pulled out of every run, the minimal
    /// contexts, MetricKit JSON and the last ~2 MB of the newest log.
    static func exportZip() throws -> URL {
        let stamp: String = {
            let df = DateFormatter(); df.dateFormat = "yyyyMMdd-HHmmss"; return df.string(from: Date())
        }()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CrashDiagnostics", isDirectory: true)
        try? FileManager.default.removeItem(at: base)
        let folder = base.appendingPathComponent("Minis-crash-diagnostics-\(stamp)", isDirectory: true)
        let all = items()
        var sources: [CrashDiagnosticsExport.Source] = all.map { item in
            let path: String
            switch item.kind {
            case .currentRun: path = "breadcrumbs/current-run.txt"
            case .breadcrumbs: path = "breadcrumbs/\(item.url.deletingPathExtension().lastPathComponent).txt"
            case .context: path = "contexts/\(item.url.lastPathComponent)"
            case .metricKit: path = "metrickit/\(item.url.lastPathComponent)"
            case .systemReport: path = "system-reports/\(item.url.lastPathComponent)"
            case .hang: path = "hangs/\(item.url.lastPathComponent)"
            }
            let kind: CrashDiagnosticsExport.Kind = item.kind == .context ? .context
                : (item.kind == .metricKit || item.kind == .systemReport || item.kind == .hang ? .metricKit : .breadcrumbs)
            return .init(kind: kind, path: path) { rawText(item) }
        }
        sources.append(.init(kind: .breadcrumbs, path: "resources.txt") {
            all.filter { $0.kind == .breadcrumbs || $0.kind == .currentRun }.map { item -> String in
                let lines = rawText(item).split(separator: "\n").filter { $0.contains(" res ") || $0.hasPrefix("[res]") }
                return "== \(item.title)\n" + lines.joined(separator: "\n")
            }.joined(separator: "\n\n")
        })
        // [FEAT-261027-15] The always-on iSH probe log (numbers only).
        for url in [ISHDiagLog.logURL.appendingPathExtension("1"), ISHDiagLog.logURL]
        where FileManager.default.fileExists(atPath: url.path) {
            sources.append(.init(kind: .log, path: "logs/\(url.lastPathComponent)") { CrashDiagnosticsExport.tail(of: url) })
        }
        // [FEAT-261107-06] Its tails saved after abnormal exits (never rotated).
        for url in files(in: ISHDiagLog.logURL.deletingLastPathComponent(), prefix: ISHDiagFormat.crashTailPrefix, suffix: ".log") {
            sources.append(.init(kind: .log, path: "logs/\(url.lastPathComponent)") { CrashDiagnosticsExport.tail(of: url) })
        }
        if let log = LoggingManager.shared.logFiles().filter({ $0.type == "running" }).max(by: { $0.date < $1.date }) {
            sources.append(.init(kind: .log, path: "logs/\(log.name)") { CrashDiagnosticsExport.tail(of: log.url) })
        }
        let info = Bundle.main.infoDictionary
        let header = "Minis crash diagnostics\nApp \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
            + "\nSystem \(DeviceInfo.systemName) \(DeviceInfo.systemVersion)\nExported \(stamp)"
        try CrashDiagnosticsExport.writeBundle(sources, into: folder, header: header)
        let zip = base.appendingPathComponent("\(folder.lastPathComponent).zip")
        try CrashDiagnosticsExport.zip(folder: folder, to: zip)
        return zip
    }

    private static func files(in dir: URL, prefix: String, suffix: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }.sorted(by: >)
            .map { dir.appendingPathComponent($0) }
    }

    private static func runTitle(_ name: String) -> String {
        // crumbs-<launch ms>.bin
        let digits = name.dropFirst("crumbs-".count).prefix { $0.isNumber }
        guard let ms = Double(digits) else { return name }
        let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .medium
        return df.string(from: Date(timeIntervalSince1970: ms / 1000))
    }
}
