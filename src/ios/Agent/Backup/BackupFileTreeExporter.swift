import Foundation
import SQLite3

private let logger = AppLogger(category: "Backup")

/// Walks a directory tree into the package: content into the blob store,
/// structure into `files.index.jsonl`.
///
/// Shared by every category that carries files — Chats' `<sid>/` directories,
/// Shared Files, and Skills' attached files — so the §3.4 size cap and the
/// dedup behaviour are identical everywhere by construction rather than by
/// three exporters agreeing to behave the same way.
struct BackupFileTreeExporter {
    let blobStore: BackupBlobStore
    let fileIndex: BackupFileIndexWriter

    /// Snapshot cut-off (review S7 / snapshot task). Files modified after this
    /// instant are not part of this backup's view of the data.
    ///
    /// **Deliberately excludes only, never includes.** The task flagged that
    /// mtime is not always trustworthy, and it is right: a file restored from
    /// another backup, synced down by a FileProvider, or copied with
    /// `copyItem` can carry an mtime unrelated to when this device saw it, and
    /// a clock change moves every comparison at once. So the rule here is
    /// asymmetric on purpose — a file is dropped ONLY when its mtime is
    /// clearly after the cut-off, and anything unreadable, missing, or
    /// ambiguous is INCLUDED. Wrongly including a slightly-too-new file costs
    /// a little package size; wrongly excluding one silently loses user data
    /// from their backup, which is the failure this whole feature exists to
    /// prevent.
    var snapshotAt: Date = .distantFuture

    /// [FEAT-261105-15] Handoff exports only: files (and whole directories)
    /// of a session left out by the default exclusions, given the session id
    /// and the path relative to the session directory. Each one is recorded
    /// in `excluded` for the manifest's `handoff.excluded`.
    /// Kept free of handoff types so the backup code still builds on its own.
    var exclude: ((_ sessionId: String, _ relativePath: String, _ isDirectory: Bool) -> (reason: String, pattern: String)?)?
    let excludedLog = ExcludedLog()
    /// [FEAT-261105-15 edge cases] Record each file's modification time
    /// (`mtime_ms`); set for handoff packages only, so backups are unchanged.
    var recordMtime = false
    /// [FEAT-261105-15 edge cases M10] When set, the shared-files tree writes
    /// only these paths (relative to its root) and the directories leading to them.
    var sharedOnly: Set<String>?

    struct ExcludedFile: Equatable {
        let sessionId: String
        let path: String
        let reason: String
        let pattern: String
    }

    /// Shared by every copy of the (value-type) exporter.
    final class ExcludedLog {
        private(set) var entries: [ExcludedFile] = []
        func append(_ e: ExcludedFile) { entries.append(e) }
    }

    struct Result {
        var filesIncluded = 0
        var filesSkipped = 0
        var bytesIncluded: Int64 = 0
        var directories = 0
        /// [review S9] Subset of `filesSkipped` that was excluded because it
        /// lives in iCloud and isn't on this device. Tracked separately because
        /// the user-facing message differs from the §3.4 size cap: "too big to
        /// include" is a setting they chose, "not downloaded" is fixable by
        /// downloading the files and running the backup again.
        var filesNotDownloaded = 0
        /// Files excluded because they were modified after the snapshot
        /// cut-off. NOT a gap in the backup — they are simply outside this
        /// backup's point in time, so they get no tombstone.
        var filesAfterSnapshot = 0
    }

    /// True for anything that is itself a backup artifact — a delivered
    /// `.minisbak` package, or the directory they are delivered into.
    ///
    /// Matched on the leading path component as well as the extension so a
    /// whole `Backups/` tree is skipped in one step rather than file by file.
    private func isBackupArtifact(relativePath rel: String) -> Bool {
        if rel.hasSuffix("." + BackupFormat.fileExtension) { return true }
        let first = rel.split(separator: "/").first.map(String.init)
        return first == BackupDelivery.backupsDirectoryName
    }

