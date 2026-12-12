import Foundation
import os.log

private let logger = AppLogger(category: "SyncDirtyScanner")

/// Periodically scans Skill files for changes that weren't caught by
/// event-driven markDirty calls (e.g. disk-discovered skills).
/// Runs every 60 seconds when iCloud sync is enabled.
///
/// [T-ios-sync-dirty-scanner-skills-race] `scan()` reads and writes the shared
/// `knownModDates: [String: Date]` across several `await` suspension points
/// (MainActor.run hops, ChatStore.markDirty). Nothing prevented two `scan()`
/// runs from overlapping — start()'s immediate Task racing the first timer
/// tick, or a slow scan overrun by the next 180s tick — and two scans
/// interleaving their dict mutations across those suspensions corrupted the
/// Dictionary's CoW buffer. The corruption surfaced as
/// `-[NSIndirectTaggedPointerString objectForKey:]` on a garbage tagged pointer
/// inside `Dictionary._Variant.lookup` (a crash that looks like "a String was
/// used as a Dictionary"). Fix: a lock-guarded `isScanning` reentrancy flag
/// admits exactly one in-flight scan, so `knownModDates` always has a single
/// accessor and is never mutated concurrently. The flag lock brackets the
/// scan's start/end, publishing one scan's dict writes to the next. The heavy
/// FS enumeration deliberately stays OFF the main thread (the scan still runs
/// on a background Task) — only the flag transition is serialized.
@available(iOS 17.0, *)
final class SyncDirtyScanner {
    static let shared = SyncDirtyScanner()

    private let fm = FileManager.default
    private let interval: TimeInterval = 180
    private var timer: Timer?

    /// Guards against overlapping scans: a scan that runs longer than the timer
    /// interval (slow disk / many skills) would otherwise be re-entered by the
    /// next tick while still suspended at an `await`. Mutated only under
    /// `scanLock`, so the check-and-set is atomic across concurrent Tasks.
    private var isScanning = false
    private let scanLock = NSLock()

    /// Last-known modification dates keyed by relative identifier (e.g. "skill:mySkill").
    /// Only ever touched by the single in-flight scan (enforced by `isScanning`),
    /// so no per-access lock is needed.
    private var knownModDates: [String: Date] = [:]

    private var skillsDir: URL {
        AIChatViewModel.minisSkillsPersistentDir
    }

    private init() {}

