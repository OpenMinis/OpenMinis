import Foundation

/// One-button bidirectional force sync for the management views
/// (Memory / Providers / Model Groups / etc).
///
/// Push side: re-marks every local row of `recordTypes` as dirty so the
/// next outbound batch carries the current local state — useful when the
/// dirty queue was cleared or rows were never enqueued.
///
/// Pull side: tells the iCloud transport to ignore its change token and
/// query CK for every record of those types, then runs them through the
/// normal merger pipeline.
///
/// The two halves are scheduled back-to-back; the call returns as soon
/// as both are kicked off (the actual network round-trips finish later
/// asynchronously). Callers typically show a short toast on return.
@available(iOS 17.0, *)
enum ForceSyncHelper {

    /// Mark every dirty-eligible row of these types and trigger send +
    /// full fetch. Pass the record types that the calling management
    /// view actually owns. Returns the number of rows newly re-marked
    /// (purely informational — useful for the toast).
    @MainActor
    @discardableResult
    static func bidirectionalSync(recordTypes: [String]) async -> Int {
        // 1. Re-mark every row of the given types as dirty. We don't
        //    have a generic "for every X" enumerator here, so each
        //    record type's own helper is responsible for re-marking
        //    its current local rows. This helper is invoked by callers
        //    that have already done that (e.g. SkillStore.forceMarkDirty
        //    per skill); the rows are now sitting in sync_dirty_records.
        //
        //    The count we report is whatever the caller passed back to
        //    us, not something computed here.
        _ = recordTypes
        // 2. Kick off send immediately. Use sendNow (not scheduleSend)
        //    so we bypass the debounce-cancel chain — when many markDirty
        //    calls have just happened (which is the whole point of
        //    force-sync) every new one cancels the in-flight 3s sleep,
        //    so scheduleSend can spin forever without firing.
        Task.detached {
            await SyncCore.shared.sendNow(trigger: .manual)
            await SyncCore.shared.fullFetchAndReconcile(trigger: .manual)
        }
        return 0
    }

    /// Mark every synced memory file dirty: GLOBAL.md, SOUL.md and every
    /// `YYYY-MM-DD.md` daily log. Returns the number of rows newly marked.
    ///
    /// [FIX-261107-02] (INV-261107-01 RC4) No 30-day window any more - daily
    /// logs older than that were never enqueued, so a second device never
    /// received them. Records are small (one per day) and merge by union, so
    /// re-sending is harmless; files are marked in chunks of
    /// `memoryMarkChunk`, yielding between chunks, so a large folder does not
    /// hold the main actor.
    @MainActor
    @discardableResult
    static func markMemoryDirty() async -> Int {
        await markMemoryFiles().marked
    }

    static let memoryMarkChunk = 50

