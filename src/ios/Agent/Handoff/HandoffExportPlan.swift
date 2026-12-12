import Foundation

/// [FEAT-261105-15] What a scoped (handoff) export writes. Given to `BackupExporter.Options.handoff`;
/// nil there is the ordinary whole-device backup, unchanged.
///
/// Ids are bare record ids (no `<Type>:` prefix).
struct HandoffExportPlan {
    var sessionIds: Set<String> = []
    var skillIds: Set<String> = []
    var providerIds: Set<String> = []
    var modelGroupIds: Set<String> = []
    /// File names in the memory directory: `GLOBAL.md`, `SOUL.md` (and its
    /// icon sidecar), `YYYY-MM-DD.md`.
    var memoryFiles: Set<String> = []
    /// Upper-cased names.
    var envVarNames: Set<String> = []
    var mcpServerIds: Set<String> = []
    /// Message-referenced paths per session (`attachments/x.png`): never excluded.
    var referencedPaths: [String: Set<String>] = [:]
    /// `"<sid>/<rel>"` the sender chose to include despite a default exclusion.
    var forceInclude: Set<String> = []
    /// `"<sid>/<rel>"` the sender unticked (never a message-referenced file).
    var forceExclude: Set<String> = []
    var applyExclusions = true
    /// [edge cases 1.3] "Send as it is now": close unanswered tool calls with
    /// a cancelled result in the package's copy.
    var cancelDanglingTools = false
    /// [edge cases M10] Files of the shared folder the chats refer to,
    /// relative to it (`reports/q3.pdf`).
    var sharedPaths: Set<String> = []
    /// The manifest block; `excluded` is filled in by the export.
    var block: HandoffManifestBlock

    var categories: Set<BackupCategory> {
        var c: Set<BackupCategory> = []
        if !sessionIds.isEmpty { c.insert(.chats) }
        if !skillIds.isEmpty { c.insert(.skills) }
        if !memoryFiles.isEmpty { c.insert(.memory) }
        if !providerIds.isEmpty || !modelGroupIds.isEmpty { c.insert(.providers) }
        if !mcpServerIds.isEmpty { c.insert(.mcpServers) }
        if !envVarNames.isEmpty { c.insert(.environmentVariables) }
        if !sharedPaths.isEmpty { c.insert(.sharedFiles) }
        return c
    }

    /// The tree-export hook: whether a session file is left out, and why.
    func exclusion(sessionId: String, relativePath rel: String, isDirectory: Bool) -> HandoffExclusion.Match? {
        guard applyExclusions, !forceInclude.contains("\(sessionId)/\(rel)") else { return nil }
        let refs = referencedPaths[sessionId] ?? []
        if !isDirectory, forceExclude.contains("\(sessionId)/\(rel)"), !refs.contains(rel) {
            return .init(reason: "user_unticked", pattern: rel)
        }
        return isDirectory ? HandoffExclusion.matchDirectory(rel, referenced: refs)
                           : HandoffExclusion.match(rel, referenced: refs)
    }

    static func excludedEntry(_ f: BackupFileTreeExporter.ExcludedFile) -> HandoffManifestBlock.Excluded {
        .init(item: HandoffItem.itemId(.session, f.sessionId), path: f.path, reason: f.reason, pattern: f.pattern)
    }

    func memoryNameInScope(_ name: String) -> Bool {
        if memoryFiles.contains(name) { return true }
        // The persona's avatar travels with SOUL.md.
        return name == SoulIconImage.sidecarName && memoryFiles.contains("SOUL.md")
    }
}

extension ProviderConfig {
    /// [FEAT-261105-15] Only the chosen providers (with their model entries)
    /// and model groups, and the bindings of the chats being sent. Device-wide
    /// defaults are not carried: a handoff must not change which group is the
    /// receiver's default.
    func handoffScoped(instances: Set<String>, groups: Set<String>, sessions: Set<String>) -> ProviderConfig {
        var config = self
        config.instances.removeAll { !instances.contains($0.id) }
        config.modelEntries.removeAll { !instances.contains($0.providerInstanceId) }
        let keptEntries = Set(config.modelEntries.flatMap { [$0.id, $0.uuid] })
        config.modelGroups.removeAll { !groups.contains($0.id) }
        config.defaultPrimaryGroupId = nil
        config.defaultSubGroupId = nil
        config.voiceInputGroupId = nil
        config.voiceOutputGroupId = nil
        config.visionGroupId = nil
        config.agentLoopGroupIds = []
        config.agentLoopModelEntryIds = []
        func keeps(_ source: SessionModelSource) -> Bool {
            switch source {
            case .directEntry(let entryID, _): return keptEntries.contains(entryID)
            case .group(let groupID, _): return groups.contains(groupID)
            }
        }
        config.sessionBindings = config.sessionBindings.filter { sid, b in
            sessions.contains(sid) && keeps(b.primarySource) && b.subModelSource.map(keeps) != false
        }
        return config
    }
}

extension BackupSecrets {
    /// [FEAT-261105-15] Only the credentials of the items being sent.
    func handoffScoped(_ plan: HandoffExportPlan) -> BackupSecrets {
        var s = self
        s.providers.removeAll { !plan.providerIds.contains($0.instanceId) }
        s.envVars.removeAll { !plan.envVarNames.contains($0.name.uppercased()) }
        s.mcpOAuth.removeAll { !plan.mcpServerIds.contains($0.serverId) }
        return s
    }
}
