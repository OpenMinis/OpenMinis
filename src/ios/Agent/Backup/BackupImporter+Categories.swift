import Foundation

private let logger = AppLogger(category: "Backup")

/// What was captured before a category was touched, so it can be undone.
///
/// §8.1 says the snapshot covers "only the categories that will be modified".
/// For file-tree categories that means copying the affected directories aside;
/// for DB-backed categories a full row-level snapshot would be prohibitive on a
/// 100k-message database, so those record no file snapshot and rely on
/// per-record LWW being idempotent (re-running a Merge import is a no-op).
struct BackupRollbackSnapshot {
    let category: BackupCategory
    /// live directory → saved copy
    var directories: [(live: URL, saved: URL)] = []
    /// live file → saved copy, for categories backed by a single file rather
    /// than a tree (provider-config.json).
    var files: [(live: URL, saved: URL)] = []
}

extension BackupImporter {

    // MARK: - File index

    /// §2.2 rule 3: one bad line is skipped, never fatal - but [FIX-261030-04]
    /// never silently: each refused line comes back with its line number and
    /// reason, for the log and the restore report.
    func readFileIndex(at root: URL) -> (entries: [BackupFileIndexEntry],
                                         rejected: [(line: Int, reason: BackupFileIndexEntry.LineRejection)]) {
        let url = root.appendingPathComponent("files.index.jsonl")
        guard let data = try? Data(contentsOf: url) else { return ([], []) }
        let result = BackupFileIndexEntry.decodeLines(data)
        for r in result.rejected.prefix(20) {
            logger.error("[Restore] files.index line \(r.line) not used: \(r.reason.rawValue)")
        }
        if !result.rejected.isEmpty {
            logger.error("[Restore] files.index: \(result.rejected.count) line(s) not used, \(result.entries.count) read")
        }
        return result
    }

    // MARK: - Rollback

    func snapshotForRollback(category: BackupCategory, staging: URL) throws -> BackupRollbackSnapshot {
        var snap = BackupRollbackSnapshot(category: category)
        let fm = FileManager.default

        // Only directory-backed categories get a copy-aside. Chats is excluded
        // deliberately: snapshotting every session directory could mean copying
        // gigabytes to undo a merge that is itself idempotent.
        let liveDirs: [URL]
        switch category {
        case .sharedFiles: liveDirs = [AIChatViewModel.minisSharedPersistentDir]
        case .memory: liveDirs = [AIChatViewModel.minisMemoryPersistentDir]
        case .mcpServers: liveDirs = [MCPStore.syncFileURL.deletingLastPathComponent()]
        // [review B3] Providers had NO rollback at all. It is a single JSON
        // file rather than a directory, so it is snapshotted via a dedicated
        // file-level entry instead of the directory copy-aside used above.
        case .providers: liveDirs = []
        // Environment variables merge into the live store rather than
        // replacing a file, so there is nothing to snapshot.
        case .chats, .skills, .voiceCorrections, .environmentVariables:
            liveDirs = []
        }

        // File-backed categories: snapshot the single file.
        if category == .providers {
            let live = ProviderConfigStore.configFileURLForBackup
            if fm.fileExists(atPath: live.path) {
                let saved = staging.appendingPathComponent("providers-provider-config.json")
                try? fm.removeItem(at: saved)
                try fm.copyItem(at: live, to: saved)
                // [review I4] Record the live target in a sidecar. Directory
                // snapshots put a `.live-path` file INSIDE themselves, which a
                // plain file cannot do — so without this, reconcileAtLaunch
                // skipped the providers snapshot entirely and a crash mid
                // provider-restore left it unrecoverable.
                try? Data(live.path.utf8).write(
                    to: staging.appendingPathComponent(
                        "providers-provider-config.json"
                        + BackupRestoreJournal.fileSnapshotSidecarSuffix),
                    options: .atomic)
                snap.files.append((live: live, saved: saved))
            }
        }

        for live in liveDirs where fm.fileExists(atPath: live.path) {
            let saved = staging.appendingPathComponent(
                "\(category.rawValue)-\(live.lastPathComponent)", isDirectory: true)
            try? fm.removeItem(at: saved)
            try fm.copyItem(at: live, to: saved)
            // Record where this came from, so a launch-time reconcile after a
            // crash can restore it without re-deriving the mapping.
            try? Data(live.path.utf8).write(
                to: saved.appendingPathComponent(".live-path"), options: .atomic)
            snap.directories.append((live: live, saved: saved))
        }
        return snap
    }

    func rollback(_ snapshot: BackupRollbackSnapshot) throws {
        let fm = FileManager.default
        for pair in snapshot.directories {
            try fm.createDirectory(at: pair.live.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            // Atomic swap rather than remove-then-copy: the old pair left the
            // user's directory deleted and not yet replaced if the process died
            // between the two steps — for shared files that is the entire
            // directory.
            try BackupRestoreJournal.atomicReplace(directory: pair.saved, onto: pair.live)
        }
        for pair in snapshot.files {
            _ = try? FileManager.default.replaceItemAt(pair.live, withItemAt: pair.saved)
        }
        // A file-level provider rollback only rewrites the JSON on disk; the
        // in-memory store still holds the merged config, so it must be reloaded
        // or the UI would keep showing state that is no longer persisted.
        if !snapshot.files.isEmpty {
            Task { @MainActor in await ProviderConfigStore.shared.reloadFromDisk() }
        }
        logger.info("[Restore] rolled back \(snapshot.category.rawValue) (\(snapshot.directories.count) dir(s))")
    }

    // MARK: - Dispatch

    func importCategory(_ category: BackupCategory,
                        root: URL,
                        fileIndex: [BackupFileIndexEntry],
                        options: Options) async throws -> CategoryReport {
        switch category {
        case .chats: return try await importChats(root: root, fileIndex: fileIndex, options: options)
        case .sharedFiles: return try importSharedFiles(root: root, fileIndex: fileIndex, localNewer: options.localNewer)
        case .skills: return try await importSkills(root: root, fileIndex: fileIndex, localNewer: options.localNewer)
        case .memory: return try await importMemory(root: root, policy: options.localNewer)
        case .providers: return try await importProviders(root: root)
        case .mcpServers: return try await importMCPServers(root: root)
        case .voiceCorrections: return try await importVoiceCorrections(root: root)
        case .environmentVariables:
            return try await importEnvironmentVariables(root: root, options: options)
        }
    }

    // MARK: - Chats

    private func importChats(root: URL, fileIndex: [BackupFileIndexEntry],
                             options: Options) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.chats.rawValue)
        let store = ChatStore.shared
        let dataDir = root.appendingPathComponent("data", isDirectory: true)

        // Folders first: sessions carry a folderId, and applying the folder
        // beforehand means the reference resolves immediately.
        for env in readJSONL(dataDir, base: "folders", as: ChatFolder.self) {
            // [FEAT-261104-01] ChatFolder decodes a missing key as false.
            await store.applyRemoteFolder(env, autoAssign: env.autoAssign)
        }

        // Sessions before messages — restoreMessage requires the parent row.
        var restoredSessionIds: [String] = []
        struct SessionRecord: Codable {
            let session: ChatSession
            let memoryEnabled: Bool
            let modelBinding: String?
        }
        let sessionRecords = readJSONL(dataDir, base: "sessions", as: SessionRecord.self)
        // [FEAT-261105-15] What the package holds per chat, for "replace".
        var packageMessageIds: [String: [String]] = [:]
        var packageMarkerIds: [String: [String]] = [:]
        if options.perItem.values.contains(.replace) {
            for r in readJSONL(dataDir, base: "messages", as: BackupMessageRecord.self) {
                packageMessageIds[r.message.sessionId, default: []].append(r.message.id)
            }
            for m in readJSONL(dataDir, base: "compact_markers", as: CompactMarker.self) {
                packageMarkerIds[m.sessionId, default: []].append(m.id)
            }
        }

        // [FIX-261105-10] Per-chat modes (keep_both.md §1-2). Decided for every
        // record before any row is written, so a kept-both child can point at
        // its kept-both parent's new id.
        //   untouched: package session ids whose rows, messages, markers and
        //     files this run must not write (skip, or a running session whose
        //     mode is not merge).
        //   copyIds: package session id S -> the copy's new id N, for keep_both
        //     of a session that exists locally. keep_both of an absent session
        //     is a plain insert (merge).
        var untouched = Set<String>()
        // [FIX-261106-05] Chats left alone because they were running.
        var running = Set<String>()
        var copyIds: [String: String] = [:]
        // [FEAT-261105-15] Chats to replace that exist here: cleared below,
        // just before their package rows are written.
        var replaceIds = Set<String>()
        // [M7] The updatedAt a replaced chat was written with; its messages get it too.
        var replacedAt: [String: Date] = [:]
        for rec in sessionRecords {
            let sid = rec.session.id
            let mode = options.perItem[sid] ?? .merge
            guard mode != .merge else { continue }
            if mode == .replace {
                if store.isSessionRunning(sid) { untouched.insert(sid); running.insert(sid) }
                else if await store.sessionExists(id: sid) { replaceIds.insert(sid) }
                continue
            }
            // [FEAT-261105-15 edge cases B1] A handoff's keep_both of a chat
            // running here writes only a copy under a new id, so the run is
            // not touched and the copy may be written.
            let copyOfRunning = mode == .keepBoth && options.keepBothOrigin != nil
            if mode == .skip || (store.isSessionRunning(sid) && !copyOfRunning) {
                untouched.insert(sid)
                if mode != .skip { running.insert(sid) }
                continue
            }
            if await store.sessionExists(id: sid) { copyIds[sid] = UUID().uuidString }
        }
        // [FEAT-261105-15 edge cases M6] A handoff copy takes its sub-agent
        // chats with it: each one below a copied chat gets a new id too, and
        // points at the copy (keepBothCopy maps parentSessionId through copyIds).
        if options.keepBothOrigin != nil, !copyIds.isEmpty {
            var changed = true
            while changed {
                changed = false
                for rec in sessionRecords where copyIds[rec.session.id] == nil && !untouched.contains(rec.session.id) {
                    if let parent = rec.session.parentSessionId, copyIds[parent] != nil {
                        copyIds[rec.session.id] = UUID().uuidString
                        changed = true
                    }
                }
            }
        }
        // Old child id -> copy id, for `child_session_id` in the parents' tool calls.
        let childCopyIds = copyIds

