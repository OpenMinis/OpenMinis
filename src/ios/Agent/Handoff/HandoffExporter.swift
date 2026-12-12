import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

private let logger = AppLogger(category: "Handoff")

/// [FEAT-261105-15 M2] Builds a handoff package
/// for the chosen chats and what they depend on, as a `.minisbak` file the
/// user shares (Save to Files, AirDrop, any app). P1 sends the same bytes over
/// the local network.
///
/// It decides WHAT goes in (dependency scan, items with content hashes,
/// credentials named); `BackupExporter` with `Options.handoff` writes it.
enum HandoffExporter {

    /// What the user picked on the send page. Bare record ids.
    struct Selection: Equatable {
        var sessionIds: [String] = []
        var skillIds: Set<String> = []
        var providerIds: Set<String> = []
        var modelGroupIds: Set<String> = []
        var memoryFiles: Set<String> = []
        var envVarNames: Set<String> = []
        var mcpServerIds: Set<String> = []
        /// false = providers travel without API keys, env vars / MCP tokens without values.
        var includeCredentials = true
        /// `"<sid>/<rel>"` re-included despite a default exclusion.
        var forceInclude: Set<String> = []
        /// [cards] `"<sid>/<rel>"` the sender unticked on the file page. A
        /// file a message references still travels (HandoffExportPlan.exclusion).
        var forceExclude: Set<String> = []
        /// Add the chats' sub-agent chats (the send page); off for an undo snapshot.
        var includeChildren = true
        /// Snapshots keep excluded-looking files too: they restore this device's own copy.
        var applyExclusions = true
        /// [edge cases 1.3] "Send as it is now": unanswered tool calls are closed
        /// with a cancelled result in the package's copy.
        var cancelDanglingTools = false
        /// [edge cases M10] Shared-folder files the chats refer to (relative to it).
        var sharedPaths: Set<String> = []
    }

    enum ExportError: LocalizedError {
        case nothingSelected
        case credentialsNeedEncryption
        var errorDescription: String? {
            switch self {
            case .nothingSelected:
                return AppLocalized("Choose at least one item to hand off.", comment: "Handoff export error")
            case .credentialsNeedEncryption:
                return AppLocalized("This handoff carries API keys, so it needs a password.", comment: "Handoff export error")
            }
        }
    }

    struct Result {
        var packageURL: URL
        var block: HandoffManifestBlock
        var bytes: Int64
    }

    // MARK: Dependency scan (package.md 6)

    struct Dependencies: Equatable {
        var providerIds: Set<String> = []
        var modelGroupIds: Set<String> = []
        var skillIds: Set<String> = []
        /// Sub-agent chats whose parent is one of the chats.
        var childSessionIds: Set<String> = []
        /// What each chat needs, as item ids, for `depends_on`.
        var perSession: [String: [String]] = [:]
        /// [edge cases M10] Existing shared-folder files the chats refer to.
        var sharedPaths: Set<String> = []
        /// [edge cases M10] Chats that refer to /var/minis/mounts/.
        var mountSessions: Set<String> = []
    }