    /// Start the periodic scanner on the main run loop.
    func start() {
        guard timer == nil else { return }
        logger.info("[SyncDirtyScanner] Starting (interval: \(self.interval)s)")
        // Run an initial scan immediately
        Task { await scan() }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { await self.scan() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Scan

    private func scan() async {
        // [T-ios-sync-dirty-scanner-skills-race] Atomic check-and-set of the
        // reentrancy flag: if another scan is already in flight, skip this tick.
        // This admits exactly one in-flight scan, so the (non-overlapping) scan
        // is the sole accessor of `knownModDates` — no concurrent mutation, no
        // CoW-buffer corruption. The lock guards ONLY the flag (held for
        // microseconds), never the scan body, so the FS work stays off-main.
        scanLock.lock()
        if isScanning {
            scanLock.unlock()
            logger.info("[SyncDirtyScanner] scan already in flight — skipping this tick")
            return
        }
        isScanning = true
        scanLock.unlock()

        defer {
            scanLock.lock()
            isScanning = false
            scanLock.unlock()
        }

        await scanSkills()
        await scanConfigFiles()
        await scanMemoryFiles()
    }

    // MARK: - Skills

    /// Return the max file modification date for a given skill ID.
    /// Used by CloudSyncEngine to detect filesystem changes not reflected in the DB.
    static func maxModDate(inSkill skillId: String) -> Date {
        let dir = AIChatViewModel.minisSkillsPersistentDir.appendingPathComponent(skillId)
        return SyncDirtyScanner.shared.maxModDate(in: dir)
    }

    /// Compute the max modification date across all files in a skill directory,
    /// excluding build artifacts, caches, and VCS directories.
    private func maxModDate(in dir: URL) -> Date {
        var maxDate = Date.distantPast
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return maxDate }
        for case let fileURL as URL in enumerator {
            if SkillStore.isExcludedDir(fileURL.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true,
                  let fDate = values?.contentModificationDate, fDate > maxDate else { continue }
            maxDate = fDate
        }
        return maxDate
    }

    private func scanSkills() async {
        guard let entries = try? fm.contentsOfDirectory(
            at: skillsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var currentSkillIds = Set<String>()

        for entry in entries {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let skillId = entry.lastPathComponent
            currentSkillIds.insert(skillId)

            let skillFile = entry.appendingPathComponent("SKILL.md")
            guard fm.fileExists(atPath: skillFile.path) else { continue }

            // [T-ios-shell-created-skill-not-syncing] Backstop for skills that
            // appear on disk after launch (e.g. shell-created mid-session): if
            // this dir has no matching in-memory skill, ingest it via the shared
            // reconcile (registers DB row + markDirty for upload) BEFORE the
            // baseline logic below. Without this, the first-scan branch would
            // record a mod-date baseline and never markDirty, so the orphan
            // would stay silent until an unrelated edit. No-op once it's a
            // known skill, so existing DB-row skills keep their baseline-only
            // first-scan behavior (no re-upload-all-on-restart regression).
            let alreadyKnown = await MainActor.run { SkillStore.shared.skills.contains { $0.id == skillId } }
            if !alreadyKnown {
                await MainActor.run { _ = SkillStore.shared.reconcileOrphanSkill(id: skillId) }
            }

            let key = "skill:\(skillId)"
            // Check max mod date across ALL files (not just SKILL.md) so bundled
            // script/reference changes are detected.
            let modDate = maxModDate(in: entry)
            guard modDate > .distantPast else { continue }

            if let known = knownModDates[key] {
                if modDate > known {
                    logger.info("[SyncDirtyScanner] Skill changed: \(skillId)")
                    await ChatStore.shared.markDirty(recordType: "Skill", recordId: skillId)
                    knownModDates[key] = modDate
                }
            } else {
                // First scan: record baseline only, do NOT markDirty.
                // SkillStore already calls markDirty when files are written.
                // Marking dirty here would cause all skills to re-upload on every app restart.
                knownModDates[key] = modDate
            }
        }

        // Clean up tracking for deleted skills (no sync — deletions are local-only)
        let trackedKeys = knownModDates.keys.filter { $0.hasPrefix("skill:") }
        for key in trackedKeys {
            let skillId = String(key.dropFirst("skill:".count))
            if !currentSkillIds.contains(skillId) {
                knownModDates.removeValue(forKey: key)
            }
        }
    }

    // MARK: - Config Files

    /// Scan provider-config.json and env-vars.json for changes not caught by event-driven markDirty
    /// (e.g. file modified by backup restore or share extension).
    ///
    /// [FIX-261107-25] Only while the V1 engine is the live one. Under V2 the
    /// whole-file ProviderConfig / EnvVar records have no consumer: providers
    /// travel as per-record ProviderInstanceV3 / ProviderModelEntryV3 /
    /// ProviderModelGroupV3 and env vars as EnvVarItem, every v3 peer drops
    /// the whole-file form on receipt, and T-icloud-drop-wholefile-producers
    /// (668150aed) already stopped every other V2-side producer. This scan was
    /// the one it missed. On a V2 device each inbound provider apply rewrites
    /// provider-config.json (the downgrade mirror), so its mtime moved between
    /// almost every pair of scans and the ~900 KB ProviderConfigV2 record was
    /// re-queued every 180 s, only to fail with CloudKit "record too large"
    /// (code 27) each time (TEST-261107-03, iPhone 11).
    private func scanConfigFiles() async {
        let library = AppDirectories.library
        let files: [(path: String, recordType: String, recordId: String)] =
            WholeFileConfigScan.isLive(
                v2Enabled: UserDefaults.standard.bool(forKey: "cloudSync.v2.enabled"),
                migrationStatus: UserDefaults.standard.string(forKey: "cloudSync.v2.migrationStatus"))
            ? WholeFileConfigScan.files : []
        for file in files {
            let url = library.appendingPathComponent(file.path)
            guard fm.fileExists(atPath: url.path) else { continue }
            let key = "config:\(file.recordId)"
            guard let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modDate = attrs.contentModificationDate else { continue }
            if let known = knownModDates[key] {
                if modDate > known {
                    logger.info("[SyncDirtyScanner] Config changed: \(file.recordId)")
                    await ChatStore.shared.markDirty(recordType: file.recordType, recordId: file.recordId)
                    knownModDates[key] = modDate
                }
            } else {
                // First scan: record baseline only
                knownModDates[key] = modDate
            }
        }

        // [T-mcp-per-server-sync] mcp-servers/servers.json lives in the
        // MinisConfig persistent dir (bind-mounted at /var/minis/mcp-servers),
        // and is also written by the in-guest minis-mcp-cli — so an mtime scan
        // is the only way to catch CLI edits. The mtime is only the cheap
        // trigger: the actual dirty marking is per-server, done by
        // MCPStore.scanExternalChanges() against its persisted semantic
        // fingerprints (so an inbound sync apply — which also moves the
        // mtime — never echoes back, and CLI edits made while the app was
        // closed are still caught on the first scan after launch).
        let mcpURL = MCPStore.syncFileURL
        if fm.fileExists(atPath: mcpURL.path),
           let attrs = try? mcpURL.resourceValues(forKeys: [.contentModificationDateKey]),
           let modDate = attrs.contentModificationDate {
            let key = "config:mcp-servers"
            if knownModDates[key] == nil || modDate > knownModDates[key]! {
                let isFirstScan = knownModDates[key] == nil
                knownModDates[key] = modDate
                if !isFirstScan {
                    logger.info("[SyncDirtyScanner] servers.json mtime moved — running per-server fingerprint scan")
                }
                // First scan also runs the fingerprint scan: fingerprints are
                // persisted, so this is a no-op unless the file changed while
                // the app was closed.
                await MainActor.run { MCPStore.shared.scanExternalChanges() }
            }
        }
    }

    // MARK: - Memory Files

    /// [FIX-261107-02] (INV-261107-01 RC3) Persisted mtimes of the memory
    /// folder's files, so a change made while the app was not running (a
    /// Handoff / backup restore, the Files app, a shell write just before the
    /// app was killed) is still noticed by the first scan of the next run.
    /// Before, `knownModDates` lived in memory only and every first scan just
    /// recorded a baseline. Keyed by file name; nil until the first scan of a
    /// build with this change has run (that first run is the one-time memory
    /// backfill's job, see `markAllMemoryForBackfillIfNeeded`).
    static let memoryBaselineKey = MemoryScanBaseline.key

    private func scanMemoryFiles() async {
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        guard fm.fileExists(atPath: memDir.path),
              let files = try? fm.contentsOfDirectory(at: memDir,
                                                       includingPropertiesForKeys: [.contentModificationDateKey],
                                                       options: [.skipsHiddenFiles])
        else { return }

        // [FIX-261107-04] The persisted baseline is the source of truth and is
        // re-read on every scan: an inbound apply that left the file equal to
        // the remote record writes its new mtime there (MemoryScanBaseline
        // .recordInbound), and this scan must see it, or the file reads as a
        // local edit and is pushed straight back (TEST-261107-01: 128 days).
        let stored = MemoryScanBaseline.load()
        let memoryBaselineExisted = stored != nil
        for key in knownModDates.keys where key.hasPrefix("memory:") { knownModDates.removeValue(forKey: key) }
        for (name, date) in stored ?? [:] { knownModDates["memory:\(name)"] = date }

        var seen = Set<String>()
        var changes: [String: Date?] = [:]
        for fileURL in files {
            let name = fileURL.lastPathComponent
            // GLOBAL.md, SOUL.md and YYYY-MM-DD.md; anything else is not synced.
            guard let record = MemoryFileSyncRules.record(forFileName: name) else { continue }
            seen.insert(name)
            let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                                .contentModificationDate) ?? Date.distantPast
            let cacheKey = "memory:\(name)"
            let known = knownModDates[cacheKey]
            // [T-icloud-local-edit-clobber] Only an mtime moving FORWARD is a
            // local edit; an inbound apply sets it to the record's time.
            switch MemoryFileSyncRules.scanDecision(modDate: modDate, known: known,
                                                     baselineExisted: memoryBaselineExisted) {
            case .markDirty:
                knownModDates[cacheKey] = modDate
                changes[name] = modDate
                await ChatStore.shared.markDirty(recordType: record.type, recordId: record.id)
                logger.info("[SyncDirtyScanner] \(name) changed\(known == nil ? " (new since last run)" : ""), marked dirty \(record.type)")
            case .track:
                knownModDates[cacheKey] = modDate
                changes[name] = modDate
            case .unchanged:
                break
            }
        }
        // Files that are gone leave the baseline.
        for key in knownModDates.keys where key.hasPrefix("memory:") && !seen.contains(String(key.dropFirst(7))) {
            knownModDates.removeValue(forKey: key)
            changes[String(key.dropFirst(7))] = .some(nil)
        }
        // Only this scan's changes are merged in, under the baseline's lock,
        // so an inbound apply recorded meanwhile is not overwritten.
        if !changes.isEmpty || !memoryBaselineExisted {
            MemoryScanBaseline.apply(changes, create: true)
        }
    }
}

// BEGIN MemoryOverwriteBackup
/// [FIX-261107-11] (INV-261107-04) A copy of SOUL.md / GLOBAL.md taken just
/// before iCloud replaces it with different text, so a wrong overwrite can be
/// undone: Duo's customized Soul was lost to another device's copy, and the
/// only way back was the prompt log and a NAS backup. Kept in the app's
/// Library (not the memory folder, so nothing syncs or reads it as memory),
/// newest `keep` per file name.
enum MemoryOverwriteBackup {
    static let keep = 10
    private static let logger = AppLogger(category: "MemoryOverwriteBackup")

    static var directory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinisChat", isDirectory: true)
            .appendingPathComponent("MemoryOverwriteBackups", isDirectory: true)
    }

    /// "SOUL" + date → "SOUL-20261107-142725.md". Pure, for tests.
    static func fileName(stem: String, at date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "\(stem)-\(f.string(from: date)).md"
    }

    /// Which of `names` (one stem's backups) to delete so `keep` remain;
    /// the timestamped names sort by age. Pure, for tests.
    static func namesToPrune(_ names: [String], stem: String, keep: Int = keep) -> [String] {
        let mine = names.filter { $0.hasPrefix(stem + "-") && $0.hasSuffix(".md") }.sorted()
        return mine.count > keep ? Array(mine.prefix(mine.count - keep)) : []
    }

    /// Writes `content` as the newest backup of `stem` ("SOUL" / "GLOBAL").
    /// Best effort: a failure is logged and never blocks the apply.
    static func save(stem: String, content: String, now: Date = Date()) {
        let fm = FileManager.default
        let dir = directory
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(fileName(stem: stem, at: now))
            try Data(content.utf8).write(to: url, options: .atomic)
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            for old in namesToPrune(names, stem: stem) {
                try? fm.removeItem(at: dir.appendingPathComponent(old))
            }
            logger.info("[MemoryOverwriteBackup] saved \(url.lastPathComponent) (\(content.utf8.count) bytes) before an iCloud overwrite")
        } catch {
            logger.warning("[MemoryOverwriteBackup] could not save \(stem): \(error.localizedDescription)")
        }
    }
}