        for rec in sessionRecords {
            let sid = rec.session.id
            // Refuse rather than silently skip: a running agent loop owns its
            // message list, and writing under it would scramble sort_order.
            if untouched.contains(sid) || (copyIds[sid] == nil && store.isSessionRunning(sid)) {
                // [FIX-261105-10] Started running since the decision above: no
                // copy, and nothing of it may land under the unused new id.
                if copyIds.removeValue(forKey: sid) != nil { untouched.insert(sid) }
                // [FIX-261106-05] A running chat was not "already up to date".
                if running.contains(sid) || store.isSessionRunning(sid) { report.skippedRunning += 1 }
                else { report.skipped += 1 }
                continue
            }
            if let newId = copyIds[sid] {
                var copy = Self.keepBothCopy(of: rec.session, newId: newId, copyIds: copyIds)
                if let origin = options.keepBothOrigin {
                    let title = rec.session.title ?? AppLocalized("Untitled")
                    let device = origin.deviceName
                    copy.title = AppLocalized("\(title) (from \(device))", comment: "Handoff: name of an item kept as a second copy")
                    copy.lineage = SessionLineage.handoff(sourceSessionId: sid, originDeviceFp: origin.deviceFp,
                                                          forkPointMessageId: origin.forkPoints[sid])
                }
                let outcome = await store.restoreSession(copy, memoryEnabled: rec.memoryEnabled,
                                                         modelBinding: rec.modelBinding)
                guard case .inserted = outcome else {
                    // A fresh UUID cannot collide; anything else is a failure
                    // of the write, and the copy's rows must not dangle.
                    logger.error("[Restore] keep_both: copy of \(sid.prefix(8)) not inserted (\(outcome))")
                    copyIds[sid] = nil
                    untouched.insert(sid)
                    report.skipped += 1
                    continue
                }
                report.imported += 1
                report.keptBoth.append(KeptBoth(id: sid, newId: newId))
                restoredSessionIds.append(newId)
                logger.info("[Restore] keep_both: \(sid.prefix(8)) restored as \(newId.prefix(8))")
                continue
            }
            var session = rec.session
            if replaceIds.contains(sid) {
                let localUpdated = await store.getSession(sid)?.updatedAt ?? session.updatedAt
                // [FEAT-261105-15 edge cases M7] Ahead of both copies and of now,
                // so an older state still in iCloud cannot win LWW and roll it back.
                session.updatedAt = max(Date(), localUpdated.addingTimeInterval(1), session.updatedAt.addingTimeInterval(1))
                replacedAt[sid] = session.updatedAt
                let keepMessages = Set(packageMessageIds[sid] ?? [])
                let keepMarkers = Set(packageMarkerIds[sid] ?? [])
                let dropped = await store.handoffClearForReplace(sessionId: sid, keepMessageIds: keepMessages,
                                                                  keepMarkerIds: keepMarkers)
                logger.info("[Restore] replace: \(sid.prefix(8)) cleared, \(dropped) local-only message(s) deleted")
            }
            await store.clearRestoreTombstone(sessionId: sid)
            let outcome = await store.restoreSession(session,
                                                     memoryEnabled: rec.memoryEnabled,
                                                     modelBinding: rec.modelBinding)
            switch outcome {
            case .inserted: report.imported += 1; restoredSessionIds.append(sid)
            case .updated: report.updated += 1; restoredSessionIds.append(sid)
            case .skippedLocalNewer: report.skipped += 1; restoredSessionIds.append(sid)
            case .skippedNoParent: report.skipped += 1
            }
        }

        // [FIX-261105-09] createdAtMs when the package has it: whole-second
        // createdAt alone makes a same-second turn tie on open.
        // [FIX-261105-10] Per kept-both session: package message id -> copy's id.
        var copyMessageIds: [String: [String: String]] = [:]
        for record in readJSONL(dataDir, base: "messages", as: BackupMessageRecord.self) {
            let msg = record.message
            let createdAt = record.createdAt
            if untouched.contains(msg.sessionId) { continue }
            let copyId = copyIds[msg.sessionId]
            let messageId = copyId == nil ? msg.id : UUID().uuidString
            var parts = copyId.map { Self.rewriteMediaPaths(msg.parts, from: msg.sessionId, to: $0) } ?? msg.parts
            if copyId != nil, options.keepBothOrigin != nil {
                parts = Self.rewriteChildSessionRefs(parts, childCopyIds)
            }
            guard let partsJson = encodeParts(parts) else {
                report.unreadable += 1
                continue
            }
            if copyId != nil { copyMessageIds[msg.sessionId, default: [:]][msg.id] = messageId }
            let outcome = await store.restoreMessage(
                id: messageId, sessionId: copyId ?? msg.sessionId, role: msg.role.rawValue,
                partsJson: partsJson, createdAt: createdAt,
                // [FIX-261105-10] A copy's usage is marked copied, as Duplicate's
                // is, so the Usage page does not count the same tokens twice.
                tokenUsageJson: encodeTokenUsage(copyId == nil ? msg.tokenUsage
                                                 : msg.tokenUsage.map(StoredTokenUsage.markedCopied)),
                sortOrder: msg.sortOrder,
                reasoningContent: msg.reasoningContent,
                streamInterruptCount: msg.streamInterruptCount,
                updatedAt: replacedAt[msg.sessionId] ?? createdAt,
                // [T-token-attribution-snapshot] RawMessage decodes these
                // straight from the package; nil for older packages.
                modelId: msg.modelId, modelDisplayName: msg.modelDisplayName,
                providerType: msg.providerType,
                providerInstanceId: msg.providerInstanceId,
                sentTime: msg.sentTime)
            switch outcome {
            case .inserted: report.imported += 1
            case .updated: report.updated += 1
            case .skippedLocalNewer, .skippedNoParent: report.skipped += 1
            }
        }

        for packaged in readJSONL(dataDir, base: "compact_markers", as: CompactMarker.self) {
            if untouched.contains(packaged.sessionId) { continue }
            var marker = packaged
            if let copyId = copyIds[packaged.sessionId] {
                // [FIX-261105-10] Dropped when an id field does not resolve,
                // the same rule SessionForkManager.duplicateSession applies.
                guard let copy = Self.keepBothMarker(packaged, newSessionId: copyId,
                                                     messageIds: copyMessageIds[packaged.sessionId] ?? [:]) else {
                    logger.warning("[Restore] keep_both: marker \(packaged.id.prefix(8)) dropped, a message id does not resolve")
                    report.skipped += 1
                    continue
                }
                marker = copy
            }
            switch await store.restoreCompactMarker(marker) {
            case .inserted: report.imported += 1
            case .updated: report.updated += 1
            case .skippedLocalNewer, .skippedNoParent: report.skipped += 1
            }
        }

        // Session file trees: rebuild <sid>/ wholesale (§8.3).
        let keptBefore = options.localNewer?.kept ?? 0
        let files = try restoreFileTree(
            root: root, fileIndex: fileIndex, category: .chats, localNewer: options.localNewer,
            destinationFor: { path in
                // "chats/<sid>/<rel…>" → Library/MinisChat/minis/<sid>/<rel…>
                let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
                guard parts.count >= 3, parts[0] == "chats" else { return nil }
                // [FIX-261105-10] A skipped chat's files are not written; a
                // kept-both chat's files go under the copy's directory, and
                // the local session's directory is not touched.
                guard !untouched.contains(parts[1]) else { return nil }
                return AIChatViewModel.minisPersistentBase
                    .appendingPathComponent(copyIds[parts[1]] ?? parts[1], isDirectory: true)
                    .appendingPathComponent(parts[2])
            })
        report.filesWritten = files.written
        report.keptNewerLocal += (options.localNewer?.kept ?? 0) - keptBefore
        report.bytesWritten = files.bytes
        report.missingBlobs = files.missingBlobs
        Self.recordRejected(files.rejected, into: &report)
        report.directoriesCreated += files.directories