    /// [review S9] Outcome of trying to materialise an iCloud/FileProvider
    /// placeholder before packaging it.
    enum DownloadOutcome {
        /// Local file, or already downloaded — package it normally.
        case ready
        /// Still a placeholder. Its bytes are NOT on this device, so packaging
        /// it would store an empty file.
        case notDownloaded(size: Int64)
    }

    /// Ensure a file's real bytes are present locally, or report that they are
    /// not.
    ///
    /// Strategy (the task left the choice open): **try to download, then
    /// degrade to a tombstone.** Requesting the download is what makes an
    /// unattended export of a mostly-offloaded library actually complete over
    /// time, but waiting on iCloud is unbounded in the worst case and a backup
    /// must not hang forever on one file — so the wait is capped and anything
    /// still absent becomes an explicit tombstone rather than a fake empty file.
    ///
    /// `MountedFolderCoordinator.ensureDownloaded` is reused deliberately: it
    /// already encapsulates the start-download-then-poll dance and its own
    /// timeout, and duplicating that logic here would let the two drift.
    /// It polls with `Thread.sleep`, which is why this must stay off the main
    /// thread — `BackupExporter` is an actor, so it already is.
    private func ensureLocallyAvailable(_ url: URL) -> DownloadOutcome {
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey,
                                         .ubiquitousItemDownloadingStatusKey,
                                         .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isUbiquitousItem == true else {
            // Not a ubiquitous item at all — the overwhelmingly common case,
            // and it costs one resourceValues call.
            return .ready
        }
        if values.ubiquitousItemDownloadingStatus == .current { return .ready }

        // A placeholder's `.fileSizeKey` is the LOGICAL size the provider
        // advertises, not 0 — that's what makes the tombstone informative.
        let logicalSize = values.fileSize.map(Int64.init) ?? 0

        do {
            try MountedFolderCoordinator.ensureDownloaded(url)
        } catch {
            logger.warning("[Backup] iCloud download failed/timed out for \(url.lastPathComponent): \(error.localizedDescription)")
            return .notDownloaded(size: logicalSize)
        }

        // ensureDownloaded returns without waiting when called on the main
        // thread, and a download can also complete partially, so re-read the
        // status rather than trusting a non-throwing return.
        let after = try? url.resourceValues(forKeys: keys)
        if after?.ubiquitousItemDownloadingStatus == .current { return .ready }
        return .notDownloaded(size: after?.fileSize.map(Int64.init) ?? logicalSize)
    }

    /// Export everything under `root`.
    ///
    /// - Parameters:
    ///   - root: host directory to walk. Missing is not an error — a session
    ///     with no attachments simply has no directory.
    ///   - logicalPrefix: package-relative prefix, e.g. `chats/<sid>`.
    ///   - category: recorded on every index line so a selective restore can
    ///     filter without re-deriving ownership from the path.
    ///   - modeFor: [FIX-261029-11] permission bits to record for a file, from
    ///     its path relative to `root`; nil (the default) records none.
    @discardableResult
    func export(root: URL,
                logicalPrefix: String,
                category: BackupCategory,
                sessionId: String? = nil,
                modeFor: ((String, URL) -> Int?)? = nil) throws -> Result {
        var result = Result()
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return result
        }

        // `.skipsHiddenFiles` matches the app's own session-tree scan
        // (ChatStore.scanAndMarkSessionFilesForResurrect) — dotfiles in these
        // directories are OS bookkeeping (.DS_Store, .Trash), not user content.
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        // [T-backup-stop-during-upload] Cancellation checkpoint per file.
        // `BackupExporter` only checks between CATEGORIES, so once a category
        // with a large tree started (chats, with every session's files) Stop
        // did nothing until the whole tree finished — the user's "the button
        // does nothing" report. A file boundary is a safe place to stop: each
        // file is copied and indexed atomically, so an abort leaves the
        // already-written entries consistent and simply omits the rest.
        var scanned = 0
        let rootForms = BackupPath.prefixForms(of: root)
        var warnedOutsideRoot = false