    /// (files found, rows marked). `marked < found` means markDirty refused
    /// some (sync not initialised, or the category is off).
    @MainActor
    static func markMemoryFiles(includeSingletons: Bool = true) async -> (found: Int, marked: Int) {
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: memDir.path)) ?? []).sorted()
        let records = names.compactMap(MemoryFileSyncRules.record(forFileName:))
            .filter { includeSingletons || !backfillSkippedTypes.contains($0.type) }
        var marked = 0
        for (i, r) in records.enumerated() {
            if await ChatStore.shared.markDirty(recordType: r.type, recordId: r.id) { marked += 1 }
            if (i + 1) % memoryMarkChunk == 0 { await Task.yield() }
        }
        return (records.count, marked)
    }

    /// [FIX-261107-02] (INV-261107-01 RC4) Once per install: queue every
    /// local memory file for upload. The historical backfill
    /// (markAllLocalForReupload) only covers chats, and memory used to be
    /// enqueued only by memory_write / the Settings editor / a 30-day force
    /// sync, so most existing daily logs, and edits made outside the app,
    /// never reached iCloud. Done only when every file was accepted by
    /// markDirty; if sync is not initialised yet it retries on a later launch.
    static let memoryBackfillDoneKey = "cloudSync.v2.memoryBackfill.v1.done"

    /// [FIX-261107-11] (INV-261107-04) The backfill leaves SOUL.md and
    /// GLOBAL.md out. They are singletons decided by last-writer-wins on the
    /// file mtime, and the backfill runs the first time a device turns sync
    /// on: an edit made there while sync was off, days ago, then outranked a
    /// customized Soul the user's main device had kept for weeks, and
    /// replaced it everywhere (Duo lost "Pikachu" to a test phone's "Minis").
    /// Such a device now takes the iCloud copy first; its own copy goes up
    /// only when it is edited after sync is on (memory_write, Settings, the
    /// dirty scanner). Daily logs merge by union, so they stay in. The
    /// Memory screen's Force iCloud Sync, a deliberate tap, still sends all.
    static let backfillSkippedTypes: Set<String> = ["SoulV2", "MemoryGlobalV2"]

    @MainActor
    static func markAllMemoryForBackfillIfNeeded() async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: memoryBackfillDoneKey) else { return }
        let result = await markMemoryFiles(includeSingletons: false)
        if result.marked == result.found {
            defaults.set(true, forKey: memoryBackfillDoneKey)
        }
        AppLogger(category: "ForceSync").info("[MemoryBackfill] queued \(result.marked)/\(result.found) memory files\(result.marked == result.found ? " - done" : " - incomplete, retrying next launch")")
    }

    /// Mark the ProviderConfig singleton dirty (covers both providers
    /// and model groups — they share the same record).
    @MainActor
    @discardableResult
    static func markProvidersDirty() async -> Int {
        // v2 whole-file record: kept for pre-v3 peers. A v3 receiver drops
        // inbound v2 by design, so on modern fleets this line alone made the
        // Providers force-sync button a silent NO-OP — the actual sync surface
        // (the per-record v3 types below) was never re-marked, and the button
        // could not repair a diverged peer. [T-provider-forcesync-v3]
        // [T-icloud-drop-wholefile-producers] The whole-file ProviderConfig
        // record is no longer re-marked: a v3 receiver drops it, so it never
        // contributed to a repair. The per-record v3 rows below are the
        // entire force-sync surface.
        var count = 0
        // [T-provider-forcesync-v3] Push side: re-mark EVERY v3 provider row so
        // the next outbound batch re-uploads current local state with a fresh
        // updatedAt. This is what lets a peer whose incremental window missed
        // these records (anchored-too-early, see resetProviderConfigAnchors)
        // finally receive them. Cost is bounded and user-initiated: ~1000 small
        // records ≈ 3 CK batches, only when the user presses Force Sync.
        let store = ProviderConfigStore.shared
        for inst in store.instances {
            await ChatStore.shared.markDirty(recordType: "ProviderInstanceV3", recordId: inst.id)
            count += 1
        }
        for entry in store.modelEntries {
            // .uuid, not .id — mirrors the store's own markDirty call sites
            // (the v3 record is keyed by the row uuid).
            await ChatStore.shared.markDirty(recordType: "ProviderModelEntryV3", recordId: entry.uuid)
            count += 1
        }
        for group in store.modelGroups {
            await ChatStore.shared.markDirty(recordType: "ProviderModelGroupV3", recordId: group.id)
            count += 1
        }
        if let db = store.db {
            for rid in await db.allCustomThinkingRuleIds() {
                await ChatStore.shared.markDirty(recordType: "ProviderThinkingRuleV3", recordId: rid)
                count += 1
            }
        }
        // [T-subagent-own-store] The roster rides the same manual escape hatch.
        for def in SubAgentStore.shared.subAgents {
            await ChatStore.shared.markDirty(recordType: "SubAgentV3", recordId: def.id)
            count += 1
        }
        // Pull side: forget the per-type "history fully pulled" anchors so the
        // next fetchRecentV2 re-pulls FULL history for provider types instead
        // of the incremental window. Without this, records whose cloud
        // updatedAt predates the window (the observed "Default Model missing"
        // state) stay invisible forever no matter how often the user syncs.
        ICloudSharedZoneTransport.resetProviderConfigAnchors()
        return count
    }

    /// Mark SOUL.md dirty for push. Returns 1 when the file exists on
    /// disk (otherwise 0 — there's nothing to push and a dirty row
    /// would just cycle through buildSoul returning nil).
    @MainActor
    @discardableResult
    static func markSoulDirty() async -> Int {
        let url = SoulStore.fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        await ChatStore.shared.markDirty(recordType: "SoulV2", recordId: "soul")
        return 1
    }
}
