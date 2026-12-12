import Foundation
import SQLite3

extension ChatStore {
    /// [FEAT-261105-15] Clear a session for a handoff "replace": messages and
    /// compact markers whose ids the package does not have are deleted the
    /// ordinary way (marked for cloud deletion, so in a shared sync domain the
    /// other devices drop them too - the receive page says so); rows the
    /// package does have are removed WITHOUT a delete mark, because the
    /// importer writes them back right after with the package's content and a
    /// queued delete would wipe them on the other devices.
    /// Returns how many local-only messages were deleted.
    @discardableResult
    func handoffClearForReplace(sessionId: String, keepMessageIds: Set<String>, keepMarkerIds: Set<String>) -> Int {
        invalidateSessionListCache(sessionId: sessionId)
        func ids(_ sql: String) -> [String] {
            var out: [String] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
                while sqlite3_step(stmt) == SQLITE_ROW { out.append(String(cString: sqlite3_column_text(stmt, 0))) }
            }
            sqlite3_finalize(stmt)
            return out
        }
        func delete(_ table: String, _ id: String) {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM \(table) WHERE id = ?", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        var dropped = 0
        for id in ids("SELECT id FROM messages WHERE session_id = ?") {
            if !keepMessageIds.contains(id) {
                markDirty(recordType: "Message", recordId: id, operation: "delete")
                dropped += 1
            }
            delete("messages", id)
        }
        for id in ids("SELECT id FROM compact_markers WHERE session_id = ?") {
            if !keepMarkerIds.contains(id) { markDirty(recordType: "CompactMarker", recordId: id, operation: "delete") }
            delete("compact_markers", id)
        }
        storePreview(sessionId: sessionId, text: nil, sortOrder: nil)
        return dropped
    }

    /// [FEAT-261105-15 edge cases C5] The lineage of a copy made before an
    /// undo (an existing lineage is overwritten: the copy was just created).
    func handoffSetLineage(sessionId: String, lineage: String) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE sessions SET lineage = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (lineage as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (sessionId as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        invalidateSessionListCache(sessionId: sessionId)
        markDirty(recordType: "Session", recordId: sessionId)
    }

    /// [FEAT-261105-15 edge cases M9] Forget this device's deletion records
    /// of these messages / markers, so an undo can bring them back.
    func handoffClearTombstones(recordIds: [String]) {
        guard !recordIds.isEmpty else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM deleted_record_tombstones WHERE record_id = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for id in recordIds {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
    }
}