        for case let url as URL in enumerator {
            // Checked every 32 entries rather than every one: this is a hot
            // loop over potentially tens of thousands of files, and 32 keeps
            // the response to Stop well under a human-perceptible delay while
            // costing nothing measurable.
            scanned += 1
            if scanned % 32 == 0 { try Task.checkCancellation() }

            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            // Relative path via path-prefix strip: the enumerator yields
            // absolute URLs, and `url.relativePath` is not meaningful here.
            // [FIX-261029-11] It yields them under the root's REAL path, so a
            // root handed in as /var/… gets items as /private/var/…; a strip
            // against `root.path` alone missed and fell back to the last
            // component, flattening every nested file - scripts/run.sh was
            // packaged as run.sh. Strip whichever form of the root matches.
            // Still nothing (never expected): keep the last component as
            // before, so the content is at least in the package.
            let rel: String
            if let r = BackupPath.relative(url.path, toAnyOf: rootForms) {
                rel = r
            } else {
                rel = url.lastPathComponent
                if !warnedOutsideRoot {
                    warnedOutsideRoot = true
                    logger.error("[Backup] \(category.rawValue): \(url.path) is under none of \(rootForms) - packaged by its name only")
                }
            }
            let logicalPath = "\(logicalPrefix)/\(rel)"

            // Never let a backup package become part of the next backup.
            //
            // Delivered packages now live OUTSIDE `shared/` (see
            // BackupDelivery.backupsDirectory), so this cannot trigger today —
            // it is deliberate defence in depth. An earlier build delivered
            // into `shared/Backups/`, which meant the next Shared Files export
            // would scan the previous package in as user data and nest packages
            // inside packages without bound. Keeping the guard means a future
            // change that puts something back under a scanned root cannot
            // silently reintroduce that.
            if isBackupArtifact(relativePath: rel) {
                if values?.isDirectory == true { enumerator.skipDescendants() }
                logger.info("[Backup] skipping backup artifact inside \(category.rawValue): \(rel)")
                continue
            }

            if let only = sharedOnly, category == .sharedFiles {
                if values?.isDirectory == true {
                    if !only.contains(where: { $0.hasPrefix(rel + "/") }) { enumerator.skipDescendants(); continue }
                } else if !only.contains(rel) {
                    continue
                }
            }

            if let exclude, let sid = sessionId,
               let hit = exclude(sid, rel, values?.isDirectory == true) {
                if values?.isDirectory == true { enumerator.skipDescendants() }
                excludedLog.append(.init(sessionId: sid, path: rel, reason: hit.reason, pattern: hit.pattern))
                continue
            }

            if values?.isDirectory == true {
                // Recorded so empty directories survive the round trip —
                // nothing else in the package references them.
                fileIndex.write(.directory(path: logicalPath, category: category))
                result.directories += 1
                continue
            }
            guard values?.isRegularFile == true else { continue }

            // Snapshot cut-off. Only a file whose mtime is CLEARLY after the
            // cut-off is dropped; see `snapshotAt` for why this is asymmetric.
            if snapshotAt != .distantFuture,
               let mtime = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                   .contentModificationDate,
               mtime > snapshotAt {
                result.filesAfterSnapshot += 1
                continue
            }

            // [review S9] Before hashing anything, make sure the bytes are
            // actually on this device. An undownloaded iCloud placeholder is a
            // readable, regular, zero-byte file — indistinguishable from a real
            // empty file to every check that used to run here.
            if case .notDownloaded(let logicalSize) = ensureLocallyAvailable(url) {
                logger.warning("[Backup] skip (not downloaded from iCloud) \(logicalPath) logicalSize=\(logicalSize)")
                fileIndex.write(.notDownloaded(path: logicalPath, size: logicalSize,
                                               category: category))
                result.filesSkipped += 1
                result.filesNotDownloaded += 1
                continue
            }

            // [T-backup-scan-jetsam] Brake between files when the system is
            // under memory pressure (the 02:01 kill kept scanning straight
            // through CRITICAL), and drain autoreleased allocations per file —
            // hashing + copying is where the bytes flow, and this loop visits
            // tens of thousands of blobs in one run.
            BackupMemoryGovernor.shared.throttleIfNeeded(context: "fileTree \(category.rawValue)")
            autoreleasepool { () -> Void in
            do {
                let outcome = try blobStore.addFile(at: url, logicalPath: logicalPath,
                                                    sessionId: sessionId)
                switch outcome {
                case .stored(let sha, let size), .duplicate(let sha, let size):
                    let mtime = recordMtime
                        ? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                            .flatMap { $0 }.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
                        : nil
                    fileIndex.write(.file(path: logicalPath, size: size,
                                          sha256: sha, category: category,
                                          mode: modeFor?(rel, url), mtimeMs: mtime))
                    result.filesIncluded += 1
                    result.bytesIncluded += size
                case .skippedTooLarge(let size):
                    // §3.4: tombstone, never a silent drop. The restore side
                    // renders this as an explicit "excluded, was N bytes"
                    // placeholder instead of the file just being absent.
                    fileIndex.write(.sizeSkipped(path: logicalPath, size: size,
                                                 category: category))
                    result.filesSkipped += 1
                }
            } catch {
                // One unreadable file must not abort a multi-GB backup. Record
                // it as a tombstone so the gap is still visible, and continue.
                logger.warning("[Backup] unreadable file \(logicalPath): \(error.localizedDescription)")
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { Int64($0) } ?? 0
                fileIndex.write(BackupFileIndexEntry(
                    path: logicalPath, size: size, sha256: nil,
                    category: category.rawValue, skipped: "unreadable", isDirectory: nil))
                result.filesSkipped += 1
            }
            }
        }
        return result
    }
}