    /// Providers of the chats' current model bindings (and of the bound
    /// group's entries), skills the chats switched on or whose SKILL.md a tool
    /// call read, and sub-agent chats. Older messages' providers are not ticked.
    static func scanDependencies(sessionIds: [String]) async -> Dependencies {
        var deps = Dependencies()
        let config = await MainActor.run { ProviderConfigStore.shared.config.withoutLocalOnly() }
        let entryInstance = Dictionary(config.modelEntries.flatMap { e in [(e.id, e.providerInstanceId), (e.uuid, e.providerInstanceId)] },
                                       uniquingKeysWith: { a, _ in a })
        let skills = await MainActor.run { SkillStore.shared.skills.map(\.id) }
        let store = ChatStore.shared

        let all = await store.allSessionIds()
        var children: [String: [String]] = [:]
        for sid in all {
            if let parent = await store.getSession(sid)?.parentSessionId { children[parent, default: []].append(sid) }
        }

        for sid in sessionIds {
            var needs: [String] = []
            if let binding = config.sessionBindings[sid] {
                for source in [binding.primarySource] + (binding.subModelSource.map { [$0] } ?? []) {
                    switch source {
                    case .directEntry(let entryId, let composite):
                        if let inst = entryInstance[entryId] ?? composite.flatMap({ entryInstance[$0] }) {
                            deps.providerIds.insert(inst); needs.append(HandoffItem.itemId(.provider, inst))
                        }
                    case .group(let groupId, _):
                        deps.modelGroupIds.insert(groupId); needs.append(HandoffItem.itemId(.modelGroup, groupId))
                        for member in config.modelGroups.first(where: { $0.id == groupId })?.memberEntryIds ?? [] {
                            if let inst = entryInstance[member] {
                                deps.providerIds.insert(inst); needs.append(HandoffItem.itemId(.provider, inst))
                            }
                        }
                    }
                }
            }
            let messages = await store.loadMessages(sessionId: sid)
            // [cards] Tool inputs are stored as JSON text, where "/" is often
            // escaped as "\/" ("\/var\/minis\/skills\/x\/SKILL.md"), so the
            // path match below never hit and no read skill was found.
            let inputs = messages.flatMap { m in m.parts.compactMap { p -> String? in
                if case .toolUse(let u) = p { return u.input.replacingOccurrences(of: "\\/", with: "/") } else { return nil } } }
            for skill in skills {
                let explicit = await MainActor.run { SkillStore.shared.explicitSessionOverride(skill, sessionId: sid) }
                let read = inputs.contains { $0.contains("skills/\(skill)/SKILL.md") }
                if explicit == true || read {
                    deps.skillIds.insert(skill); needs.append(HandoffItem.itemId(.skill, skill))
                }
            }
            for child in children[sid] ?? [] where !sessionIds.contains(child) {
                deps.childSessionIds.insert(child); needs.append(HandoffItem.itemId(.session, child))
            }
            var seen = Set<String>()
            deps.perSession[sid] = needs.filter { seen.insert($0).inserted }
        }
        return deps
    }

    // MARK: Export