// END MemoryOverwriteBackup

/// [FIX-261107-04] The dirty scanner's persisted memory mtimes (file name →
/// mtime), shared with the inbound merge so an apply that leaves a file equal
/// to the remote record is not taken for a local edit. Read-modify-write under
/// one lock; UserDefaults keeps it across launches.
enum MemoryScanBaseline {
    static let key = "syncDirtyScanner.memoryMtimes.v1"
    private static let lock = NSLock()

    /// nil until a scanner pass has created it.
    static func load() -> [String: Date]? {
        lock.withLock { read() }
    }

    /// Merge `changes` (nil value = remove). With `create: false` nothing is
    /// written while no baseline exists yet - the first scan records every file.
    static func apply(_ changes: [String: Date?], create: Bool) {
        lock.withLock {
            let current = read()
            guard let next = MemoryFileSyncRules.mergedBaseline(current, changes, create: create) else { return }
            UserDefaults.standard.set(next.mapValues(\.timeIntervalSince1970), forKey: key)
        }
    }

    /// An inbound merge rewrote [name] and the result equals the remote record:
    /// its new mtime is the baseline, so the next scan does not push it back.
    static func recordInbound(fileName name: String, mtime: Date) {
        apply([name: mtime], create: false)
    }

    private static func read() -> [String: Date]? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Double])?
            .mapValues { Date(timeIntervalSince1970: $0) }
    }
}

