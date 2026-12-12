import Foundation

/// [FIX-261106-05] Restore decisions that the restore page promises, as pure
/// logic (MinisTests/Standalone/BackupRestoreRulesTests.swift). Lives in
/// Shared/Platform, a synchronized folder of both app targets, so no project
/// file change is needed; the importer that uses it is in Agent/Backup.
///
/// The page says "Other items are only replaced when the backup's copy is
/// newer. Nothing that exists only on this device is deleted." Two places did
/// not keep that promise: MCP servers were restored by replacing the whole
/// servers.json (deleting servers that exist only here), and memory / Soul
/// files and session / shared / skill files were overwritten whenever the
/// content differed, so an old backup replaced a GLOBAL.md edited since.
enum BackupRestoreRules {

    /// Slack for filesystem and ZIP timestamp resolution.
    static let timestampSlack: TimeInterval = 2

    /// Whether a local file that differs from the backup's copy is kept.
    ///
    /// The package's own file dates are useless (ZIP has 2-second resolution
    /// and extraction does not restore them), so the comparison is the local
    /// file's modification time against the moment the backup was taken: a
    /// file changed here after that moment is newer than anything in the
    /// backup and stays. Either time unknown -> keep the local file; the
    /// restore report counts it, so the user can see it was not replaced.
    static func keepsLocal(localModified: Date?, backupCreatedAt: Date?) -> Bool {
        guard let backupCreatedAt, let localModified else { return true }
        return localModified > backupCreatedAt.addingTimeInterval(timestampSlack)
    }

    /// servers.json after a restore: the backup's servers added or updated by
    /// id (the backup's definition wins for the same id), servers that exist
    /// only here kept, and any other top-level key of the local file kept
    /// (the backup's fills in keys the local file lacks).
    static func mergedMCPServers(local: [String: Any]?, backup: [String: Any]) -> (merged: [String: Any], added: Int, updated: Int) {
        var root = local ?? [:]
        for (k, v) in backup where k != "mcpServers" && root[k] == nil { root[k] = v }
        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        var added = 0, updated = 0
        for (id, def) in (backup["mcpServers"] as? [String: Any]) ?? [:] {
            if let mine = servers[id] {
                if !NSDictionary(dictionary: ["v": mine]).isEqual(to: ["v": def]) { updated += 1 }
            } else {
                added += 1
            }
            servers[id] = def
        }
        root["mcpServers"] = servers
        return (root, added, updated)
    }
}

/// [FIX-261106-05] Carries "keep a local file changed after the backup" into
/// the shared tree copier and counts what it kept. nil on an import that
/// carries the user's own per-item choice (handoff), which replaces as told.
final class BackupLocalNewerPolicy {
    let backupCreatedAt: Date?
    private(set) var kept = 0

    init(backupCreatedAt: Date?) { self.backupCreatedAt = backupCreatedAt }

    /// True when `dest` exists, differs from `incoming`, and is to be kept.
    func keeps(existing dest: URL, incoming: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dest.path) else { return false }
        if fm.contentsEqual(atPath: dest.path, andPath: incoming.path) { return false }
        let mtime = (try? dest.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard BackupRestoreRules.keepsLocal(localModified: mtime, backupCreatedAt: backupCreatedAt) else { return false }
        kept += 1
        return true
    }
}