    /// Writes the package and moves it to `Handoff/Outgoing/` under
    /// Application Support (app-private: never the shared container).
    static func export(_ selection: Selection, passphrase: String?, bundleKey: SymmetricKey? = nil,
                       target: (fp: String, name: String)? = nil, transferId fixedTransferId: String? = nil,
                       outputDirectory: URL? = nil, audit: Bool = true,
                       progress: (@Sendable (String) -> Void)? = nil) async throws -> Result {
        let transferId = fixedTransferId ?? UUID().uuidString.lowercased()
        let now = Date()
        let built = await buildItems(selection, transferId: transferId)
        guard !built.items.isEmpty else { throw ExportError.nothingSelected }
        let hasPassphrase = !(passphrase ?? "").isEmpty || bundleKey != nil
        let carriesCredentials = selection.includeCredentials && !built.credentials.isEmpty
        if carriesCredentials && !hasPassphrase { throw ExportError.credentialsNeedEncryption }

        // This build has no handoff identity.
        let ownFp: String? = nil
        let source = await MainActor.run {
            HandoffManifestBlock.Source(deviceFp: bundleKey == nil ? nil : ownFp, deviceName: DeviceIdentity.displayName,
                                        platform: HandoffPlatform.current,
                                        appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                                        syncUniverse: HandoffSyncUniverse.current())
        }
        var block = HandoffManifestBlock(
            transferId: transferId, mode: "copy", createdAt: now, source: source, target: nil,
            scope: .init(items: built.items.map(\.id)), items: built.items, excluded: [],
            includesCredentials: carriesCredentials,
            credentials: carriesCredentials ? built.credentials : [],
            key: bundleKey != nil ? "wrapped" : (hasPassphrase ? "passphrase" : "none"))
        if let target { block.target = .init(deviceFp: target.fp) }

        var plan = HandoffExportPlan(block: block)
        plan.sessionIds = Set(built.sessionIds)
        plan.skillIds = selection.skillIds
        plan.providerIds = selection.providerIds
        plan.modelGroupIds = selection.modelGroupIds
        plan.memoryFiles = selection.memoryFiles
        plan.envVarNames = Set(selection.envVarNames.map { $0.uppercased() })
        plan.mcpServerIds = selection.mcpServerIds
        plan.referencedPaths = built.referencedPaths
        plan.forceInclude = selection.forceInclude
        plan.forceExclude = selection.forceExclude
        plan.applyExclusions = selection.applyExclusions
        plan.cancelDanglingTools = selection.cancelDanglingTools
        plan.sharedPaths = selection.sharedPaths

        var options = BackupExporter.Options(categories: plan.categories,
                                             includeCredentials: selection.includeCredentials,
                                             passphrase: bundleKey == nil && hasPassphrase ? passphrase : nil,
                                             snapshotAt: now)
        options.bundleKey = bundleKey
        options.handoff = plan
        logger.info("[Handoff] export transfer=\(transferId) items=\(built.items.count) credentials=\(built.credentials.count) encrypted=\(hasPassphrase)")
        let summary = try await BackupExporter().export(options: options, progress: progress)

        let dir = outputDirectory ?? outgoingDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(fileName(for: built.items, at: now))
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: summary.packageURL, to: dest)
        var finalBlock = block
        finalBlock.excluded = summary.handoffExcluded
        if audit { HandoffAudit.record(.init(direction: .send, transferId: transferId, peerName: nil, peerFp: nil,
                                  items: built.items.map(\.id),
                                  credentials: finalBlock.credentials.map(\.label), outcome: "file")) }
        return Result(packageURL: dest, block: finalBlock, bytes: summary.totalBytes)
    }

    static var outgoingDirectory: URL {
        AppDirectories.applicationSupport.appendingPathComponent("Handoff/Outgoing", isDirectory: true)
    }

    /// `Minis Handoff - <first title> - 2027-01-15 0800.minisbak`, filesystem-safe.
    static func fileName(for items: [HandoffItem], at date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmm"
        let first = items.first { $0.knownKind == .session }?.title ?? items.first?.title ?? "Minis"
        let safe = first.unicodeScalars.map { CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t").contains($0) ? "_" : String($0) }
            .joined().prefix(40).trimmingCharacters(in: .whitespaces)
        let more = items.count > 1 ? " +\(items.count - 1)" : ""
        return "Minis Handoff - \(safe.isEmpty ? "Minis" : safe)\(more) - \(f.string(from: date)).\(BackupFormat.fileExtension)"
    }

    // MARK: Items

    struct BuiltItems {
        var items: [HandoffItem] = []
        var credentials: [HandoffManifestBlock.CredentialRef] = []
        var sessionIds: [String] = []
        var referencedPaths: [String: Set<String>] = [:]
    }

    static func buildItems(_ s: Selection, transferId: String) async -> BuiltItems {
        var out = BuiltItems()
        let store = ChatStore.shared
        let deps = await scanDependencies(sessionIds: s.sessionIds)

        // Sessions (the chosen ones, then their sub-agent chats).
        let sessionIds = s.sessionIds + (s.includeChildren ? deps.childSessionIds.sorted() : [])
        for sid in sessionIds {
            guard let session = await store.getSession(sid) else { continue }
            let messages = await store.loadMessages(sessionId: sid)
            let hashed = messages.map(HandoffContentHash.message)
            let hash = HandoffContentHash.sessionHash(title: session.title, folderId: session.folderId,
                                                      pinned: session.pinnedAt != nil, messages: hashed)
            var refs = Set<String>()
            for m in messages {
                for p in m.parts {
                    if case .mediaRef(let r) = p { refs.insert(relativeInSession(r.relativePath, sid)) }
                    if case .toolResult(let r) = p, let mr = r.mediaRef { refs.insert(relativeInSession(mr.relativePath, sid)) }
                }
            }
            out.referencedPaths[sid] = refs
            out.sessionIds.append(sid)
            let index = messages.map { HandoffItem.MessageIndex(id: $0.id, createdAtMs: HandoffContentHash.milliseconds($0.createdAt),
                                                                sortHint: $0.sortOrder) }
            let dir = AIChatViewModel.minisPersistentBase.appendingPathComponent(sid, isDirectory: true)
            out.items.append(HandoffItem(
                id: HandoffItem.itemId(.session, sid), kind: .session,
                title: session.title ?? AppLocalized("New Chat"), updatedAt: session.updatedAt,
                contentHash: hash, bytes: directorySize(dir), dependsOn: deps.perSession[sid] ?? [],
                flags: deps.mountSessions.contains(sid) ? ["mounts_ref"] : [],
                lineage: nil, messages: index))
        }

        // Skills.
        let skills = await MainActor.run { SkillStore.shared.skills }
        for skill in skills where s.skillIds.contains(skill.id) {
            let dir = await MainActor.run { SkillStore.shared.skillDirectoryURL(for: skill.id) }
            let files = fileHashes(dir)
            var flags = ["default_off"]
            if let arch = files.compactMap({ binaryArch($0.url) }).first { flags.append("platform_binary:\(arch)") }
            out.items.append(HandoffItem(
                id: HandoffItem.itemId(.skill, skill.id), kind: .skill, title: skill.name,
                updatedAt: skill.updatedAt, contentHash: HandoffContentHash.treeHash(files.map { ($0.path, $0.sha256) }),
                bytes: files.reduce(0) { $0 + $1.size }, flags: flags))
        }

        // Providers and model groups.
        let config = await MainActor.run { ProviderConfigStore.shared.config.withoutLocalOnly() }
        for inst in config.instances where s.providerIds.contains(inst.id) {
            let models = config.modelEntries.filter { $0.providerInstanceId == inst.id }.map(\.baseModel.id)
            let updated = config.modelEntries.filter { $0.providerInstanceId == inst.id }
                .compactMap(\.userModifiedAt).max() ?? inst.createdAt
            var tags: [String: String] = [:]
            var flags: [String] = []
            if s.includeCredentials, let key = ProviderKeychainHelper.loadAPIKey(instanceId: inst.id), !key.isEmpty {
                tags["provider:\(inst.id)"] = HandoffContentHash.credentialTag(transferId: transferId, value: key)
                out.credentials.append(.init(key: "provider:\(inst.id)", label: inst.label))
                flags.append("contains_credentials")
            }
            out.items.append(HandoffItem(
                id: HandoffItem.itemId(.provider, inst.id), kind: .provider, title: inst.label, updatedAt: updated,
                contentHash: HandoffContentHash.providerHash(vendor: inst.providerType.rawValue, baseURL: inst.customBaseURL,
                                                             displayName: inst.label, models: models),
                bytes: 0, flags: flags, credentialTags: tags.isEmpty ? nil : tags))
        }
        for group in config.modelGroups where s.modelGroupIds.contains(group.id) {
            out.items.append(HandoffItem(
                id: HandoffItem.itemId(.modelGroup, group.id), kind: .modelGroup, title: group.name, updatedAt: Date(timeIntervalSince1970: 0),
                contentHash: HandoffContentHash.providerHash(vendor: "group", baseURL: nil, displayName: group.name,
                                                             models: group.memberEntryIds),
                bytes: 0))
        }

        // Memory and soul.
        let memDir = AIChatViewModel.minisMemoryPersistentDir
        for name in s.memoryFiles.sorted() {
            let url = memDir.appendingPathComponent(name)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            let kind: HandoffItem.Kind = name == "GLOBAL.md" ? .memoryGlobal : (name == "SOUL.md" ? .soul : .memoryDaily)
            let rid = kind == .memoryDaily ? String(name.dropLast(3)) : name
            out.items.append(HandoffItem(id: HandoffItem.itemId(kind, rid), kind: kind, title: name, updatedAt: mtime,
                                         contentHash: HandoffContentHash.textHash(text), bytes: Int64(text.utf8.count)))
        }

        // Environment variables.
        let envEntries = await MainActor.run { EnvVarStore.shared.entries }
        for e in envEntries where s.envVarNames.contains(where: { $0.uppercased() == e.key.uppercased() }) {
            let value = EnvVarStore.loadValueSync(forKey: e.key) ?? ""
            var tags: [String: String] = [:]
            if s.includeCredentials, !value.isEmpty {
                tags["env:\(e.key.uppercased())"] = HandoffContentHash.credentialTag(transferId: transferId, value: value)
                out.credentials.append(.init(key: "env:\(e.key.uppercased())", label: e.key))
            }
            out.items.append(HandoffItem(id: HandoffItem.itemId(.envVar, e.key), kind: .envVar, title: e.key,
                                         updatedAt: e.createdAt,
                                         contentHash: HandoffContentHash.credentialTag(transferId: transferId, value: value),
                                         bytes: 0, flags: tags.isEmpty ? [] : ["contains_credentials"],
                                         credentialTags: tags.isEmpty ? nil : tags))
        }

        // MCP servers: the server's own JSON is its "value".
        if !s.mcpServerIds.isEmpty,
           let data = try? Data(contentsOf: MCPStore.syncFileURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let servers = root["mcpServers"] as? [String: Any] {
            for id in s.mcpServerIds.sorted() {
                guard let server = servers[id] else { continue }
                let canon = HandoffJSON(any: server)?.canonicalString ?? "\(server)"
                out.items.append(HandoffItem(id: HandoffItem.itemId(.mcpServer, id), kind: .mcpServer, title: id,
                                             updatedAt: Date(timeIntervalSince1970: 0),
                                             contentHash: HandoffContentHash.credentialTag(transferId: transferId, value: canon),
                                             bytes: Int64(canon.utf8.count)))
            }
        }
        return out
    }

    /// A media path relative to the session directory (`<sid>/attachments/x` -> `attachments/x`).
    static func relativeInSession(_ path: String, _ sid: String) -> String {
        path.hasPrefix(sid + "/") ? String(path.dropFirst(sid.count + 1)) : path
    }

    struct FileHash { var path: String; var sha256: String; var size: Int64; var url: URL }

    /// Every regular, non-hidden file under `dir` (same rule as the backup tree export).
    static func fileHashes(_ dir: URL) -> [FileHash] {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                      options: [.skipsHiddenFiles]) else { return [] }
        let base = dir.resolvingSymlinksInPath().path + "/"
        var out: [FileHash] = []
        for case let url as URL in en {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            let full = url.resolvingSymlinksInPath().path
            let rel = full.hasPrefix(base) ? String(full.dropFirst(base.count)) : url.lastPathComponent
            out.append(FileHash(path: rel, sha256: HandoffHash.sha256Hex(data), size: Int64(data.count), url: url))
        }
        return out
    }

    static func directorySize(_ dir: URL) -> Int64 {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey],
                                                      options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in en {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    /// ELF / Mach-O architecture of a file, for `platform_binary:<arch>`.
    static func binaryArch(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 20), head.count >= 20 else { return nil }
        let b = [UInt8](head)
        if b[0] == 0x7F, b[1] == 0x45, b[2] == 0x4C, b[3] == 0x46 {
            let machine = UInt16(b[18]) | (UInt16(b[19]) << 8)
            switch machine {
            case 0xB7: return "aarch64"
            case 0x3E: return "x86_64"
            case 0x28: return "arm"
            default: return "elf-\(machine)"
            }
        }
        if (b[0] == 0xCF && b[1] == 0xFA && b[2] == 0xED && b[3] == 0xFE) { return "macho" }
        return nil
    }
}

/// The platform string written into packages and HELLO (an open string).
enum HandoffPlatform {
    static var current: String {
        #if os(macOS)
        return "macos"
        #else
        if ProcessInfo.processInfo.isiOSAppOnMac { return "macos" }
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #endif
    }
}