// BEGIN MemoryFileSyncRules
/// [FIX-261107-02] (INV-261107-01 RC3) Which sync record a file in
/// /var/minis/memory is, and what the dirty scanner does with it. Pure: the
/// standalone tests compile this block.
enum MemoryFileSyncRules {
    struct Record: Equatable {
        let type: String
        let id: String
    }

    /// GLOBAL.md → MemoryGlobalV2, SOUL.md → SoulV2, YYYY-MM-DD.md →
    /// MemoryDailyV2 (any date: no 30-day window); anything else nil.
    static func record(forFileName name: String) -> Record? {
        switch name {
        case "GLOBAL.md": return Record(type: "MemoryGlobalV2", id: "memory-global")
        case "SOUL.md": return Record(type: "SoulV2", id: "soul")
        default:
            guard name.hasSuffix(".md") else { return nil }
            let stem = String(name.dropLast(3))
            return isDateKey(stem) ? Record(type: "MemoryDailyV2", id: stem) : nil
        }
    }

    /// "YYYY-MM-DD" with a real month and day.
    static func isDateKey(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let m = Int(parts[1]), let d = Int(parts[2]), (1...12).contains(m), (1...31).contains(d)
        else { return false }
        return true
    }

    enum ScanDecision: Equatable {
        case markDirty   // a local edit (or a file new since the last run)
        case track       // record the mtime, push nothing
        case unchanged
    }

