import Foundation

private let logger = AppLogger(category: "Backup")

/// Restores a `.minisbak` package (docs/backup-restore-design.md §8).
///
/// Stage 2 scope: **Merge mode only**, unencrypted packages, with integrity
/// verification, preflight, and a staging rollback point. Replace / Skip
/// existing are stage 5; credential restore is stage 3.
///
/// Flow (§8.1):
///   read manifest → integrity check → preflight → staging snapshot →
///   per-category import → store reloads → report
/// A failure inside a category rolls that category back from the snapshot; the
/// categories that already succeeded are kept (§8.3's transaction boundary).
actor BackupImporter {

    struct Options {
        /// nil = every category present in the package.
        var categories: Set<BackupCategory>?
        /// Skip the integrity pass. Only for diagnostics — normal restores must
        /// verify, since a truncated package would otherwise be applied
        /// half-way before anything noticed.
        var skipIntegrityCheck = false
        /// [FIX-261105-10] Per-chat mode, keyed by the package's session id
        /// (src/shared/backup-restore/keep_both.md §1). A chat not listed is
        /// merged, as before. Replaces the old `duplicateSessionsInsteadOfMerging`
        /// flag, which was declared but never read.
        var perItem: [String: ItemMode] = [:]
        /// [FIX-261105-11] Credential keys whose existing local value the
        /// package's value replaces (keep_both.md §5). Only `env:<NAME>` is
        /// acted on (name matched case-insensitively); `mcp:` / `provider:`
        /// are reserved and any other key is ignored. Empty = an existing
        /// value is never replaced.
        var overwrite: Set<String> = []
        /// Required when the package declares `encryption`; ignored otherwise.
        var passphrase: String?
        /// [FEAT-261105-15] A package the caller already unpacked, verified and
        /// decrypted (the handoff receiver, which also narrows it to the items
        /// the user accepted). Read in place and not deleted; the zip step,
        /// integrity pass and decryption are skipped.
        var unpackedRoot: URL?
        /// [FEAT-261105-15] A handoff import's kept copies are named after the
        /// sending device ("Trip (from iPhone)") and carry `handoff` lineage
        /// instead of "(from backup)" / `keep_both`.
        var keepBothOrigin: KeepBothOrigin?
        /// [FIX-261106-05] Set by the import for an ordinary restore: a local
        /// file changed after the backup was taken is kept, not replaced.
        /// Left nil for a handoff import, whose package already carries the
        /// user's per-item choice.
        var localNewer: BackupLocalNewerPolicy?

        struct KeepBothOrigin {
            var deviceName: String
            var deviceFp: String?
            /// Package session id -> last message both devices had.
            var forkPoints: [String: String] = [:]
        }

        /// [FIX-261105-11] Upper-cased variable names named by `env:` keys in
        /// `overwrite` - the env var store keeps names upper-cased.
        var overwriteEnvNames: Set<String> {
            Set(overwrite.compactMap { key -> String? in
                guard key.hasPrefix("env:") else { return nil }
                let name = key.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? nil : name.uppercased()
            })
        }
    }

    /// [FIX-261105-10] What to do with one chat of the package.
    /// Wire spelling: "merge" / "keep_both" / "skip"; any other string
    /// ("replace" is reserved for later) reads as merge, never as an error.
    enum ItemMode: String, Codable, Equatable {
        case merge
        case keepBoth = "keep_both"
        case skip
        /// [FEAT-261105-15] Handoff "replace":
        /// the package's chat replaces this device's; local-only messages are
        /// deleted, and the row's updatedAt becomes max(local, package) + 1 s
        /// so a shared sync domain does not bring the old copy back.
        case replace

        init(wire: String?) {
            self = wire.flatMap(ItemMode.init(rawValue:)) ?? .merge
        }

        init(from decoder: Decoder) throws {
            self.init(wire: try? decoder.singleValueContainer().decode(String.self))
        }

        /// A wire map ({"S1": "keep_both", ...}) as importer options.
        static func perItem(fromWire map: [String: String]) -> [String: ItemMode] {
            map.mapValues { ItemMode(wire: $0) }
        }
    }

    /// [FIX-261105-10] A chat restored as a copy: the package's session id
    /// and the copy's new id.
    struct KeptBoth: Codable, Equatable {
        let id: String
        let newId: String
    }

    struct CategoryReport {
        var category: String
        /// [FIX-261105-10] Chats restored as a copy next to the local one.
        var keptBoth: [KeptBoth] = []
        var imported = 0
        var updated = 0
        var skipped = 0
        var unreadable = 0
        var filesWritten = 0
        var bytesWritten: Int64 = 0
        /// §3.4 tombstones found in the package: the export excluded these, so
        /// the restore surfaces them rather than pretending the files exist.
        var sizeSkippedInPackage = 0
        /// [review S9] Tombstones for files that were in iCloud and not on the
        /// exporting device. Distinct from the size cap because the remedy is
        /// different: download the files and back up again.
        var notDownloadedInPackage = 0
        /// [review S7] Index entries whose content blob is MISSING from the
        /// package — the export was not a snapshot, so a file added between the
        /// index write and the blob copy can be referenced but absent.
        ///
        /// Previously a silent `continue`: the file just didn't appear and the
        /// restore still reported success. Counted and surfaced now, because
        /// "your backup was incomplete" is something the user must be told
        /// while they still have the source device.
        var missingBlobs = 0
        /// [FIX-261030-02] Package paths not restored because they were unsafe
        /// (`BackupPath.Rejection`): how many, why (one raw value per path),
        /// and the first 20 as "path (reason)".
        var rejectedCount = 0
        var rejectedReasons: [String] = []
        var rejected: [String] = []
        /// [FIX-261030-04] Directory entries restored as directories.
        var directoriesCreated = 0
        /// Providers whose Keychain credentials were written back (§5.4).
        var credentialsRestored = 0
        /// Credentials left alone because a local one already exists — an old
        /// backup must not clobber a key the user has since rotated.
        var credentialsKept = 0
        /// [FIX-261106-05] Local files (memory, Soul, chat / shared / skill
        /// files) kept because they changed here after the backup was taken.
        var keptNewerLocal = 0
        /// [FIX-261106-05] Chats not restored because they were running.
        /// Counted apart from `skipped` ("Already up to date"): they were not
        /// up to date, they were busy.
        var skippedRunning = 0
        var failed: String?
        /// [T-b01-xplat-decode] Why something in this category could not be
        /// read; copied into `Report.warnings` when the category finishes.
        var warnings: [String] = []
    }

    struct Report {
        var backupId: String
        var createdAt: Date?
        var sourcePlatform: String?
        var categories: [CategoryReport] = []
        var integrityChecked = 0
        var integrityFailed: [String] = []
        var rolledBack: [String] = []
        var wasEncrypted = false
        var warnings: [String] = []
        var duration: TimeInterval = 0
        /// [FIX-261030-04] files.index lines that could not be used, and why
        /// (one `LineRejection` raw value per line). They used to vanish.
        var indexLinesRejected = 0
        var indexLineReasons: [String] = []

        var totalImported: Int { categories.reduce(0) { $0 + $1.imported } }
        var totalUpdated: Int { categories.reduce(0) { $0 + $1.updated } }
        var totalSkipped: Int { categories.reduce(0) { $0 + $1.skipped } }
        var totalKeptNewerLocal: Int { categories.reduce(0) { $0 + $1.keptNewerLocal } }
        var totalSkippedRunning: Int { categories.reduce(0) { $0 + $1.skippedRunning } }
        var totalUnreadable: Int { categories.reduce(0) { $0 + $1.unreadable } }
    }

    enum ImportError: LocalizedError {
        case unreadablePackage(String)
        case missingManifest
        case incompatibleFormat(found: String, supported: String)
        case integrityFailed([String])
        case insufficientDiskSpace(needed: Int64, available: Int64)
        case passphraseRequired

        var errorDescription: String? {
            switch self {
            case .unreadablePackage(let m): return "Cannot read backup package: \(m)"
            case .missingManifest: return "Package has no manifest.json"
            case .incompatibleFormat(let f, let s):
                // §2.2 rule 1: refuse rather than best-effort parse.
                return "This backup was written in format \(f); this app supports \(s). Please update the app."
            case .integrityFailed(let paths):
                return "Integrity check failed for \(paths.count) file(s): \(paths.prefix(3).joined(separator: ", "))"
            case .insufficientDiskSpace(let need, let have):
                return "Not enough free space: needs ~\(need / 1_000_000)MB, \(have / 1_000_000)MB available"
            case .passphraseRequired:
                return "This backup is encrypted. Enter its passphrase to restore."
            }
        }
    }

    private let fm = FileManager.default

    // MARK: - Entry point

    /// [review I3] Serialised process-wide. Two concurrent restores share
    /// mutable destinations (the same session directories, the same provider
    /// config), so overlapping them corrupts state no rollback can describe.
    func `import`(from packageURL: URL,
                  options: Options = Options(),
                  progress: (@Sendable (String) -> Void)? = nil) async throws -> Report {
        try await BackupActivityLock.shared.withLock(.restore) {
            try await importBody(from: packageURL, options: options, progress: progress)
        }
    }

    private func importBody(from packageURL: URL,
                            options: Options,
                            progress: (@Sendable (String) -> Void)?) async throws -> Report {
        let started = Date()

        // Unpack to a working directory. The package must be expanded before
        // anything is applied — a half-applied restore from a corrupt archive
        // is the worst possible outcome.
        progress?(AppLocalized("Opening package…"))
        let work = fm.temporaryDirectory
            .appendingPathComponent("minisbak-import-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let root = try options.unpackedRoot ?? unpack(packageURL, to: work)

        progress?(AppLocalized("Reading manifest…"))
        let manifest = try readManifest(at: root)
        try checkFormat(manifest)

        var report = Report(backupId: manifest.backupId,
                            createdAt: manifest.createdAt,
                            sourcePlatform: manifest.app.platform)
        var options = options
        if options.unpackedRoot == nil {
            options.localNewer = BackupLocalNewerPolicy(backupCreatedAt: manifest.createdAt)
        }

        // Order matters and follows §8.1 exactly:
        //   integrity (no passphrase needed — hashes are of the ciphertext)
        //   → verifier (is the passphrase right? instant, touches no payload)
        //   → manifest MAC → decrypt.
        // Checking integrity first means a truncated package is rejected before
        // the user is even asked for a passphrase.
        if !options.skipIntegrityCheck && options.unpackedRoot == nil {
            progress?(AppLocalized("Verifying integrity…"))
            let (checked, failed) = verifyIntegrity(manifest: manifest, root: root)
            report.integrityChecked = checked
            report.integrityFailed = failed
            guard failed.isEmpty else { throw ImportError.integrityFailed(failed) }
        }

        if let encryption = manifest.encryption, options.unpackedRoot == nil {
            progress?(AppLocalized("Decrypting…"))
            guard encryption.scheme == BackupCrypto.scheme else {
                throw BackupCrypto.CryptoError.unsupportedScheme(encryption.scheme)
            }
            guard let passphrase = options.passphrase, !passphrase.isEmpty else {
                throw ImportError.passphraseRequired
            }
            let keys = try BackupCrypto.deriveKeys(passphrase: passphrase, kdf: encryption.kdf)
            guard BackupCrypto.verifierMatches(encryption.verifier, keys: keys) else {
                throw BackupCrypto.CryptoError.wrongPassphrase
            }
            // Only meaningful once the passphrase is known good — otherwise a
            // MAC mismatch would just be the wrong key and the error would
            // misdirect the user toward "tampered" instead of "wrong password".
            //
            // Prefer the raw-bytes sidecar (`manifest.mac`): it authenticates
            // manifest.json exactly as written, so a manifest with fields this
            // build doesn't know about still verifies. The struct-based MAC is
            // the fallback for packages that predate the sidecar.
            let sidecarURL = root.appendingPathComponent("manifest.mac")
            if let expected = try? String(contentsOf: sidecarURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !expected.isEmpty,
               let raw = try? Data(contentsOf: root.appendingPathComponent("manifest.json")) {
                try BackupCrypto.verifyManifestMAC(rawBytes: raw, expected: expected,
                                                   key: keys.macKey)
            } else {
                try BackupCrypto.verifyManifestMAC(manifest, key: keys.macKey)
            }
            try decryptStagedMembers(in: root, keys: keys)
            report.wasEncrypted = true
        }

        // [review S4] Downgrade guard. Stripping the `encryption` block from the
        // plaintext manifest used to make the importer skip decryption
        // entirely; the members stayed `.enc`, readJSONL matched nothing, and
        // every category reported 0 imported with NO error — a silent empty
        // restore the user would read as success. If encrypted members are
        // present, the manifest must say so.
        if manifest.encryption == nil || options.unpackedRoot != nil, hasEncryptedMembers(in: root) {
            throw ImportError.unreadablePackage(
                "This package contains encrypted content but its manifest declares none — it may have been modified.")
        }

        progress?(AppLocalized("Preparing…"))
        try preflight(manifest: manifest, options: options)

        let wanted = options.categories
            ?? Set(manifest.categories.keys.compactMap(BackupCategory.init(rawValue:)))

        // Index the package's file tree once; every file-carrying category
        // filters this rather than re-reading the index per category.
        let indexRead = readFileIndex(at: root)
        let fileIndex = indexRead.entries
        report.indexLinesRejected = indexRead.rejected.count
        report.indexLineReasons = indexRead.rejected.map(\.reason.rawValue)

        // [T-ios-backup-rollback-persistence] The rollback snapshot must NOT
        // live under `work`, which the `defer` above deletes: on the one
        // failure it exists for — the app being killed or jetsammed mid-restore
        // (this copies GB on a device with a documented jetsam history) — the
        // snapshot would be either deleted or orphaned in a purgeable tmp,
        // while the live directories sit half-overwritten with no recovery
        // path. Application Support is persistent and not purged.
        // [review I3] Per-run staging id, so two overlapping restores cannot
        // delete each other's rollback snapshots.
        let runId = UUID().uuidString.prefix(8).lowercased()
        let staging = BackupRestoreJournal.stagingRoot(runId: String(runId))
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        BackupRestoreJournal.begin(backupId: manifest.backupId,
                                   categories: orderedCategories(wanted).map(\.rawValue))
        // Cleared only on a clean finish; if the process dies first the marker
        // survives and the next launch reconciles.
        defer { BackupRestoreJournal.finish(runId: String(runId)) }

        // Order matters: sessions must exist before messages/markers reference
        // them, so chats runs as one unit internally.
        for category in orderedCategories(wanted) {
            // [T-restore-progress-localized] These lines are shown verbatim on
            // the restore button, so they are localized here at the source;
            // this used the raw wire value ("Restoring shared_files…").
            progress?(String(format: AppLocalized("Restoring %@…"), category.localizedName))
            var snapshot: BackupRollbackSnapshot?
            do {
                snapshot = try snapshotForRollback(category: category, staging: staging)
                var cat = try await importCategory(category, root: root, fileIndex: fileIndex,
                                                   options: options)
                cat.sizeSkippedInPackage = fileIndex
                    .filter { $0.category == category.rawValue && $0.skipped == "size" }.count
                // [review S9] Same treatment for iCloud placeholders the export
                // could not materialise — the content is missing either way, and
                // the user needs to know which files before they wipe the old
                // device.
                cat.notDownloadedInPackage = fileIndex
                    .filter { $0.category == category.rawValue && $0.skipped == "not_downloaded" }.count
                report.categories.append(cat)
                report.warnings.append(contentsOf: cat.warnings)
            } catch {
                logger.error("[Restore] category \(category.rawValue) failed: \(error.localizedDescription)")
                var cat = CategoryReport(category: category.rawValue)
                cat.failed = error.localizedDescription
                report.categories.append(cat)
                if let snapshot, (try? rollback(snapshot)) != nil {
                    report.rolledBack.append(category.rawValue)
                }
                // §8.3: a failed category does not abort the ones already done.
                continue
            }
        }

        progress?(AppLocalized("Reloading stores…"))
        await reloadStores(for: wanted)

        report.duration = Date().timeIntervalSince(started)
        logger.info("[Restore] done id=\(manifest.backupId) imported=\(report.totalImported) updated=\(report.totalUpdated) skipped=\(report.totalSkipped) unreadable=\(report.totalUnreadable) warnings=\(report.warnings.count)")
        return report
    }

    /// Read a package's manifest without importing — powers the "show the user
    /// what's in here before they commit" step of §8.1.
    func inspect(packageURL: URL) throws -> BackupManifest {
        let work = fm.temporaryDirectory
            .appendingPathComponent("minisbak-peek-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let root = try unpack(packageURL, to: work)
        return try readManifest(at: root)
    }

    // MARK: - Package opening

    /// Expand the ZIP. Uses the same NSFileCoordinator trick as the exporter in
    /// reverse; the archive nests everything under `minisbak-<uuid>/`, so the
    /// real root is that single child directory.
    private func unpack(_ packageURL: URL, to work: URL) throws -> URL {
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let dest = work.appendingPathComponent("unpacked", isDirectory: true)

        do {
            try BackupZipExtractor.extract(packageURL, to: dest)
        } catch {
            throw ImportError.unreadablePackage(error.localizedDescription)
        }

        // Descend through the single wrapper directory if present.
        let children = (try? fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: [.isDirectoryKey]))
            ?? []
        if children.count == 1,
           (try? children[0].resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
           fm.fileExists(atPath: children[0].appendingPathComponent("manifest.json").path) {
            return children[0]
        }
        return dest
    }

    /// Decrypt every `.enc` member in place, restoring its original name, so
    /// the rest of the importer works on plaintext exactly as it does for an
    /// unencrypted package (§5.3).
    private func decryptStagedMembers(in root: URL, keys: BackupCrypto.Keys) throws {
        var members: [URL] = []
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in e where url.pathExtension == "enc" {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                else { continue }
                members.append(url)
            }
        }
        // [FEAT-261027-04] Resolve BOTH sides before the prefix strip, as the
        // exporter does: on macOS `temporaryDirectory` is the unresolved
        // /var/folders/… while the enumerator yields /private/var/…, so a raw
        // character-count drop cut 8 characters too few ("npacked/…"), the AAD
        // never matched, and every encrypted package - from any platform -
        // failed on the Mac as "damaged or tampered with". (iOS's tmp is
        // already resolved, which is why it never showed there.)
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        for url in members {
            let full = url.standardizedFileURL.resolvingSymlinksInPath().path
            let rel = full.hasPrefix(base + "/") ? String(full.dropFirst(base.count + 1)) : url.lastPathComponent
            let plain = url.deletingPathExtension()
            let isSecrets = plain.lastPathComponent == "secrets.json"
            // The AAD the exporter used is the shipped name (with `.enc`), so
            // it must be reproduced exactly or every segment fails to open.
            try BackupCrypto.decryptFile(at: url, to: plain,
                                         key: isSecrets ? keys.secretsKey : keys.dataKey,
                                         path: rel)
            try fm.removeItem(at: url)
        }
        logger.info("[Restore] decrypted \(members.count) member(s)")
    }

    /// True when any `.enc` member is present on disk.
    private func hasEncryptedMembers(in root: URL) -> Bool {
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        else { return false }
        for case let url as URL in e where url.pathExtension == "enc" {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return true
            }
        }
        return false
    }

    private func readManifest(at root: URL) throws -> BackupManifest {
        let url = root.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url) else { throw ImportError.missingManifest }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(BackupManifest.self, from: data)
        } catch {
            throw ImportError.unreadablePackage("manifest.json is not valid: \(error.localizedDescription)")
        }
    }

    /// §2.2 rule 1 — major version mismatch is a hard refusal.
    ///
    /// [review S3] The previous implementation took everything after the "/",
    /// which is not the major version and got both directions wrong: it
    /// ACCEPTED `otherformat/1` and a bare `1` (no prefix check at all), and
    /// REFUSED `minisbak/1.1` even though §2.2 rule 2 says same-major must
    /// import. Verified both by execution.
    private func checkFormat(_ manifest: BackupManifest) throws {
        guard Self.isFormatSupported(manifest.format) else {
            throw ImportError.incompatibleFormat(found: manifest.format,
                                                 supported: BackupFormat.current)
        }
    }

    /// The pure decision behind `checkFormat`, factored out so it can be tested
    /// directly (the actor method needs a whole package to reach). Callers get
    /// exactly the logic the importer runs — not a re-implementation that could
    /// drift away from it and stop catching regressions.
    static func isFormatSupported(_ format: String) -> Bool {
        func parse(_ s: String) -> (prefix: String, major: Int)? {
            let parts = s.split(separator: "/", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let majorText = parts[1].split(separator: ".").first.map(String.init) ?? ""
            guard let major = Int(majorText) else { return nil }
            return (String(parts[0]), major)
        }
        guard let found = parse(format), let supported = parse(BackupFormat.current),
              found.prefix == supported.prefix, found.major == supported.major else {
            return false
        }
        return true
    }

    // MARK: - Integrity (§8.1)

    /// Streaming SHA-256 of every packaged file against `manifest.integrity`.
    ///
    /// Runs BEFORE any write, so a truncated or tampered package is rejected
    /// while the device is still untouched.
    private func verifyIntegrity(manifest: BackupManifest, root: URL) -> (Int, [String]) {
        var checked = 0
        var failed: [String] = []
        for (rel, expected) in manifest.integrity {
            let url = root.appendingPathComponent(rel)
            guard fm.fileExists(atPath: url.path) else {
                failed.append(rel)
                continue
            }
            guard let actual = try? BackupBlobStore.sha256OfFile(at: url) else {
                failed.append(rel)
                continue
            }
            checked += 1
            if actual != expected { failed.append(rel) }
        }
        return (checked, failed)
    }

    // MARK: - Preflight (§8.1)

    private func preflight(manifest: BackupManifest, options: Options) throws {
        // Disk space: the design calls this out because Chats and Shared Files
        // can be GB-scale. Require the package's declared size plus 20% for the
        // unpack + staging copies.
        let needed = Int64(Double(manifest.categories.values.reduce(0) { $0 + $1.bytes }) * 1.2)
        if needed > 0 {
            let docs = AppDirectories.documents
            let free = (try? docs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage ?? Int64.max
            if free < needed {
                throw ImportError.insufficientDiskSpace(needed: needed, available: free)
            }
        }
    }

    private func orderedCategories(_ wanted: Set<BackupCategory>) -> [BackupCategory] {
        // Deterministic order; chats first so its (larger) work fails fast if
        // it is going to fail at all.
        // Environment variables come AFTER providers on purpose: providers is
        // where secrets.json is applied, and that is what puts env-var values
        // into the Keychain. Running it first would create every entry with an
        // empty value even though the package carried one.
        //
        // A category missing from this list is silently skipped, which is how
        // this one would have failed had it simply been appended to the enum.
        let order: [BackupCategory] = [.chats, .sharedFiles, .skills, .memory,
                                       .providers, .environmentVariables,
                                       .mcpServers, .voiceCorrections]
        return order.filter { wanted.contains($0) }
    }
}