/// Buffered writer for `files.index.jsonl`.
///
/// Separate from `BackupJSONLWriter` because these lines are bare entries, not
/// `t`/`v` envelopes — the file is a package-level index rather than a category
/// data stream, and the importer reads it before it knows which categories the
/// user picked.
final class BackupFileIndexWriter {
    private let url: URL
    private var handle: FileHandle?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
    private(set) var count = 0

    init(url: URL) {
        self.url = url
    }

    func write(_ entry: BackupFileIndexEntry) {
        do {
            if handle == nil {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Resume-safe: an index left by an interrupted attempt is
                // APPENDED to, not truncated. `createFile` on an existing path
                // would discard every entry the previous run had already
                // written, so the categories skipped as "already done" would
                // have no rows in files.index and their content would be
                // unreachable at restore — a package that looks complete and
                // silently isn't.
                if !FileManager.default.fileExists(atPath: url.path) {
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                }
                handle = try FileHandle(forWritingTo: url)
                try handle?.seekToEnd()
            }
            var line = try encoder.encode(entry)
            line.append(0x0A)
            try handle?.write(contentsOf: line)
            count += 1
        } catch {
            logger.error("[Backup] files.index write failed for \(entry.path): \(error.localizedDescription)")
        }
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

// BEGIN BackupPath
/// [FIX-261029-11] Comparing and stripping paths on Darwin, where /var, /tmp
/// and /etc are symlinks into /private and the APIs disagree about which form
/// they hand back: NSSearchPath (Library, Documents) gives /var/…, the App
/// Group container gives /private/var/…, a directory enumerator gives the
/// root's real path, and `resolvingSymlinksInPath()` strips a leading
/// /private again - but only from a path that EXISTS. That last rule made
/// the restore's containment check reject every file not already on disk
/// when the root is in the /private form (the App Group's skills and shared
/// files): SKILL.md, written moments before, passed; scripts/ and the rest
/// were "escaping their root". realpath(3) has one answer for every form.
///
/// [FIX-261030-02] A restore checks a package path in two passes, as the
/// Windows reader does (tree.rs contained_join + really_inside):
/// 1. `lexical`: the path as text, no filesystem - separators `/` and `\`,
///    `.` dropped, and empty segments, `..`, absolute paths, drive or UNC
///    prefixes and over-long paths refused, each with its reason;
/// 2. `isContained`: the destination's realpath(3) - of its deepest existing
///    ancestor, the missing tail appended, a dangling symlink followed - is
///    inside the category root. Symlinks only matter here.
enum BackupPath {
    /// Why a package path is not restored. The raw values are what the
    /// restore report and the log show.
    enum Rejection: String, Error, CaseIterable {
        case empty = "empty path"
        case emptySegment = "empty segment"
        case parent = "contains \"..\""
        case absolute = "absolute"
        case drivePrefix = "drive prefix"
        case tooLong = "path too long"
        /// The second pass: it resolves outside its category's folder.
        case escapesRoot = "escapes its folder"
    }

    /// NAME_MAX on APFS and ext4, in UTF-8 bytes.
    static let maxSegmentBytes = 255
    /// PATH_MAX on Darwin, for the package-relative part alone.
    static let maxPathBytes = 1024

    /// The first pass, text only: `rel` split on `/` and `\`, `.` segments
    /// dropped, joined with `/`; or why it is refused. A package written by
    /// any Minis has none of these, so only a hand-edited or hostile one is
    /// refused.
    static func lexical(_ rel: String) -> Result<String, Rejection> {
        guard !rel.isEmpty else { return .failure(.empty) }
        if rel.hasPrefix("//") || rel.hasPrefix("\\\\") { return .failure(.drivePrefix) }   // UNC: \\server\share
        if rel.hasPrefix("/") || rel.hasPrefix("\\") { return .failure(.absolute) }
        guard rel.utf8.count <= maxPathBytes else { return .failure(.tooLong) }
        var out: [Substring] = []
        for seg in rel.split(separator: "/", omittingEmptySubsequences: false)
            .flatMap({ $0.split(separator: "\\", omittingEmptySubsequences: false) }) {
            if seg.isEmpty { return .failure(.emptySegment) }
            if seg == "." { continue }
            if seg == ".." { return .failure(.parent) }
            // Only where Windows would read it as a prefix: the start. Further
            // down "c:x" is an ordinary name on Darwin and Linux, and refusing
            // it would drop a real file from another device's backup.
            if out.isEmpty, isDrive(seg) { return .failure(.drivePrefix) }
            if seg.utf8.count > maxSegmentBytes { return .failure(.tooLong) }
            out.append(seg)
        }
        return out.isEmpty ? .failure(.empty) : .success(out.joined(separator: "/"))
    }

    /// "C:" / "c:foo": a drive letter, which Windows reads as a prefix.
    private static func isDrive(_ seg: Substring) -> Bool {
        let u = Array(seg.utf8.prefix(2))
        return u.count == 2 && u[1] == UInt8(ascii: ":")
            && ((u[0] >= 65 && u[0] <= 90) || (u[0] >= 97 && u[0] <= 122))
    }

    /// realpath(3) of `url`, or of its deepest existing ancestor with the
    /// components below appended - a file about to be written is not there
    /// yet. A dangling symlink is followed to its target rather than taken
    /// as a plain name, so it cannot point a write outside a root.
    static func canonical(_ url: URL) -> String {
        canonical(url.standardizedFileURL.path, depth: 0)
    }

    private static func canonical(_ path: String, depth: Int) -> String {
        var probe = path
        var tail: [String] = []
        while true {
            if let real = realpath(probe, nil) {
                defer { free(real) }
                let head = String(cString: real)
                return tail.isEmpty ? head : (head == "/" ? "" : head) + "/" + tail.reversed().joined(separator: "/")
            }
            var st = stat()
            if depth < 8, lstat(probe, &st) == 0, st.st_mode & S_IFMT == S_IFLNK,
               let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: probe) {
                let parent = (probe as NSString).deletingLastPathComponent
                let target = dest.hasPrefix("/") ? dest : (parent as NSString).appendingPathComponent(dest)
                let resolved = canonical(URL(fileURLWithPath: target).standardizedFileURL.path, depth: depth + 1)
                return tail.isEmpty ? resolved : resolved + "/" + tail.reversed().joined(separator: "/")
            }
            let parent = (probe as NSString).deletingLastPathComponent
            if parent == probe || parent.isEmpty { return path }
            tail.append((probe as NSString).lastPathComponent)
            probe = parent
        }
    }

    /// True when `url` really resolves inside `root` (or is `root`).
    static func isContained(_ url: URL, within root: URL) -> Bool {
        let base = canonical(root)
        let target = canonical(url)
        return target == base || target.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// Every form `root` can show up in, real path first.
    static func prefixForms(of root: URL) -> [String] {
        var forms: [String] = []
        for p in [canonical(root), root.standardizedFileURL.path, root.path,
                  root.resolvingSymlinksInPath().path] where !forms.contains(p) {
            forms.append(p)
        }
        return forms
    }

    /// `path` relative to the first of `roots` it is under, nil when none.
    static func relative(_ path: String, toAnyOf roots: [String]) -> String? {
        for root in roots {
            let base = root.hasSuffix("/") ? root : root + "/"
            if path.hasPrefix(base), path.count > base.count { return String(path.dropFirst(base.count)) }
        }
        return nil
    }
}
// END BackupPath

// BEGIN BackupPortability
/// [FIX-261030-03] Names in a package that another platform cannot write as
/// they are - Windows above all - found at export and reported in the
/// manifest's `warnings.portability`. Detection only: a file keeps its name
/// in the package (renaming it would make it unreadable everywhere), and
/// nothing about the export or the restore changes.
///
/// Four kinds, each counted in full with its first 20 examples:
/// - `invalid_chars`: < > : " | ? * or a control character (0x00-0x1F) in a
///   name, or a name ending in "." or " ";
/// - `reserved_names`: CON PRN AUX NUL COM1-9 LPT1-9, any case, with or
///   without an extension ("con.txt");
/// - `case_conflicts`: two names in one directory equal but for case (Foo
///   and foo), which Windows and macOS keep as one; both are listed;
/// - `too_long`: a name over 255 UTF-8 bytes, or a package path over 240
///   UTF-16 units (Windows MAX_PATH with room for the folder it lands in).
/// - `normalization_conflicts` ([FEAT-261030-02]): two names in one
///   directory that are the same text in Unicode normalization form C but
///   different bytes (NFC "café" and NFD "cafe" + U+0301). macOS file
///   systems treat them as one name, so restoring there merges them. Both
///   names are listed with every non-ASCII scalar escaped (\u{E9}), or the
///   two would print identically. Detection only, like the rest.
///
/// Names are compared as UTF-8 bytes throughout: Swift's String equality is
/// canonical equivalence, which would make the NFC and NFD spellings one name
/// before they could be told apart.
enum BackupPortability {
    static let maxExamples = 20
    static let maxSegmentBytes = 255
    static let maxPathUnits = 240
    private static let invalid: Set<Character> = ["<", ">", ":", "\"", "|", "?", "*"]
    private static let reserved: Set<String> = Set(["CON", "PRN", "AUX", "NUL"]
        + (1...9).map { "COM\($0)" } + (1...9).map { "LPT\($0)" })

    struct Kind: Codable, Equatable {
        var count = 0
        var examples: [String] = []

        mutating func add(_ example: String) {
            count += 1
            if examples.count < BackupPortability.maxExamples { examples.append(example) }
        }
    }

    struct Report: Codable, Equatable {
        var total = 0
        var invalidChars = Kind()
        var reservedNames = Kind()
        var caseConflicts = Kind()
        var tooLong = Kind()
        var normalizationConflicts = Kind()

        enum CodingKeys: String, CodingKey {
            case total
            case invalidChars = "invalid_chars"
            case reservedNames = "reserved_names"
            case caseConflicts = "case_conflicts"
            case tooLong = "too_long"
            case normalizationConflicts = "normalization_conflicts"
        }

        init() {}

        /// `normalization_conflicts` is absent from manifests written before it existed.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            total = try c.decodeIfPresent(Int.self, forKey: .total) ?? 0
            invalidChars = try c.decodeIfPresent(Kind.self, forKey: .invalidChars) ?? Kind()
            reservedNames = try c.decodeIfPresent(Kind.self, forKey: .reservedNames) ?? Kind()
            caseConflicts = try c.decodeIfPresent(Kind.self, forKey: .caseConflicts) ?? Kind()
            tooLong = try c.decodeIfPresent(Kind.self, forKey: .tooLong) ?? Kind()
            normalizationConflicts = try c.decodeIfPresent(Kind.self, forKey: .normalizationConflicts) ?? Kind()
        }

        /// "invalid_chars=2 reserved_names=0 case_conflicts=1 too_long=0 normalization_conflicts=0".
        var summary: String {
            "invalid_chars=\(invalidChars.count) reserved_names=\(reservedNames.count) case_conflicts=\(caseConflicts.count) too_long=\(tooLong.count) normalization_conflicts=\(normalizationConflicts.count)"
        }
    }

    /// `name` with every non-ASCII scalar as \u{XXXX}, so NFC and NFD
    /// spellings print differently ("caf\u{E9}" vs "cafe\u{301}").
    static func escaped(_ name: String) -> String {
        name.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16, uppercase: true))}" }.joined()
    }

    static func hasInvalidChars(_ name: String) -> Bool {
        name.unicodeScalars.contains { $0.value < 0x20 }
            || name.contains(where: { invalid.contains($0) })
            || name.hasSuffix(".") || name.hasSuffix(" ")
    }

    static func isReserved(_ name: String) -> Bool {
        let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? name
        return reserved.contains(stem.uppercased())
    }

    /// Every package path of the export (files, directories, tombstones).
    /// A name met in several paths is reported once.
    static func check(paths: [String]) -> Report {
        var r = Report()
        // By UTF-8 bytes, never String equality (see the type's doc comment).
        var seenNames = Set<[UInt8]>()
        // directory -> names in it, by their case-folded form
        var children: [String: [String: Set<String>]] = [:]
        // directory (bytes) -> NFC form (bytes) -> each byte-distinct name
        var byNFC: [[UInt8]: [[UInt8]: [[UInt8]: String]]] = [:]
        var dirText: [[UInt8]: String] = [:]
        for path in paths {
            if path.utf16.count > maxPathUnits { r.tooLong.add(path) }
            let segs = path.split(separator: "/").map(String.init)
            var dir = ""
            for seg in segs {
                let full = dir.isEmpty ? seg : dir + "/" + seg
                if seenNames.insert(Array(full.utf8)).inserted {
                    if hasInvalidChars(seg) { r.invalidChars.add(full) }
                    if isReserved(seg) { r.reservedNames.add(full) }
                    if seg.utf8.count > maxSegmentBytes { r.tooLong.add(full) }
                    children[dir, default: [:]][seg.lowercased(), default: []].insert(seg)
                    let d = Array(dir.utf8)
                    dirText[d] = dir
                    byNFC[d, default: [:]][Array(seg.precomposedStringWithCanonicalMapping.utf8), default: [:]][Array(seg.utf8)] = seg
                }
                dir = full
            }
        }
        for dir in children.keys.sorted() {
            for (_, names) in children[dir]!.sorted(by: { $0.key < $1.key }) where names.count > 1 {
                let listed = names.sorted().map { dir.isEmpty ? $0 : dir + "/" + $0 }
                r.caseConflicts.add(listed.joined(separator: " <-> "))
            }
        }
        for d in byNFC.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            let dir = dirText[d] ?? ""
            for (_, spellings) in byNFC[d]!.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) where spellings.count > 1 {
                let listed = spellings.keys.sorted(by: { $0.lexicographicallyPrecedes($1) })
                    .map { escaped(dir.isEmpty ? spellings[$0]! : dir + "/" + spellings[$0]!) }
                r.normalizationConflicts.add(listed.joined(separator: " <-> "))
            }
        }
        r.total = r.invalidChars.count + r.reservedNames.count + r.caseConflicts.count + r.tooLong.count
            + r.normalizationConflicts.count
        return r
    }
}
// END BackupPortability