    /// `known`: the file's mtime at the last scan (persisted across runs).
    /// `baselineExisted`: a previous run has scanned the folder. Without it
    /// (first run with persistence) unknown files are only recorded - the
    /// one-time backfill pushes them instead.
    /// [FIX-261107-04] `current` with `changes` merged (a nil value removes the
    /// name). nil = write nothing: no baseline yet and `create` is false.
    static func mergedBaseline(_ current: [String: Date]?, _ changes: [String: Date?], create: Bool) -> [String: Date]? {
        guard current != nil || create else { return nil }
        var out = current ?? [:]
        for (name, value) in changes {
            if let value { out[name] = value } else { out.removeValue(forKey: name) }
        }
        return out
    }

    /// [FIX-261107-04] After an inbound merge: push the file back only when it
    /// now holds something the remote record does not (local-only entries, or
    /// a conflict variant of a remote one) - that re-push is what makes two
    /// devices that wrote the same day converge. A result equal to the remote
    /// record is not pushed back.
    static func inboundNeedsPushBack(mergedKeys: Set<String>, remoteKeys: Set<String>) -> Bool {
        !mergedKeys.isSubset(of: remoteKeys)
    }

    static func scanDecision(modDate: Date, known: Date?, baselineExisted: Bool) -> ScanDecision {
        guard let known else { return baselineExisted ? .markDirty : .track }
        // [FIX-261107-04] Compare within `mtimeTolerance`. The baseline is
        // persisted as timeIntervalSince1970 while Date counts from 2001, so a
        // stored mtime read back can differ from the file's by tens of
        // nanoseconds; an exact `>` then took about half of all files for
        // local edits after every reload (iPhone 11 retest: 76 of ~140 marked
        // dirty with no change, and again on every 180 s scan).
        let delta = modDate.timeIntervalSince(known)
        if delta > mtimeTolerance { return .markDirty }
        return abs(delta) <= mtimeTolerance ? .unchanged : .track
    }

    /// Mtime differences at or below this are rounding, not edits (1 ms).
    static let mtimeTolerance: TimeInterval = 0.001
}
// END MemoryFileSyncRules

// BEGIN WholeFileConfigScan
/// [FIX-261107-25] Whether the mtime scan of the whole-file config JSONs may
/// queue their legacy records. Mirrors the predicate `ChatStore.markDirty`
/// uses for "V1 is paused" (SyncV2Bootstrap.shouldPauseV1): V2 enabled and a
/// migration that has not failed means V2 owns sync, and V2 never sends these
/// records (see `scanConfigFiles`). With V2 off, or after a failed migration
/// that left the V1 engine running, the scan works as before.
enum WholeFileConfigScan {
    static let files: [(path: String, recordType: String, recordId: String)] = [
        ("MinisChat/provider-config.json", "ProviderConfig", "provider-config"),
        ("MinisChat/env-vars.json", "EnvVar", "env-vars"),
    ]

    static func isLive(v2Enabled: Bool, migrationStatus: String?) -> Bool {
        let v1Paused = v2Enabled && (migrationStatus ?? "pending") != "failed"
        return !v1Paused
    }
}
// END WholeFileConfigScan
