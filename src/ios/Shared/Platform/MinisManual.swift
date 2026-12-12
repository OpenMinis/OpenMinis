import Foundation

private let logger = AppLogger(category: "MinisManual")

/// [DOC-261103-01] The built-in Minis manual, seen by the shell and the file
/// tools as read-only `/var/minis/docs`.
///
/// Source: `src/shared/manual/` (shared with Android and Windows), cut to
/// this platform by `scripts/manual/gen_manual.py --platform ios` and bundled
/// through the generated `MinisManualPayload` - Swift string literals, so the
/// app carries it without a project-file change. `ManualContentTests` fails
/// when the payload is stale.
///
/// [DOC-261104-01] MinisMac compiles this file too: on macOS `bundled` is the
/// `--platform macos` manual (no pages for the apple-* commands the Mac does
/// not have), carried in the same payload as a list of differences.
///
/// The host copy lives in `Library/MinisManual/docs`: not under the App Group
/// `MinisFileProvider/` root (the Files extension would list it), not in any
/// in-app backup category (those export named roots only), not in iCloud sync
/// (SessionFile covers per-chat buckets only), and excluded from the system
/// backup. `ISHExecutionCoordinator.performMount` calls `syncIfNeeded()` and
/// then binds the directory read-only, so the shell gets EROFS on writes;
/// `writeRefusal(path:)` gives file_write / file_edit a clear error.
enum MinisManual {
    static let linuxDir = "/var/minis/docs"
    private static let syncLock = NSLock()

    static var hostDir: URL {
        AppDirectories.library.appendingPathComponent("MinisManual/docs", isDirectory: true)
    }

    /// What `VERSION` holds once synced: the manual's content hash plus the
    /// app version and build, so a new build always re-copies.
    static var stamp: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(bundled.version) app \(version) (\(build))"
    }

    /// This platform's manual: the iOS pages, or on macOS the iOS pages less
    /// `macRemoved` with `macFiles` in place.
    static var bundled: (version: String, files: [(String, String)]) {
        #if os(macOS)
        let removed = Set(MinisManualPayload.macRemoved)
        let replaced = Set(MinisManualPayload.macFiles.map { $0.0 })
        let kept = MinisManualPayload.files.filter { !removed.contains($0.0) && !replaced.contains($0.0) }
        return (MinisManualPayload.macVersion, kept + MinisManualPayload.macFiles)
        #else
        return (MinisManualPayload.version, MinisManualPayload.files)
        #endif
    }

    /// Copy the bundled manual to `hostDir` when the installed `VERSION`
    /// differs (or the copy is incomplete). The old directory is replaced as a
    /// whole, so a page removed from the manual does not linger. Returns true
    /// when it wrote a new copy. Cheap when up to date (one small read).
    @discardableResult
    static func syncIfNeeded() -> Bool {
        // performMount (coordinator actor) and file_read (main actor) can both
        // get here on the first launch of a new build.
        syncLock.lock()
        defer { syncLock.unlock() }
        let fm = FileManager.default
        let dir = hostDir
        let wanted = stamp
        if let installed = try? String(contentsOf: dir.appendingPathComponent("VERSION"), encoding: .utf8),
           installed.trimmingCharacters(in: .whitespacesAndNewlines) == wanted,
           fm.fileExists(atPath: dir.appendingPathComponent("README.md").path) {
            return false
        }
        let parent = dir.deletingLastPathComponent()
        let staging = parent.appendingPathComponent("docs.staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            excludeFromBackup(parent)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let files = bundled.files
            for (path, body) in files {
                let url = staging.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let text = path == "VERSION" ? wanted + "\n" : body
                try Data(text.utf8).write(to: url, options: .atomic)
            }
            setReadOnly(staging, readOnly: true)
            if fm.fileExists(atPath: dir.path) {
                setReadOnly(dir, readOnly: false)
                try fm.removeItem(at: dir)
            }
            try fm.moveItem(at: staging, to: dir)
            logger.info("[Manual] synced \(files.count) files to \(dir.path) version=\(wanted)")
            return true
        } catch {
            logger.error("[Manual] sync failed: \(error.localizedDescription)")
            setReadOnly(staging, readOnly: false)
            try? fm.removeItem(at: staging)
            return false
        }
    }

    /// The file-tool refusal for a write under `/var/minis/docs`, or nil.
    /// Same wording as Android's MinisManual.
    static func writeRefusal(path: String) -> String? {
        let p = (path as NSString).standardizingPath
        guard p == linuxDir || p.hasPrefix(linuxDir + "/") else { return nil }
        return "Error: \(path) is inside the read-only Minis manual (\(linuxDir)) and cannot be modified. "
            + "Write your own files to /var/minis/workspace/ or /var/minis/shared/ instead."
    }

    private static func excludeFromBackup(_ url: URL) {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    /// Files 0444 / directories 0555, or back to 0644 / 0755 so the copy can
    /// be replaced. Directories are made writable before their children so the
    /// walk can continue; read-only is applied children first.
    private static func setReadOnly(_ root: URL, readOnly: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        var items: [(URL, Bool)] = [(root, true)]
        if let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in walker {
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                items.append((url, isDir))
            }
        }
        if readOnly { items.reverse() }
        for (url, isDir) in items {
            let mode: Int = readOnly ? (isDir ? 0o555 : 0o444) : (isDir ? 0o755 : 0o644)
            try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
    }
}