// BEGIN BackupGuestModes
/// [FIX-261029-11] A skill's permission bits - the executable bit on its
/// scripts - live in iSH's meta.db, the guest's stat, not on the host file,
/// and a restored file is registered there as a plain 0644 file. The backup
/// records them per file (`BackupFileIndexEntry.mode`) and the restore puts
/// them back. Foundation + SQLite3 only, so the Standalone tests compile it
/// as shipped against a meta.db of their own.
enum BackupGuestModes {
    private static let typeMask: UInt32 = 0o170000
    private static let regularFile: UInt32 = 0o100000
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func mode(_ blob: UnsafeRawPointer) -> UInt32 {
        let b = blob.assumingMemoryBound(to: UInt8.self)
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    /// Permission bits of every regular file under `linuxDir`, keyed by its
    /// path relative to `linuxDir`. nil when meta.db cannot be read.
    static func read(metaDB: URL, linuxDir: String) -> [String: Int]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDB.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        let prefix = Array((linuxDir.hasSuffix("/") ? linuxDir : linuxDir + "/").utf8)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT paths.path, stats.stat FROM paths JOIN stats ON stats.inode = paths.inode WHERE substr(paths.path, 1, ?) = ?",
                                 -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(prefix.count))
        sqlite3_bind_blob(stmt, 2, prefix, Int32(prefix.count), transient)
        var out: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let pathBytes = Int(sqlite3_column_bytes(stmt, 0))
            guard pathBytes > prefix.count, let p = sqlite3_column_blob(stmt, 0),
                  sqlite3_column_bytes(stmt, 1) >= 4, let s = sqlite3_column_blob(stmt, 1) else { continue }
            let m = mode(s)
            guard m & typeMask == regularFile else { continue }
            let path = String(decoding: UnsafeRawBufferPointer(start: p, count: pathBytes), as: UTF8.self)
            out[String(path.dropFirst(linuxDir.hasSuffix("/") ? linuxDir.count : linuxDir.count + 1))] = Int(m & 0o7777)
        }
        return out
    }

    /// Give each guest path's row the permission bits asked for, keeping its
    /// type and the rest of its stat. A path with no row, or whose row is not
    /// a regular file, is left alone. One transaction; returns the rows
    /// changed (0 on any SQLite error, everything rolled back).
    static func apply(metaDB: URL, modes: [String: Int]) -> Int {
        guard !modes.isEmpty else { return 0 }
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDB.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return 0
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        var lookup: OpaquePointer?, update: OpaquePointer?
        defer { sqlite3_finalize(lookup); sqlite3_finalize(update) }
        guard sqlite3_prepare_v2(db, "SELECT paths.inode, stats.stat FROM paths JOIN stats ON stats.inode = paths.inode WHERE paths.path = ?",
                                 -1, &lookup, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "UPDATE stats SET stat = ? WHERE inode = ?", -1, &update, nil) == SQLITE_OK,
              sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return 0 }
        var changed = 0
        for (linux, perm) in modes.sorted(by: { $0.key < $1.key }) {
            let path = Array(linux.utf8)
            sqlite3_reset(lookup)
            sqlite3_bind_blob(lookup, 1, path, Int32(path.count), transient)
            guard sqlite3_step(lookup) == SQLITE_ROW else { continue }
            let count = Int(sqlite3_column_bytes(lookup, 1))
            guard count >= 4, let raw = sqlite3_column_blob(lookup, 1) else { continue }
            let inode = sqlite3_column_int64(lookup, 0)
            var blob = [UInt8](UnsafeRawBufferPointer(start: raw, count: count))
            let old = blob.withUnsafeBytes { mode($0.baseAddress!) }
            guard old & typeMask == regularFile else { continue }
            let new = (old & ~UInt32(0o7777)) | (UInt32(perm) & 0o7777)
            guard new != old else { continue }
            withUnsafeBytes(of: new.littleEndian) { for i in 0..<4 { blob[i] = $0[i] } }
            sqlite3_reset(update)
            sqlite3_bind_blob(update, 1, blob, Int32(blob.count), transient)
            sqlite3_bind_int64(update, 2, inode)
            guard sqlite3_step(update) == SQLITE_DONE else {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                return 0
            }
            changed += 1
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            return 0
        }
        return changed
    }

    /// For a package that recorded no modes (made before FIX-261029-11): a
    /// file that starts with "#!" was almost certainly an executable script.
    static func shebangMode(of url: URL) -> Int? {
        guard let h = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? h.close() }
        return h.readData(ofLength: 2) == Data("#!".utf8) ? 0o755 : nil
    }
}
// END BackupGuestModes