        // §8.3: restored rows go through NORMAL dirty marking so the local sync
        // engine re-uploads them under this device's identity. They carry no
        // inbound sync state, and nothing here writes sync_pushed_records.
        for sid in restoredSessionIds {
            await store.markDirty(recordType: "Session", recordId: sid)
        }
        return report
    }

    // MARK: - Keep both (FIX-261105-10)

    /// The kept-both copy of a package session (keep_both.md §2.2): new id,
    /// suffixed title, keep_both lineage, parent remapped when the parent is
    /// also copied in this run; everything else from the package.
    static func keepBothCopy(of session: ChatSession, newId: String,
                             copyIds: [String: String]) -> ChatSession {
        ChatSession(
            id: newId,
            title: keepBothTitle(session.title),
            category: session.category,
            modelId: session.modelId,
            createdAt: session.createdAt,
            updatedAt: session.updatedAt,
            source: session.source,
            pinnedAt: session.pinnedAt,
            folderId: session.folderId,
            folderSource: session.folderSource,
            parentSessionId: session.parentSessionId.map { copyIds[$0] ?? $0 },
            parentToolUseId: session.parentToolUseId,
            lineage: SessionLineage.keepBoth(sourceSessionId: session.id))
    }

    /// "Trip" -> "Trip (from backup)" / "Trip（来自备份）". Reuses the
    /// "%@ (from backup)" catalog key the provider-group restore already
    /// translates. A nil title takes the app's untitled title.
    static func keepBothTitle(_ title: String?) -> String {
        let base = title ?? AppLocalized("Untitled")
        return AppLocalized("\(base) (from backup)")
    }

    /// Parts with every media path under `S/` moved to `N/` (keep_both.md
    /// §2.3): a part's mediaRef, a tool result's mediaRef and its snapshot's
    /// mediaRef. Other paths, text and tool-use input are kept as they are.
    static func rewriteMediaPaths(_ parts: [ContentPart], from oldId: String, to newId: String) -> [ContentPart] {
        let prefix = oldId + "/"
        func moved(_ ref: MediaRef?) -> MediaRef? {
            guard let ref, ref.relativePath.hasPrefix(prefix) else { return ref }
            return MediaRef(id: ref.id, relativePath: newId + "/" + ref.relativePath.dropFirst(prefix.count),
                            mimeType: ref.mimeType, originalFileName: ref.originalFileName,
                            linuxPath: ref.linuxPath)
        }
        return parts.map { part in
            switch part {
            case .mediaRef(let ref):
                return .mediaRef(moved(ref)!)
            case .toolResult(let r):
                let snapshot = r.snapshot.map {
                    ToolSnapshot(type: $0.type, text: $0.text, mediaRef: moved($0.mediaRef), duration: $0.duration)
                }
                return .toolResult(ToolResult(toolUseId: r.toolUseId, output: r.output, success: r.success,
                                              mediaRef: moved(r.mediaRef), snapshot: snapshot,
                                              pageURL: r.pageURL, status: r.status))
            case .text, .toolUse:
                return part
            }
        }
    }

    /// [FEAT-261105-15 edge cases M6] `child_session_id` references to copied
    /// sub-agent chats, in tool input and tool output (JSON and prose forms).
    static func rewriteChildSessionRefs(_ parts: [ContentPart], _ map: [String: String]) -> [ContentPart] {
        guard !map.isEmpty else { return parts }
        func rewrite(_ s: String) -> String {
            guard s.contains("child_session_id") else { return s }
            var out = s
            for (old, new) in map {
                let pattern = #"(child_session_id[\\"\s:=]{1,6})"# + NSRegularExpression.escapedPattern(for: old) + #"(?![\w-])"#
                guard let rx = try? NSRegularExpression(pattern: pattern) else { continue }
                out = rx.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                  withTemplate: "$1" + NSRegularExpression.escapedTemplate(for: new))
            }
            return out
        }
        return parts.map { part in
            switch part {
            case .toolUse(let u):
                return .toolUse(ToolUse(toolUseId: u.toolUseId, name: u.name, input: rewrite(u.input),
                                        description: u.description, thoughtSignature: u.thoughtSignature))
            case .toolResult(let r):
                return .toolResult(ToolResult(toolUseId: r.toolUseId, output: rewrite(r.output), success: r.success,
                                              mediaRef: r.mediaRef, snapshot: r.snapshot, pageURL: r.pageURL, status: r.status))
            default:
                return part
            }
        }
    }

    /// A package marker moved onto the copy: new id, the copy's session id,
    /// message-id fields mapped through `messageIds`. nil when a non-nil id
    /// field does not resolve.
    static func keepBothMarker(_ marker: CompactMarker, newSessionId: String,
                               messageIds: [String: String]) -> CompactMarker? {
        func map(_ id: String?) -> (ok: Bool, value: String?) {
            guard let id else { return (true, nil) }
            guard let mapped = messageIds[id] else { return (false, nil) }
            return (true, mapped)
        }
        let firstKept = map(marker.firstKeptMessageId)
        let lastCompacted = map(marker.lastCompactedMessageId)
        let boundary = map(marker.boundaryMessageId)
        guard firstKept.ok, lastCompacted.ok, boundary.ok else { return nil }
        // sort_order is preserved by the restore, so the legacy sort-order
        // fields stay valid as they are.
        return CompactMarker(
            id: UUID().uuidString, sessionId: newSessionId, summary: marker.summary,
            firstKeptSortOrder: marker.firstKeptSortOrder, compactedCount: marker.compactedCount,
            createdAt: marker.createdAt, uiBoundarySortOrder: marker.uiBoundarySortOrder,
            boundaryMessageId: boundary.value, firstKeptMessageId: firstKept.value,
            lastCompactedMessageId: lastCompacted.value, version: marker.version)
    }

    // MARK: - Shared files

    private func importSharedFiles(root: URL, fileIndex: [BackupFileIndexEntry], localNewer: BackupLocalNewerPolicy?) throws
        -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.sharedFiles.rawValue)
        let base = AIChatViewModel.minisSharedPersistentDir
        let keptBefore = localNewer?.kept ?? 0
        let files = try restoreFileTree(
            root: root, fileIndex: fileIndex, category: .sharedFiles, localNewer: localNewer,
            destinationFor: { path in
                guard path.hasPrefix("shared/") else { return nil }
                return base.appendingPathComponent(String(path.dropFirst("shared/".count)))
            })
        report.filesWritten = files.written
        report.keptNewerLocal += (localNewer?.kept ?? 0) - keptBefore
        report.bytesWritten = files.bytes
        report.missingBlobs = files.missingBlobs
        Self.recordRejected(files.rejected, into: &report)
        report.directoriesCreated += files.directories
        // Per §3.2 no meta.db write is needed: every mount re-walks this
        // directory and re-registers rows, so the guest sees the files after the
        // next boot.
        return report
    }

    // MARK: - Skills

    private func importSkills(root: URL, fileIndex: [BackupFileIndexEntry], localNewer: BackupLocalNewerPolicy?) async throws
        -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.skills.rawValue)
        let dataDir = root.appendingPathComponent("data", isDirectory: true)

        struct SkillRecord: Codable {
            let id: String, name: String, description: String, version: String
            let isEnabled: Bool, installedAt: Date, updatedAt: Date, body: String
            let sourceURL: String?
        }
        for rec in readJSONL(dataDir, base: "skills", as: SkillRecord.self) {
            // importSkillFromSync preserves the id and applies its own LWW,
            // which is exactly Merge semantics; it also skips markDirty, so the
            // rescan below stages the changes instead.
            // [T-skill-restore-untitled] Pass the name the backup recorded.
            // It is only consulted if parsing rec.body fails to yield one —
            // a skill whose SKILL.md has malformed frontmatter would otherwise
            // restore as "Untitled Skill" despite the backup knowing better.
            let applied = await MainActor.run {
                SkillStore.shared.importSkillFromSync(
                    skillId: rec.id, content: rec.body, source: .file,
                    isEnabled: rec.isEnabled, installedAt: rec.installedAt,
                    updatedAt: rec.updatedAt, fallbackName: rec.name)
            }
            if applied { report.imported += 1 } else { report.skipped += 1 }
        }

        let keptBefore = localNewer?.kept ?? 0
        let files = try restoreFileTree(
            root: root, fileIndex: fileIndex, category: .skills, localNewer: localNewer,
            destinationFor: { path in
                let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
                guard parts.count >= 3, parts[0] == "skills" else { return nil }
                return AIChatViewModel.minisSkillsPersistentDir
                    .appendingPathComponent(parts[1], isDirectory: true)
                    .appendingPathComponent(parts[2])
            })
        report.filesWritten = files.written
        report.keptNewerLocal += (localNewer?.kept ?? 0) - keptBefore
        report.bytesWritten = files.bytes
        report.missingBlobs = files.missingBlobs
        Self.recordRejected(files.rejected, into: &report)
        report.directoriesCreated += files.directories

        // [T-ios-skill-backup-fakefs] Make the restored bundled files visible
        // to the guest NOW. restoreFileTree only copies blobs into the App
        // Group directory; unlike SKILL.md (importSkillFromSync → syncToRootfs
        // → ensureFakefsMetadata) nothing above registered these paths in
        // iSH's meta.db. Shared Files can skip that because every mount
        // re-walks its directory (see importSharedFiles) — but a skill's
        // scripts have to run right after the restore, not after the next
        // cold start. Same per-file registration importFromArchive and the
        // GitHub importer do, batched per skill directory; idempotent, so
        // skills whose files already had rows are unaffected.
        if files.written > 0 {
            let restoredSkillIds = Set(fileIndex.lazy
                .filter { $0.category == BackupCategory.skills.rawValue }
                .compactMap { entry -> String? in
                    let parts = entry.path.split(separator: "/", maxSplits: 2).map(String.init)
                    guard parts.count >= 3, parts[0] == "skills" else { return nil }
                    return parts[1]
                })
            var registered = 0
            for skillId in restoredSkillIds.sorted() {
                let hostDir = AIChatViewModel.minisSkillsPersistentDir
                    .appendingPathComponent(skillId, isDirectory: true)
                guard FileManager.default.fileExists(atPath: hostDir.path) else { continue }
                registered += await ISHExecutionCoordinator.shared.registerFakefsMetadataRecursively(
                    for: hostDir,
                    linuxPrefix: "\(AIChatViewModel.minisSkillsLinuxDir)/\(skillId)")
            }
            logger.info("[Backup] skills: registered \(registered) meta.db entries for \(restoredSkillIds.count) restored skill dir(s)")

            // [FIX-261029-11] The rows above are plain 0644 files; give each
            // file the permission bits the backup recorded, so scripts run as
            // `./run.sh` again. A package from before modes were recorded has
            // none: a file starting with "#!" is taken as executable.
            var modes: [String: Int] = [:]
            var guessed = 0
            for entry in fileIndex where entry.category == BackupCategory.skills.rawValue
                && entry.skipped == nil && entry.sha256 != nil {
                let parts = entry.path.split(separator: "/", maxSplits: 2).map(String.init)
                guard parts.count >= 3, parts[0] == "skills" else { continue }
                let host = AIChatViewModel.minisSkillsPersistentDir
                    .appendingPathComponent(parts[1], isDirectory: true)
                    .appendingPathComponent(parts[2])
                var mode = entry.mode
                if mode == nil, let m = BackupGuestModes.shebangMode(of: host) {
                    mode = m
                    guessed += 1
                }
                guard let mode else { continue }
                modes["\(AIChatViewModel.minisSkillsLinuxDir)/\(parts[1])/\(parts[2])"] = mode
                if mode & 0o111 != 0 {
                    try? FileManager.default.setAttributes([.posixPermissions: mode & 0o777],
                                                           ofItemAtPath: host.path)
                }
            }
            let moded = BackupGuestModes.apply(
                metaDB: AppDirectories.documents.appendingPathComponent("alpine-rootfs/meta.db"),
                modes: modes)
            logger.info("[Backup] skills: permission bits set on \(moded) of \(modes.count) file(s) (\(guessed) guessed from #!)")

            // [T-android-backup-skills-to-ios] An Android backup carries its
            // skills only as the `skills/<id>/…` file tree - no
            // data/skills.jsonl rows for the loop above - so the restored
            // SKILL.md files sat on disk unknown to SkillStore until the next
            // cold start's discoverNewSkillsOnDisk. A user who opened Skills
            // right after restoring found them all gone (Open Minis, 10-18).
            // Rescan now: it registers every new skill dir and marks it for
            // sync, exactly as a shell-created skill is picked up.
            let discovered = await MainActor.run { () -> Int in
                let before = Set(SkillStore.shared.skills.map(\.id))
                SkillStore.shared.rescanAndMarkChangedSkillsDirty()
                return Set(SkillStore.shared.skills.map(\.id)).subtracting(before).count
            }
            report.imported += discovered
            logger.info("[Backup] skills: rescan registered \(discovered) skill(s) restored as files only")
        }
        return report
    }

    // MARK: - Memory & Soul

    private func importMemory(root: URL, policy: BackupLocalNewerPolicy?) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.memory.rawValue)
        let fm = FileManager.default
        let src = root.appendingPathComponent("data/memory", isDirectory: true)
        guard fm.fileExists(atPath: src.path) else { return report }
        let dst = AIChatViewModel.minisMemoryPersistentDir
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)

        // [T-soul-icon-sidecar] Mirror the exporter: the icon sidecar is not a
        // .md file but must restore with the persona it belongs to.
        for name in (try? fm.contentsOfDirectory(atPath: src.path)) ?? []
        where name.hasSuffix(".md") || name == SoulIconImage.sidecarName {
            let from = src.appendingPathComponent(name)
            let to = dst.appendingPathComponent(name)

            // Identical content is a skip, not an import.
            //
            // mtime cannot decide this: ZIP timestamps have 2-second
            // resolution and extraction does not preserve the original mtime
            // at all, so the package copy's date is meaningless. Restoring a
            // package onto the device that produced it was reporting all five
            // memory files as freshly "imported" — a report the user would
            // read as "5 files changed" when nothing did. These files are
            // small (a few KB), so hashing them is cheap and exact.
            if let localData = try? Data(contentsOf: to),
               let pkgData = try? Data(contentsOf: from),
               localData == pkgData {
                report.skipped += 1
                continue
            }
            // [FIX-261106-05] "Only replaced when the backup's copy is newer":
            // a file edited here after the backup was taken stays (a handoff
            // import passes no policy and replaces as the user chose).
            if let policy, policy.keeps(existing: to, incoming: from) {
                report.keptNewerLocal += 1
                logger.info("[Restore] memory: kept \(name), changed here after the backup")
                continue
            }
            try? fm.removeItem(at: to)
            do {
                try fm.copyItem(at: from, to: to)
                report.imported += 1
            } catch {
                report.unreadable += 1
            }
        }

        // SOUL.md is cached in memory; a raw file write leaves that cache stale
        // until something else refreshes it.
        SoulDiag.log("backup import (memory): imported=\(report.imported) skipped=\(report.skipped) unreadable=\(report.unreadable); refreshing the cache")
        await MainActor.run { SoulStore.refreshCache(source: "backupImport") }
        return report
    }

    // MARK: - Providers

    /// Why a package's provider_config.json did not decode, in words a log
    /// reader can act on: the error kind, the key and its path, e.g.
    /// `keyNotFound 'isEnabled' at instances[0]`.
    struct ProviderConfigDecodeFailure: Error, CustomStringConvertible {
        let description: String

        init(_ error: Error) {
            guard let e = error as? DecodingError else {
                description = String(describing: error)
                return
            }
            func path(_ keys: [CodingKey]) -> String {
                let joined = keys.map { k in k.intValue.map { "[\($0)]" } ?? ".\(k.stringValue)" }.joined()
                return joined.isEmpty ? "the top level" : String(joined.drop(while: { $0 == "." }))
            }
            switch e {
            case .keyNotFound(let key, let ctx):
                description = "keyNotFound '\(key.stringValue)' at \(path(ctx.codingPath))"
            case .typeMismatch(let type, let ctx):
                description = "typeMismatch (expected \(type)) at \(path(ctx.codingPath)): \(ctx.debugDescription)"
            case .valueNotFound(let type, let ctx):
                description = "valueNotFound (expected \(type)) at \(path(ctx.codingPath)): \(ctx.debugDescription)"
            case .dataCorrupted(let ctx):
                description = "dataCorrupted at \(path(ctx.codingPath)): \(ctx.debugDescription)"
            @unknown default:
                description = String(describing: e)
            }
        }
    }

    /// Decode a package's data/provider_config.json with the backup's date
    /// coding, keeping the reason when it fails.
    static func decodePackageProviderConfig(_ data: Data) -> Result<ProviderConfig, ProviderConfigDecodeFailure> {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return .success(try decoder.decode(ProviderConfig.self, from: data))
        } catch {
            return .failure(ProviderConfigDecodeFailure(error))
        }
    }

    private func importProviders(root: URL) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.providers.rawValue)
        let url = root.appendingPathComponent("data/provider_config.json")
        guard let data = try? Data(contentsOf: url) else { return report }
        // [T-b01-xplat-decode] Was `try?`: the page said "Unreadable 1" while
        // the log and the result's warnings said nothing, so an Android
        // package that failed on one missing key looked like a corrupt file.
        let config: ProviderConfig
        switch Self.decodePackageProviderConfig(data) {
        case .success(let decoded):
            config = decoded
        case .failure(let failure):
            logger.error("[Restore] providers: data/provider_config.json (\(data.count) bytes) could not be decoded: \(failure)")
            report.unreadable += 1
            report.warnings.append("providers: data/provider_config.json could not be read - \(failure)")
            return report
        }
        // [T-ios-backup-provider-merge] Never a whole-config replace: that
        // deleted every provider / group / binding the backup did not carry,
        // while the restore confirmation promises nothing is deleted.
        //
        // [T-b01-restore-merge] One restore-only merge for iOS 16 and 17+
        // (mergeProviderConfigForBackup, rules in BackupProviderMerge). The
        // restore used to borrow the iCloud sync merger on 17+, which by
        // design ignores another device's non-custom model entries - so a
        // restore onto a new device brought back providers with an empty model
        // list and empty groups - and only applied a model's parameters when
        // the backup's userModifiedAt was newer; same-named groups were renamed
        // "X (from backup)" first. iOS 16 ran a third, local-wins merge. The
        // backup is the user's explicit intent, so it now wins: every model
        // entry comes back with its parameters, same-id and same-name groups
        // take the backup's content, and local-only items still stay.
        let outcome = await MainActor.run { Self.mergeProviderConfigForBackup(config) }

        // [T-backup-thinking-rules] AFTER the instance merge, never before: a
        // rule's `instance_id` points at a ProviderInstance, so importing rules
        // first would attach them to instances that do not exist yet and they
        // would resolve to nothing, silently.
        //
        // Absent in packages written by older builds — that is not an error,
        // the file simply isn't there and `readJSONL` returns [].
        let rules = readJSONL(root.appendingPathComponent("data", isDirectory: true),
                              base: "thinking_rules", as: BackupThinkingRuleRecord.self)
        if !rules.isEmpty {
            let outcome = await Self.importThinkingRules(rules)
            report.imported += outcome.written
            report.skipped += outcome.skipped
        }

        // [T-subagent-own-store] Also after the instance merge: a definition's
        // modelGroupId points at a model group that the merge above may have
        // just restored. Absent in packages written before sub agents moved out
        // of provider_config.json — readJSONL returns [] and that is not an error.
        //
        // [T-b01-restore-merge] A backup group merged into a same-named local
        // group keeps the local id, so the package's definitions pinned to the
        // backup's id are pointed at it first. This device's own definitions
        // already name the local id and are left alone.
        let agents = BackupProviderMerge.rewriteSubAgents(
            readJSONL(root.appendingPathComponent("data", isDirectory: true),
                      base: "sub_agents", as: BackupSubAgentRecord.self),
            outcome.groupIdRewrites)
        if !agents.isEmpty {
            let outcome = await Self.importSubAgents(agents)
            report.imported += outcome.written
            report.skipped += outcome.skipped
        }

        // §3.3: credentials belong to this category and restore with it.
        // Absent for a "share copy" package, which is why nil is not an error.
        let creds = await MainActor.run(body: { BackupSecretsImporter.restore(from: root) })
        if let creds {
            report.credentialsRestored = creds.providersRestored
            report.credentialsKept = creds.providersSkippedExisting
                + creds.envVarsSkippedExisting + creds.mcpOAuthSkippedExisting
        }

        // [T-b01-restore-counts] Count what the restore really changed, after
        // the credentials so a key written over a different one counts.
        // [T-backup-provider-false-updated] (93cad55ae) still holds: an
        // instance the backup matched exactly is "Already up to date", never
        // "Updated". What B01 broke the other way: present instances now take
        // the backup's content, and counting every one of them as skipped made
        // a restore that put back a deleted group, a model's parameters and a
        // key read as all up to date.
        let counts = BackupProviderMerge.counts(outcome,
                                                packageInstanceIds: config.instances.map(\.id),
                                                credentialsWritten: creds?.providerIdsWritten ?? [])
        report.imported += counts.imported
        report.updated += counts.updated
        report.skipped += counts.skipped
        logger.info("[Restore] providers counted: instances new=\(outcome.instancesAdded.count) changed=\(counts.updated - outcome.groupsChanged) upToDate=\(counts.skipped) credentialsWritten=\(creds?.providerIdsWritten.count ?? 0) groups new=\(outcome.groupsAdded) changed=\(outcome.groupsChanged) (mergedByName=\(outcome.groupIdRewrites.count))")
        return report
    }

    /// [T-b01-restore-merge] The restore's provider merge (iOS 16 and 17+).
    ///
    /// Applies `BackupProviderMerge.merge` to the live config through the same
    /// save path a local edit takes, and keeps the two things
    /// [T-backup-restore-tombstone] (4fd6c74d0) added to the restore:
    ///   * tombstones of everything the package carries are cleared (inside
    ///     the merge), and the package's own tombstones are never applied;
    ///   * per-record v3 upserts are emitted for what changed
    ///     (`markRestoredRecordsDirty(prior:)`), so a restored group / entry /
    ///     instance reaches the user's other devices like a local edit.
    /// `applyConfig` rather than `applyMergedConfigFromSync`: the latter may
    /// defer the apply while the UI is busy, and the restore reads the result
    /// back immediately to report it.
    @MainActor
    @discardableResult
    static func mergeProviderConfigForBackup(_ backup: ProviderConfig) -> BackupProviderMerge.Outcome {
        let store = ProviderConfigStore.shared
        let prior = store.config
        let outcome = BackupProviderMerge.merge(local: prior, backup: backup, now: Date())
        store.applyConfig(outcome.config, orderReason: "restore-merge")
        Task {
            await ChatStore.shared.markDirty(recordType: "ProviderConfig", recordId: "provider-config")
            await store.markRestoredRecordsDirty(prior: prior)
        }
        logger.info("[Restore] provider merge: instances=\(outcome.config.instances.count) (changed \(outcome.instancesChanged.count)) entries=\(outcome.config.modelEntries.count) (added \(outcome.entriesAdded), updated \(outcome.entriesUpdated)) groups=\(outcome.config.modelGroups.count) mergedByName=\(outcome.groupIdRewrites.count)")
        return outcome
    }

    /// [T-subagent-own-store] Merge restored sub agents into SubAgentStore.
    ///
    /// Delegates to `SubAgentRoster.merge`, the same function the iCloud
    /// hydrator uses, rather than writing a second merge. That gives the
    /// restore the same properties for free:
    ///   * a LOCAL definition with a newer `updatedAt` wins, so restoring an
    ///     older package cannot roll back an agent edited since;
    ///   * a package agent whose NAME collides with a local one collapses
    ///     deterministically instead of producing two entries the model cannot
    ///     tell apart;
    ///   * `normalize` still bounds the count and keeps the built-in first.
    ///
    /// Nothing is deleted — merge is a union, which is what the restore
    /// confirmation promises.
    @MainActor
    private static func importSubAgents(
        _ agents: [BackupSubAgentRecord]
    ) async -> (written: Int, skipped: Int) {
        let store = SubAgentStore.shared
        let before = store.subAgents
        let incoming = agents.map { r in
            SubAgentDefinition(
                id: r.id,
                name: r.name,
                description: r.subAgentDescription,
                instructions: r.instructions,
                modelGroupId: r.modelGroupId,
                // [T-subagent-thinking-override] Absent in a package written
                // before the field existed → nil → "not set".
                thinkingLevelOverride: r.thinkingLevelOverride
                    .flatMap { ThinkingLevel.parse($0) },  // Android writes "HIGH"
                isBuiltIn: false,
                sortOrder: r.sortOrder,
                updatedAt: r.updatedAt
            )
        }
        let merged = SubAgentRoster.merge(local: before, remote: incoming) {
            logger.info("[Restore] sub agents: \($0)")
        }
        let beforeIds = Set(before.map(\.id))
        let written = merged.filter { !beforeIds.contains($0.id) }.count
        let skipped = max(0, agents.count - written)
        if merged != before {
            store.applyMergedFromSync(merged)
            // Push the restored roster to this device's peers, the same way a
            // local edit would.
            store.markAllDirty()
        }
        logger.info("[Restore] sub agents: \(written) applied, \(skipped) skipped (local newer or unchanged)")
        return (written, skipped)
    }

    /// [T-backup-thinking-rules] Merge restored thinking rules into the
    /// provider DB.
    ///
    /// Deliberately delegates to `upsertThinkingRuleFromInbound`, the same call
    /// the iCloud sync hydrator uses, rather than writing a second merge:
    ///   * conflict is resolved by id (`ON CONFLICT(id) DO UPDATE`);
    ///   * a LOCAL row with an equal-or-newer `updated_at` wins, so restoring
    ///     an older package cannot roll back a rule edited since;
    ///   * it hard-codes `is_builtin = 0`, so nothing arriving from a package
    ///     can ever masquerade as a built-in rule.
    ///
    /// Returns (written, skipped) so the caller reports what actually changed
    /// rather than counting every record in the file as an import — the same
    /// distinction [T-backup-provider-false-updated] restored for instances.
    @MainActor
    private static func importThinkingRules(
        _ rules: [BackupThinkingRuleRecord]
    ) async -> (written: Int, skipped: Int) {
        guard let db = ProviderConfigStore.shared.db else { return (0, 0) }
        var written = 0
        var skipped = 0
        for r in rules {
            let applied = await db.upsertThinkingRuleFromInbound(
                id: r.id,
                instanceId: r.instanceId,
                sortOrder: r.sortOrder,
                scopeKind: r.scopeKind,
                scopePattern: r.scopePattern,
                wireFormatJson: r.wireFormatJson,
                echoField: r.echoField,
                echoTiming: r.echoTiming,
                label: r.label,
                createdAt: r.createdAt.timeIntervalSince1970,
                updatedAt: r.updatedAt.timeIntervalSince1970
            )
            if applied { written += 1 } else { skipped += 1 }
        }
        // The resolver reads rules through a process-wide cache, so a restore
        // that only touched SQLite would not affect the next request until the
        // app restarted.
        await ProviderConfigStore.shared.reloadThinkingRuleCache()
        logger.info("[Restore] thinking rules: \(written) applied, \(skipped) skipped (local newer or unchanged)")
        return (written, skipped)
    }

    /// Union-by-id provider merge for iOS 16, where `CloudSyncEngine` (iOS 17+,
    /// CloudKit-backed) is unavailable.
    ///
    /// Deliberately conservative and additive: local wins for anything already
    /// present, backup-only items are appended, and every per-device pointer
    /// field is left alone. It does NOT reimplement the sync merger's
    /// Suffix restored model groups whose name is already taken locally.
    ///
    /// Returns the config unchanged when there is no collision — the suffix is
    /// a disambiguator, not a label for "this came from a backup", so a group
    /// that lands on a device without a same-named one keeps its original
    /// name. A group already present BY ID is skipped too: that is the same
    /// group coming home, not a duplicate.
    @MainActor
    static func disambiguateGroupNames(_ remote: ProviderConfig) -> ProviderConfig {
        let local = ProviderConfigStore.shared.config
        let localIds = Set(local.modelGroups.map(\.id))
        var takenNames = Set(local.modelGroups.map(\.name))
        guard !takenNames.isEmpty else { return remote }

        var copy = remote
        var renamed = 0
        for i in copy.modelGroups.indices {
            let group = copy.modelGroups[i]
            // Same id => the very same group, which merge will skip entirely.
            guard !localIds.contains(group.id) else { continue }
            guard takenNames.contains(group.name) else {
                takenNames.insert(group.name)
                continue
            }
            let base = AppLocalized("\(group.name) (from backup)")
            var candidate = base
            var n = 2
            while takenNames.contains(candidate) {
                candidate = "\(base) \(n)"
                n += 1
            }
            copy.modelGroups[i].name = candidate
            takenNames.insert(candidate)
            renamed += 1
        }
        if renamed > 0 {
            logger.info("[Restore] renamed \(renamed) model group(s) whose names collided with local ones")
        }
        return copy
    }

    /// model-entry overlay or tombstone reconciliation — those matter for
    /// device-to-device convergence, not for "put my backup back" — but it
    /// must never delete, which is the property that was broken.
    @MainActor
    static func mergeProviderConfigFallback(_ remote: ProviderConfig) {
        let store = ProviderConfigStore.shared
        var local = store.config

        // [T-backup-restore-order] Restore the BACKUP's order, then keep
        // local-only items after it.
        //
        // Appending backup items to the end preserved neither side's
        // arrangement: the provider list is drag-reorderable and its order
        // lives in the array itself (ProviderConfigDB writes the array index
        // into `sort_order`), so a restore used to leave the list looking
        // shuffled — the reported "恢复会把服务商、分组的排序全部打乱".
        //
        // Local wins on CONTENT for an id present on both sides (this path is
        // deliberately additive and never overwrites), but the package decides
        // POSITION for the items it carries.
        var instanceIds = Set(local.instances.map(\.id))
        var orderedInstances: [ProviderInstance] = []
        var placedInstances = Set<String>()
        for ri in remote.instances {
            if let existing = local.instances.first(where: { $0.id == ri.id }) {
                orderedInstances.append(existing)
            } else {
                orderedInstances.append(ri)
                instanceIds.insert(ri.id)
            }
            placedInstances.insert(ri.id)
        }
        for li in local.instances where !placedInstances.contains(li.id) {
            orderedInstances.append(li)
        }
        local.instances = orderedInstances
        var entryIds = Set(local.modelEntries.map(\.id))
        for entry in remote.modelEntries where !entryIds.contains(entry.id) {
            local.modelEntries.append(entry)
            entryIds.insert(entry.id)
        }
        // [T-backup-restore-order] Same ordering rule as instances above:
        // groups are drag-reorderable too, so the package decides the position
        // of what it carries and local-only groups follow.
        var orderedGroups: [ModelGroup] = []
        var placedGroups = Set<String>()
        for rg in remote.modelGroups {
            if let existing = local.modelGroups.first(where: { $0.id == rg.id }) {
                orderedGroups.append(existing)
            } else {
                orderedGroups.append(rg)
            }
            placedGroups.insert(rg.id)
        }
        for lg in local.modelGroups where !placedGroups.contains(lg.id) {
            orderedGroups.append(lg)
        }
        local.modelGroups = orderedGroups
        // agent-loop bindings are additive sets; per-device pointers
        // (defaultPrimaryGroupId, voice*/visionGroupId, sessionBindings,
        // sessionInferenceConfigs) are intentionally NOT touched.
        local.agentLoopModelEntryIds = Array(
            Set(local.agentLoopModelEntryIds).union(remote.agentLoopModelEntryIds))
        local.agentLoopGroupIds = Array(
            Set(local.agentLoopGroupIds).union(remote.agentLoopGroupIds))

        // [T-backup-restore-tombstone] This path already brings a deleted item
        // back (it appends by id and never consults tombstones), but it left
        // the item's tombstone in place. Every later run of the shared merger
        // starts by removing tombstoned ids, so the next restore or legacy
        // snapshot merge would delete the group again. Clear the tombstones
        // of everything the package carries, the same rule as the iOS 17 path.
        local.deletedInstances = ProviderConfigTombstone.survivingRestore(
            local.deletedInstances, restoring: Set(remote.instances.map(\.id)))
        local.deletedModelEntries = ProviderConfigTombstone.survivingRestore(
            local.deletedModelEntries, restoring: Set(remote.modelEntries.map(\.id)))
        local.deletedModelGroups = ProviderConfigTombstone.survivingRestore(
            local.deletedModelGroups, restoring: Set(remote.modelGroups.map(\.id)))

        store.applyConfig(local, orderReason: "restore-merge")
        logger.info("[Restore] provider merge (iOS16 path): instances=\(local.instances.count) entries=\(local.modelEntries.count) groups=\(local.modelGroups.count)")
    }

    // MARK: - MCP servers

    private func importMCPServers(root: URL) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.mcpServers.rawValue)
        let src = root.appendingPathComponent("data/mcp_servers.json")
        guard FileManager.default.fileExists(atPath: src.path) else { return report }
        let dst = MCPStore.syncFileURL
        try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        // [FIX-261106-05] Merge by server id instead of replacing the file:
        // replacing deleted every server that exists only on this device,
        // which the restore page promises never happens.
        guard let backup = (try? JSONSerialization.jsonObject(with: Data(contentsOf: src))) as? [String: Any] else {
            report.unreadable = 1
            report.warnings.append("mcp_servers.json is not a JSON object")
            return report
        }
        let local = (try? Data(contentsOf: dst)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let m = BackupRestoreRules.mergedMCPServers(local: local, backup: backup)
        let out = try JSONSerialization.data(withJSONObject: m.merged, options: [.prettyPrinted, .sortedKeys])
        try out.write(to: dst, options: .atomic)
        // The store caches servers in memory; scanExternalChanges reloads from
        // disk, stamps updatedAt and marks each changed server dirty.
        await MainActor.run { MCPStore.shared.scanExternalChanges() }
        let total = (backup["mcpServers"] as? [String: Any])?.count ?? 0
        report.imported = m.added
        report.updated = m.updated
        report.skipped = total - m.added - m.updated
        logger.info("[Restore] mcp servers merged: added=\(m.added) updated=\(m.updated) unchanged=\(report.skipped) kept-local-only=\(((local?["mcpServers"] as? [String: Any]) ?? [:]).keys.filter { (backup["mcpServers"] as? [String: Any])?[$0] == nil }.count)")
        return report
    }

    // MARK: - Environment variables

    /// MERGE, never replace.
    ///
    /// Restoring must not cost the user variables this device already has —
    /// including ones created after the backup was taken. So an existing key is
    /// left exactly as it is (entry AND value), and only genuinely new keys are
    /// added. That also makes restoring the same package twice a no-op.
    ///
    /// Values arrive separately, via secrets.json under the credential policy,
    /// and only in an encrypted package. A variable restored without its value
    /// is created with an empty one: visible in the list, flagged by its own
    /// empty state, and waiting to be filled in — which is far better than the
    /// variable not existing at all and the user not knowing it is missing.
    private func importEnvironmentVariables(root: URL, options: Options) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.environmentVariables.rawValue)
        let src = root.appendingPathComponent("data/env_vars.json")
        guard FileManager.default.fileExists(atPath: src.path) else { return report }

        let data = try Data(contentsOf: src)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // [T-envvar-disable] EnvVarBackupEntry reads `enabled` (missing in an
        // older backup → enabled).
        let incoming = try decoder.decode([EnvVarBackupEntry].self, from: data)

        // [T-envvar-backup-values] Values first (secrets.json, never
        // overwriting), so the variables created below pick them up even when
        // the Providers category - whose credential pass used to be the only
        // writer of these values - is not part of this restore.
        await MainActor.run { _ = BackupSecretsImporter.restoreEnvVarValues(from: root) }

        await MainActor.run {
            let store = EnvVarStore.shared
            let existing = Set(store.entries.map(\.key))
            // [FIX-261105-11] Only the value of a variable named in
            // `overwrite` is replaced; its note and enabled flag stay as the
            // user set them on this device.
            let replaced = BackupSecretsImporter.overwriteEnvVarValues(
                from: root, names: options.overwriteEnvNames, existingKeys: existing)
            for entry in incoming {
                // An existing variable of that name is left exactly as it is,
                // its enabled state included (never overwrite).
                // [FIX-261105-11] Store names are upper-cased, so match the
                // package's name the same way (a lower-case "api_token" is the
                // device's API_TOKEN, not a new variable).
                guard !existing.contains(entry.key.uppercased()) else {
                    if replaced.contains(entry.key.uppercased()) {
                        report.updated += 1
                    } else {
                        report.skipped += 1
                    }
                    continue
                }
                // The secrets importer may already have written this key's
                // value into the Keychain; keep it rather than blanking it.
                let value = EnvVarStore.loadValueSync(forKey: entry.key) ?? ""
                store.add(key: entry.key, value: value, note: entry.note)
                if !entry.enabled,
                   let created = store.entries.first(where: { $0.key == entry.key.uppercased() }) {
                    store.setEnabled(id: created.id, false)
                }
                report.imported += 1
            }
        }
        return report
    }

    // MARK: - Voice corrections

    private func importVoiceCorrections(root: URL) async throws -> CategoryReport {
        var report = CategoryReport(category: BackupCategory.voiceCorrections.rawValue)
        let dataDir = root.appendingPathComponent("data", isDirectory: true)
        guard let db = VoiceCorrectionDB.shared else {
            report.failed = "voice-correction DB unavailable"
            return report
        }

        struct ConfusionRecord: Codable {
            let id: String, phoneticKey: String, variants: [String], correctedTerm: String
            let locale: String, frequency: Int, negativeFeedbackCount: Int
            let confidence: Double, lastSeen: Double, source: String
        }
        struct VocabularyRecord: Codable {
            let id: String, term: String, phoneticKey: String, locale: String
            let posTag: String?, frequency: Int, distinctDays: Int
            let backgroundRank: Int?, lastSeen: Double, source: String
        }

        // NOTE: the DB exposes only aggregate upserts (they BUMP frequency
        // rather than setting it), so counters are not restored verbatim —
        // a restored dictionary keeps its terms but its frequencies re-converge
        // through use. Faithful counter restore needs a set-exact API; recorded
        // as a known limitation rather than silently pretending otherwise.
        for rec in readJSONL(dataDir, base: "voice_correction", as: ConfusionRecord.self)
        where !rec.correctedTerm.isEmpty {
            await db.upsertConfusion(
                phoneticKey: rec.phoneticKey,
                originalVariant: rec.variants.first ?? rec.correctedTerm,
                correctedTerm: rec.correctedTerm, locale: rec.locale,
                contextSample: nil, asrProvider: "restore", source: rec.source)
            report.imported += 1
        }
        for rec in readJSONL(dataDir, base: "voice_correction", as: VocabularyRecord.self)
        where !rec.term.isEmpty {
            await db.upsertVocabulary(
                term: rec.term, phoneticKey: rec.phoneticKey, locale: rec.locale,
                posTag: rec.posTag, backgroundRank: rec.backgroundRank,
                occurrences: max(rec.frequency, 1),
                day: Self.dayKey(from: rec.lastSeen))
            report.imported += 1
        }
        return report
    }

    private static func dayKey(from epoch: Double) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date(timeIntervalSince1970: epoch))
    }

    // MARK: - Shared helpers

    /// The directory a category's restored files must stay inside.
    ///
    /// Single source of truth for the containment check below, kept next to it
    /// so a new category cannot be added with a destination mapping but no
    /// bound.
    func containmentRoot(for category: BackupCategory) -> URL {
        switch category {
        case .chats: return AIChatViewModel.minisPersistentBase
        case .sharedFiles: return AIChatViewModel.minisSharedPersistentDir
        case .skills: return AIChatViewModel.minisSkillsPersistentDir
        case .memory: return AIChatViewModel.minisMemoryPersistentDir
        case .providers, .mcpServers, .voiceCorrections, .environmentVariables:
            // These write single known files, not index-driven trees; give them
            // the app-group root so the check is still meaningful if one ever
            // starts using restoreFileTree.
            return AIChatViewModel.minisAppGroupRoot
        }
    }

    /// True when `url` really resolves inside `root`.
    ///
    /// Compares STANDARDIZED, SYMLINK-RESOLVED paths and requires a trailing
    /// separator on the prefix, so `/a/b-evil` is not accepted as being inside
    /// `/a/b`.
    ///
    /// The two steps are complementary and both are needed:
    ///   - `standardizedFileURL` is purely lexical — it collapses `.`, `..` and
    ///     redundant separators without touching the filesystem, and explicitly
    ///     does NOT resolve symlinks.
    ///   - `resolvingSymlinksInPath()` is the filesystem half. Without it a
    ///     symlink anywhere in the path (a parent component inside the root, or
    ///     the leaf itself) could point outside `root` while the lexical form
    ///     still looked contained. `minisAppGroupRoot`'s shared/skills/memory
    ///     are exposed to iOS Files via the FileProvider extension, so their
    ///     contents are not solely under this app's control.
    ///
    /// [T-ios-restore-symlink-containment] BOTH sides must be resolved, and
    /// resolving only one is worse than resolving neither. On iOS `/var` is a
    /// symlink to `/private/var`, and the container APIs
    /// (`containerURL(forSecurityApplicationGroupIdentifier:)`,
    /// `urls(for:.documentDirectory)`) hand back the UNRESOLVED `/var/…` form.
    /// Resolve just the target and it becomes `/private/var/…` while the base
    /// stays `/var/…`; the prefix test is then always false and every file in
    /// every category is rejected — i.e. restore silently stops working
    /// entirely. Resolving both keeps them in the same form.
    ///
    /// Note `resolvingSymlinksInPath()` leaves a non-existent trailing
    /// component untouched (it only resolves the portion that exists), so the
    /// normal case — writing a file that is not there yet — is unaffected.
    ///
    /// [FIX-261029-11] …except `resolvingSymlinksInPath()` strips the leading
    /// /private only from a path that EXISTS. With the root in the /private
    /// form - the App Group container, home of skills/ and shared/ - the base
    /// became /var/… and every file not yet on disk stayed /private/var/…,
    /// so the restore rejected it as escaping its root: a skill came back as
    /// the SKILL.md importSkillFromSync had just written, and nothing else.
    /// BackupPath.isContained compares realpath(3) forms instead.
    func isContained(_ url: URL, within root: URL) -> Bool {
        BackupPath.isContained(url, within: root)
    }

    /// Write a category's files back out of `blobs/` using the index.
    /// - Parameter containmentRootOverride: the root that destinations must
    ///   stay inside. Defaults to `containmentRoot(for:)`, i.e. the real
    ///   category directory — production never passes this. It exists so tests
    ///   can exercise the blob-accounting logic against a temp directory
    ///   WITHOUT weakening the [B1] path-traversal guard, which would otherwise
    ///   reject every test destination before the code under test is reached.
    ///   The guard still runs; only the root it enforces is injectable.
    func restoreFileTree(root: URL,
                         fileIndex: [BackupFileIndexEntry],
                         category: BackupCategory,
                         containmentRootOverride: URL? = nil,
                         localNewer: BackupLocalNewerPolicy? = nil,
                         destinationFor: (String) -> URL?)
        throws -> (written: Int, bytes: Int64, missingBlobs: Int, rejected: [(path: String, reason: BackupPath.Rejection)],
                   directories: Int) {
        let fm = FileManager.default
        var written = 0
        var directories = 0
        var bytes: Int64 = 0
        var rejected: [(path: String, reason: BackupPath.Rejection)] = []
        var missingBlobs = 0

        for entry in fileIndex where entry.category == category.rawValue {
            // §3.4 tombstones carry no content by design — counted, not written.
            if entry.skipped != nil { continue }
            // [FIX-261030-02] First pass, text only: `..`, absolute, drive /
            // UNC prefixes, empty segments, over-long paths. Each refusal is
            // kept with its reason for the report.
            let path: String
            switch BackupPath.lexical(entry.path) {
            case .failure(let why):
                logger.error("[Restore] REJECTED \(entry.path): \(why.rawValue)")
                rejected.append((entry.path, why))
                continue
            case .success(let p):
                path = p
            }
            guard let dest = destinationFor(path) else { continue }

            // [T-ios-backup-restore-path-traversal] `entry.path` comes from
            // files.index.jsonl INSIDE the package, which is attacker-controlled
            // whenever a user restores a file someone sent them — and this
            // feature exists to accept packages from AirDrop / Files / share
            // links. `URL.appendingPathComponent` does not standardize, and
            // `copyItem` lets the kernel resolve `..`, so a path like
            // "chats/<sid>/../../../evil" resolved to <sandbox>/Library/evil
            // and wrote attacker bytes outside the intended directory.
            //
            // Note the ZIP extractor's own traversal guard does NOT cover this:
            // the archive's entry names are all benign (`blobs/<xx>/<sha>`) and
            // the malicious path lives in the index CONTENT.
            //
            // Containment is checked on the standardized path, which is what
            // the filesystem will actually use.
            // Second pass: where the filesystem would really put it.
            guard isContained(dest, within: containmentRootOverride ?? containmentRoot(for: category)) else {
                logger.error("[Restore] REJECTED \(entry.path): \(BackupPath.Rejection.escapesRoot.rawValue)")
                rejected.append((entry.path, .escapesRoot))
                continue
            }

            // [FIX-261030-04] A directory entry (`isDirectory: true`, what
            // every platform writes for an empty directory) is created as a
            // directory - counted, and a failure logged rather than ignored.
            if entry.isDirectory == true {
                do {
                    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                    directories += 1
                } catch {
                    logger.warning("[Restore] directory not created \(entry.path): \(error.localizedDescription)")
                }
                continue
            }
            // A file entry with no content hash cannot be written; it is a gap
            // in the package like a missing blob, so it is counted as one.
            guard let sha = entry.sha256 else {
                logger.warning("[Restore] index lists a file without sha256: \(entry.path)")
                missingBlobs += 1
                continue
            }
            let blob = root.appendingPathComponent("blobs")
                .appendingPathComponent(String(sha.prefix(2)))
                .appendingPathComponent(sha)
            // [review S7] The index says this file is in the package, but its
            // content blob isn't there. The export is not a snapshot: a file
            // written between the index pass and the blob copy can be recorded
            // and then not stored. This used to `continue` silently — the file
            // simply never appeared and the restore still reported success,
            // which is the one outcome a backup tool must never produce.
            // Counted here and surfaced in the report instead.
            guard fm.fileExists(atPath: blob.path) else {
                logger.warning("[Restore] index references a blob that is not in the package: \(entry.path) sha=\(sha.prefix(12))")
                missingBlobs += 1
                continue
            }

            // [FIX-261106-05] A file changed here after the backup was taken
            // is newer than the backup's copy: keep it (the policy counts it).
            if let localNewer, localNewer.keeps(existing: dest, incoming: blob) { continue }
            try? fm.createDirectory(at: dest.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            do {
                // [review I2] Stage next to the destination and swap, rather
                // than removeItem-then-copyItem. That pair left the user's file
                // NON-EXISTENT for the whole duration of the copy, so a jetsam
                // kill or crash in that window deleted it permanently with
                // nothing written back. The window was entered once per file,
                // and `.chats` / `.skills` / `.voiceCorrections` take no
                // rollback snapshot (snapshotForRollback excludes them so a
                // merge doesn't have to copy gigabytes aside), so for those
                // categories launch reconcile had nothing to restore and the
                // deletion was simply final. Merge idempotency does not help a
                // file that was deleted and never rewritten.
                let staged = dest.deletingLastPathComponent()
                    .appendingPathComponent(".restore-\(UUID().uuidString).tmp")
                try? fm.removeItem(at: staged)
                try fm.copyItem(at: blob, to: staged)
                if fm.fileExists(atPath: dest.path) {
                    _ = try fm.replaceItemAt(dest, withItemAt: staged)
                } else {
                    try fm.moveItem(at: staged, to: dest)
                }
                written += 1
                bytes += entry.size
            } catch {
                logger.warning("[Restore] write failed \(entry.path): \(error.localizedDescription)")
            }
        }
        if !rejected.isEmpty {
            logger.error("[Restore] \(category.rawValue): \(rejected.count) path(s) not restored - \(Self.rejectionSummary(rejected.map(\.reason)))")
        }
        if missingBlobs > 0 {
            logger.error("[Restore] \(category.rawValue): \(missingBlobs) file(s) referenced by the index are MISSING from the package")
        }
        return (written, bytes, missingBlobs, rejected, directories)
    }

    /// [FIX-261030-02] "contains "..": 2, absolute: 1" - each reason once, in
    /// the enum's order, with its count.
    static func rejectionSummary(_ reasons: [BackupPath.Rejection]) -> String {
        BackupPath.Rejection.allCases.compactMap { r in
            let n = reasons.filter { $0 == r }.count
            return n == 0 ? nil : "\(r.rawValue): \(n)"
        }.joined(separator: ", ")
    }

    /// [FIX-261030-02] The report's share of a tree restore's refusals: the
    /// count, and up to 20 "path (reason)" lines.
    static func recordRejected(_ rejected: [(path: String, reason: BackupPath.Rejection)],
                               into report: inout CategoryReport) {
        report.rejectedCount += rejected.count
        report.rejectedReasons += rejected.map(\.reason.rawValue)
        for r in rejected where report.rejected.count < 20 {
            report.rejected.append("\(r.path) (\(r.reason.rawValue))")
        }
    }

    /// Read every shard of a JSONL stream, unwrapping the `t`/`v`/`d` envelope.
    func readJSONL<T: Codable>(_ dir: URL, base: String, as type: T.Type) -> [T] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0 == "\(base).jsonl" || ($0.hasPrefix("\(base)-") && $0.hasSuffix(".jsonl")) }
            .sorted()

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var out: [T] = []
        for name in names {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)) else { continue }
            for line in data.split(separator: 0x0A) where !line.isEmpty {
                // Per-line tolerance (§2.2 rule 3): a record this build cannot
                // parse is skipped, and the rest of the file still imports.
                if let env = try? decoder.decode(BackupRecordEnvelope<T>.self, from: Data(line)) {
                    out.append(env.d)
                }
            }
        }
        return out
    }

    private func encodeParts(_ parts: [ContentPart]) -> String? {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let d = try? e.encode(parts) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private func encodeTokenUsage(_ usage: StoredTokenUsage?) -> String? {
        guard let usage else { return nil }
        let e = JSONEncoder()
        guard let d = try? e.encode(usage) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    // MARK: - Store reloads (§8.1)

    func reloadStores(for categories: Set<BackupCategory>) async {
        if categories.contains(.skills) {
            await MainActor.run { SkillStore.shared.reload() }
        }
        if categories.contains(.chats) {
            // One batch signal is enough to refresh everything chat-related.
            await MainActor.run {
                NotificationCenter.default.post(name: .cloudSyncDidFetchChanges, object: nil)
            }
        }
    }
}

// BEGIN BackupProviderMerge
/// [T-b01-restore-merge] What restoring a backup does to the provider
/// configuration (owner decision 2026-10-15, same rules on
/// Android). The backup is the user's explicit intent, so wherever both sides
/// hold the same item the BACKUP wins; nothing local is ever deleted.
///
///   instances  union by id; same id → the backup's content. Backup order
///              first, local-only instances after.
///   entries    union by id (= "instanceId/modelId"), INCLUDING non-custom
///              entries; a missing one is added whole (overrides, isHidden);
///              same id → overrides and isHidden from the backup, never
///              compared by userModifiedAt. baseModel (the API's truth) stays
///              local.
///   groups     same id → the backup's group (name, strategies, thinking,
///              context limit, member order) with local-only members
///              appended. A backup group whose id this device lacks but whose
///              NAME a local group has merges into that local group the same
///              way and KEEPS THE LOCAL ID (owner decision, B01 follow-up), so
///              nothing on this device that names it has to change; what the
///              backup carries that names the backup's id (agent-loop list,
///              sub-agent definitions via rewriteSubAgents) follows the
///              local id.
///   agent loop union of entry ids and group ids.
///   tombstones local tombstones of ids the backup restores are cleared; the
///              backup's own tombstones are not applied. A merged-away backup
///              id is neither restored nor tombstoned.
///   per-device pointers are kept (only rewritten when they named a
///              merged-away backup id).
enum BackupProviderMerge {
    struct Outcome {
        var config: ProviderConfig
        /// Backup group id → the same-named local group id it merged into.
        var groupIdRewrites: [String: String] = [:]
        /// Backup instances this device did not have.
        var instancesAdded: Set<String> = []
        /// Instances already here whose content the backup really changed:
        /// their own fields, or one of their model entries (added, or its
        /// parameters / hidden state replaced). One the backup matched exactly
        /// is not in here.
        var instancesChanged: Set<String> = []
        /// Backup groups this device did not have (by id or by name).
        var groupsAdded = 0
        /// Groups already here whose content the backup changed, plus every
        /// same-name merge.
        var groupsChanged = 0
        var entriesAdded = 0
        var entriesUpdated = 0
    }

    /// What the restore page shows for the providers category.
    struct RestoreCounts: Equatable {
        var imported: Int
        var updated: Int
        var skipped: Int
    }

    /// [T-b01-restore-counts] The providers category's restore counts, by what
    /// really changed (same rule as Android `BackupProviderMerge.counts`). The
    /// unit is the package's instances: one not on this device is `imported`;
    /// one whose content the backup changed - its fields, one of its model
    /// entries, or a credential written over a different value
    /// (`credentialsWritten`) - is `updated`, once however many of those
    /// happened; one the backup matched exactly is `skipped` ("Already up to
    /// date"). Groups are counted on top: a restored group is `imported`, a
    /// changed or same-name-merged one `updated`; an unchanged group is not
    /// counted.
    ///
    /// The two false readings this sits between: restoring a package onto the
    /// device that produced it said "Updated 9" while changing nothing
    /// (93cad55ae), and after B01 every present instance was "skipped" even
    /// when the backup had rewritten it.
    static func counts(_ outcome: Outcome, packageInstanceIds: [String],
                       credentialsWritten: Set<String>) -> RestoreCounts {
        let pkg = Set(packageInstanceIds)
        let added = outcome.instancesAdded.intersection(pkg)
        let changed = outcome.instancesChanged.union(credentialsWritten).intersection(pkg).subtracting(added)
        return RestoreCounts(imported: added.count + outcome.groupsAdded,
                             updated: changed.count + outcome.groupsChanged,
                             skipped: pkg.count - added.count - changed.count)
    }

    static func merge(local: ProviderConfig, backup: ProviderConfig, now: Date) -> Outcome {
        var out = local
        var outcome = Outcome(config: local)

        // Tombstones: the package is the user's intent ([T-backup-restore-tombstone]).
        out.deletedInstances = ProviderConfigTombstone.survivingRestore(
            local.deletedInstances, restoring: Set(backup.instances.map(\.id)))
        out.deletedModelEntries = ProviderConfigTombstone.survivingRestore(
            local.deletedModelEntries, restoring: Set(backup.modelEntries.map(\.id)))

        // Instances.
        let localInstances = Dictionary(local.instances.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var instances: [ProviderInstance] = []
        var placed = Set<String>()
        for bi in backup.instances where placed.insert(bi.id).inserted {
            guard let li = localInstances[bi.id] else {
                outcome.instancesAdded.insert(bi.id)
                instances.append(bi)
                continue
            }
            // [T-b01-restore-counts] The backup's fields under THIS device's
            // createdAt. The package writes dates as whole seconds, so taking
            // its createdAt made every instance created here (a Date() with a
            // fraction) read as changed, and the truncated value was then saved.
            // createdAt is not part of any sync comparison (v3 LWW uses the
            // row's updated_at), only a creation record.
            let merged = ProviderInstance(
                id: bi.id, label: bi.label, providerType: bi.providerType, credentialType: bi.credentialType,
                isEnabled: bi.isEnabled, createdAt: li.createdAt, customBaseURL: bi.customBaseURL,
                appendV1Suffix: bi.appendV1Suffix, imageEndpointMode: bi.imageEndpointMode,
                imageEndpointResolved: bi.imageEndpointResolved, customUserAgent: bi.customUserAgent,
                azureMode: bi.azureMode, unknownProviderTypeRaw: bi.unknownProviderTypeRaw)
            if merged != li { outcome.instancesChanged.insert(bi.id) }
            instances.append(merged)
        }
        for li in local.instances where placed.insert(li.id).inserted { instances.append(li) }
        out.instances = instances

        // Model entries.
        var entries = local.modelEntries
        var index: [String: Int] = [:]
        for (i, e) in entries.enumerated() where index[e.id] == nil { index[e.id] = i }
        for be in backup.modelEntries {
            if let i = index[be.id] {
                var e = entries[i]
                guard e.overrides != be.overrides || e.isHidden != be.isHidden else { continue }
                e.overrides = be.overrides
                e.isHidden = be.isHidden
                // A restore is a local edit: stamp it so the user-modified
                // merge of a peer takes it rather than its older value.
                e.userModifiedAt = now
                entries[i] = e
                outcome.entriesUpdated += 1
                outcome.instancesChanged.insert(e.providerInstanceId)
            } else {
                let e = be
                index[e.id] = entries.count
                entries.append(e)
                outcome.entriesAdded += 1
                // A model added to a provider already here changes it; one
                // arriving with a new provider is part of that arrival.
                if localInstances[e.providerInstanceId] != nil {
                    outcome.instancesChanged.insert(e.providerInstanceId)
                }
            }
        }
        out.modelEntries = entries

        // Groups. Each backup group lands on the local group with its id, or
        // else on the first local group with its name that no id match has
        // claimed (one-to-one, as on Android); that group keeps its id.
        let backupGroupIds = Set(backup.modelGroups.map(\.id))
        let localGroups = Dictionary(local.modelGroups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var claimed = backupGroupIds.filter { localGroups[$0] != nil }
        var rewrites: [String: String] = [:]
        var groups: [ModelGroup] = []
        var placedGroups = Set<String>()
        for bg in backup.modelGroups {
            var target = localGroups[bg.id]
            if target == nil, let byName = local.modelGroups.first(where: { $0.name == bg.name && !claimed.contains($0.id) }) {
                target = byName
                claimed.insert(byName.id)
                rewrites[bg.id] = byName.id
            }
            guard placedGroups.insert(target?.id ?? bg.id).inserted else { continue }
            var merged = bg
            if let target {
                if target.id != bg.id {
                    // The local id with every field of the backup's group.
                    merged = target
                    merged.name = bg.name
                    merged.memberEntryIds = bg.memberEntryIds
                    merged.strategy = bg.strategy
                    merged.fallbackStrategy = bg.fallbackStrategy
                    merged.defaultThinkingLevel = bg.defaultThinkingLevel
                    merged.contextLimitTokens = bg.contextLimitTokens
                    merged.lastContextLimitTokens = bg.lastContextLimitTokens
                    merged.addedMembers = bg.addedMembers
                    merged.removedMembers = bg.removedMembers
                }
                var seen = Set(merged.memberEntryIds)
                for m in target.memberEntryIds where seen.insert(m).inserted { merged.memberEntryIds.append(m) }
                merged.addedMembers.merge(target.addedMembers) { max($0, $1) }
                merged.removedMembers.merge(target.removedMembers) { max($0, $1) }
            }
            // Peers keep a member iff its last add is at or after its last
            // removal (per-member stamps, ProviderConfigDB inbound merge). A
            // member this list holds must not read as removed there.
            for m in merged.memberEntryIds {
                if let removed = merged.removedMembers[m], removed >= (merged.addedMembers[m] ?? .distantPast) {
                    merged.addedMembers[m] = max(now, removed)
                }
            }
            groups.append(merged)
            // A same-name merge always counts: the backup's group was folded
            // into this one even when its content matched.
            if let target {
                if merged != target || target.id != bg.id { outcome.groupsChanged += 1 }
            } else {
                outcome.groupsAdded += 1
            }
        }
        for lg in local.modelGroups where placedGroups.insert(lg.id).inserted { groups.append(lg) }
        out.modelGroups = groups
        // A merged-away backup id is not restored, so a deletion this device
        // recorded for it stands; and no tombstone is written for it, since a
        // peer that still uses that id would apply it.
        out.deletedModelGroups = ProviderConfigTombstone.survivingRestore(
            local.deletedModelGroups, restoring: backupGroupIds.subtracting(rewrites.keys))

        // Agent loop: union, local order first.
        out.agentLoopModelEntryIds = union(local.agentLoopModelEntryIds, backup.agentLoopModelEntryIds)
        out.agentLoopGroupIds = union(local.agentLoopGroupIds.map { rewrites[$0] ?? $0 },
                                      backup.agentLoopGroupIds.map { rewrites[$0] ?? $0 })

        // Per-device pointers stay local. Only one that names a merged-away
        // backup id (a group this device does not have) is pointed at the
        // local group it merged into.
        func rw(_ id: String?) -> String? { id.map { rewrites[$0] ?? $0 } }
        out.defaultPrimaryGroupId = rw(local.defaultPrimaryGroupId)
        out.defaultSubGroupId = rw(local.defaultSubGroupId)
        out.voiceInputGroupId = rw(local.voiceInputGroupId)
        out.voiceOutputGroupId = rw(local.voiceOutputGroupId)
        out.visionGroupId = rw(local.visionGroupId)
        if !rewrites.isEmpty {
            func rwSource(_ s: SessionModelSource) -> SessionModelSource {
                if case .group(let gid, let resolved) = s, let new = rewrites[gid] {
                    return .group(groupId: new, resolvedEntryId: resolved)
                }
                return s
            }
            out.sessionBindings = local.sessionBindings.mapValues { b in
                var b = b
                b.primarySource = rwSource(b.primarySource)
                b.subModelSource = b.subModelSource.map(rwSource)
                return b
            }
        }

        outcome.config = out
        outcome.groupIdRewrites = rewrites
        return outcome
    }

    /// The package's sub-agent definitions name the backup's group ids; a
    /// backup group merged into a same-named local one is reached by the
    /// local id.
    static func rewriteSubAgents(_ records: [BackupSubAgentRecord],
                                 _ rewrites: [String: String]) -> [BackupSubAgentRecord] {
        guard !rewrites.isEmpty else { return records }
        return records.map { r in
            var r = r
            r.modelGroupId = r.modelGroupId.map { rewrites[$0] ?? $0 }
            return r
        }
    }

    private static func union(_ a: [String], _ b: [String]) -> [String] {
        var seen = Set<String>()
        return (a + b).filter { seen.insert($0).inserted }
    }
}
// END BackupProviderMerge
