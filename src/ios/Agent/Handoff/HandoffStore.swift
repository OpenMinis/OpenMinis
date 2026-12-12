import Foundation
import SQLite3

private let logger = AppLogger(category: "Handoff")

/// [FEAT-261105-15] The device-local handoff tables.
///
/// Their own database, `Application Support/Handoff/handoff.db`, not minis.db:
/// nothing here may ever sync, be backed up or be handed off, and keeping it
/// out of the chat store means no sync whitelist, backup exporter or schema
/// migration of minis.db has to know it exists. Every table is created with
/// IF NOT EXISTS; a later version only adds nullable columns.
actor HandoffStore {
    static let shared = HandoffStore()
    static let schemaVersion = 1

    private var db: OpaquePointer?

    static var directory: URL { AppDirectories.applicationSupport.appendingPathComponent("Handoff", isDirectory: true) }
    static var databaseURL: URL { directory.appendingPathComponent("handoff.db") }

    init(url: URL = HandoffStore.databaseURL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        if sqlite3_open(url.path, &handle) == SQLITE_OK {
            db = handle
            for sql in Self.schema { sqlite3_exec(handle, sql, nil, nil, nil) }
        } else {
            logger.error("[Handoff] cannot open \(url.lastPathComponent)")
        }
    }

    static let schema = [
        "PRAGMA journal_mode=WAL",
        """
        CREATE TABLE IF NOT EXISTS handoff_base (
            peer_fp TEXT NOT NULL, item_id TEXT NOT NULL, hash TEXT NOT NULL, at REAL NOT NULL,
            PRIMARY KEY (peer_fp, item_id))
        """,
        """
        CREATE TABLE IF NOT EXISTS handoff_local_state (
            session_id TEXT PRIMARY KEY, hidden_at REAL NOT NULL, handed_off_to_fp TEXT, transfer_id TEXT)
        """,
        """
        CREATE TABLE IF NOT EXISTS handoff_snapshot (
            id TEXT PRIMARY KEY, transfer_id TEXT NOT NULL, items_json TEXT NOT NULL,
            created_at REAL NOT NULL, expires_at REAL NOT NULL, location TEXT NOT NULL, undone_at REAL)
        """,
        """
        CREATE TABLE IF NOT EXISTS handoff_transfer (
            transfer_id TEXT PRIMARY KEY, peer_fp TEXT, role TEXT NOT NULL, state TEXT NOT NULL,
            created_at REAL NOT NULL, expires_at REAL NOT NULL)
        """,
        // [edge cases C5] What each replaced item looked like right after the
        // replace: {item_id: {"hash", "ids"}}. Nullable; fails harmlessly
        // when the column is already there.
        "ALTER TABLE handoff_snapshot ADD COLUMN after_json TEXT",
        // [edge cases M3] The last 8 content hashes of each item on this device.
        """
        CREATE TABLE IF NOT EXISTS handoff_hash_history (
            item_id TEXT NOT NULL, hash TEXT NOT NULL, at REAL NOT NULL, PRIMARY KEY (item_id, hash))
        """,
    ]

    // MARK: handoff_hash_history (M3)

    static let historyDepth = 8

    func recordHash(item: String, hash: String, at: Date = Date()) {
        run("INSERT OR REPLACE INTO handoff_hash_history (item_id, hash, at) VALUES (?, ?, ?)", [item, hash, at])
        run("""
            DELETE FROM handoff_hash_history WHERE item_id = ? AND hash NOT IN
              (SELECT hash FROM handoff_hash_history WHERE item_id = ? ORDER BY at DESC LIMIT \(Self.historyDepth))
            """, [item, item])
    }

    /// Newest first.
    func recentHashes(item: String) -> [String] {
        rows("SELECT hash FROM handoff_hash_history WHERE item_id = ? ORDER BY at DESC LIMIT \(Self.historyDepth)",
             [item], columns: 1).compactMap { $0[0] as? String }
    }

    // MARK: Snapshot "after" state (C5)

    struct AfterState: Codable, Equatable { var hash: String; var ids: [String] }

    func setAfterState(snapshotId: String, _ after: [String: AfterState]) {
        let text = (try? JSONEncoder().encode(after)).map { String(decoding: $0, as: UTF8.self) }
        run("UPDATE handoff_snapshot SET after_json = ? WHERE id = ?", [text, snapshotId])
    }

    func afterState(snapshotId: String) -> [String: AfterState] {
        guard let j = rows("SELECT after_json FROM handoff_snapshot WHERE id = ?", [snapshotId], columns: 1).first?[0] as? String else { return [:] }
        return (try? JSONDecoder().decode([String: AfterState].self, from: Data(j.utf8))) ?? [:]
    }

    // MARK: Generic helpers

    private func run(_ sql: String, _ binds: [Any?]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        sqlite3_step(stmt)
    }

    private func rows(_ sql: String, _ binds: [Any?], columns: Int) -> [[Any?]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, binds)
        var out: [[Any?]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((0..<columns).map { i -> Any? in
                switch sqlite3_column_type(stmt, Int32(i)) {
                case SQLITE_NULL: return nil
                case SQLITE_FLOAT, SQLITE_INTEGER: return sqlite3_column_double(stmt, Int32(i))
                default: return String(cString: sqlite3_column_text(stmt, Int32(i)))
                }
            })
        }
        return out
    }

    private func bind(_ stmt: OpaquePointer?, _ binds: [Any?]) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, v) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case let s as String: sqlite3_bind_text(stmt, idx, s, -1, transient)
            case let d as Double: sqlite3_bind_double(stmt, idx, d)
            case let d as Date: sqlite3_bind_double(stmt, idx, d.timeIntervalSince1970)
            default: sqlite3_bind_null(stmt, idx)
            }
        }
    }

    // MARK: handoff_base

    func base(peer: String, item: String) -> String? {
        rows("SELECT hash FROM handoff_base WHERE peer_fp = ? AND item_id = ?", [peer, item], columns: 1).first?[0] as? String
    }

    func setBase(peer: String, item: String, hash: String) {
        run("INSERT OR REPLACE INTO handoff_base (peer_fp, item_id, hash, at) VALUES (?, ?, ?, ?)", [peer, item, hash, Date()])
    }

    // MARK: handoff_local_state ("move" on the source, device-only)

    func hide(sessionId: String, handedOffTo fp: String?, transferId: String) {
        run("INSERT OR REPLACE INTO handoff_local_state (session_id, hidden_at, handed_off_to_fp, transfer_id) VALUES (?, ?, ?, ?)",
            [sessionId, Date(), fp, transferId])
    }

    func unhide(sessionId: String) {
        run("DELETE FROM handoff_local_state WHERE session_id = ?", [sessionId])
    }

    func hiddenSessionIds() -> Set<String> {
        Set(rows("SELECT session_id FROM handoff_local_state", [], columns: 1).compactMap { $0[0] as? String })
    }

    // MARK: handoff_snapshot (7-day undo of "replace")

    struct Snapshot: Equatable {
        var id: String
        var transferId: String
        var items: [String]
        var createdAt: Date
        var expiresAt: Date
        /// Path of the snapshot package, relative to `HandoffStore.directory`.
        var location: String
        var undoneAt: Date?
    }

    func addSnapshot(_ s: Snapshot) {
        let items = (try? JSONEncoder().encode(s.items)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        run("INSERT OR REPLACE INTO handoff_snapshot (id, transfer_id, items_json, created_at, expires_at, location, undone_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
            [s.id, s.transferId, items, s.createdAt, s.expiresAt, s.location, s.undoneAt])
    }

    func snapshots() -> [Snapshot] {
        rows("SELECT id, transfer_id, items_json, created_at, expires_at, location, undone_at FROM handoff_snapshot ORDER BY created_at DESC",
             [], columns: 7).compactMap { r in
            guard let id = r[0] as? String, let t = r[1] as? String, let j = r[2] as? String,
                  let c = r[3] as? Double, let e = r[4] as? Double, let l = r[5] as? String else { return nil }
            let items = (try? JSONDecoder().decode([String].self, from: Data(j.utf8))) ?? []
            return Snapshot(id: id, transferId: t, items: items, createdAt: Date(timeIntervalSince1970: c),
                            expiresAt: Date(timeIntervalSince1970: e), location: l,
                            undoneAt: (r[6] as? Double).map { Date(timeIntervalSince1970: $0) })
        }
    }

    func markUndone(snapshotId: String) {
        run("UPDATE handoff_snapshot SET undone_at = ? WHERE id = ?", [Date(), snapshotId])
    }

    /// Deletes expired snapshots and their packages; returns how many.
    @discardableResult
    func pruneSnapshots(now: Date = Date()) -> Int {
        let old = snapshots().filter { $0.expiresAt < now }
        for s in old {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(s.location))
            HandoffSecrets.delete(account: "snapshot.\(s.id)")
            run("DELETE FROM handoff_snapshot WHERE id = ?", [s.id])
        }
        return old.count
    }

    // MARK: handoff_transfer (replay / resume bookkeeping)

    func recordTransfer(_ id: String, peer: String?, role: String, state: String, ttl: TimeInterval = 24 * 3600) {
        let now = Date()
        run("INSERT OR REPLACE INTO handoff_transfer (transfer_id, peer_fp, role, state, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)",
            [id, peer, role, state, now, now.addingTimeInterval(ttl)])
    }

    func transferState(_ id: String) -> (peer: String?, role: String, state: String)? {
        guard let r = rows("SELECT peer_fp, role, state FROM handoff_transfer WHERE transfer_id = ? AND expires_at > ?",
                           [id, Date()], columns: 3).first else { return nil }
        return (r[0] as? String, (r[1] as? String) ?? "", (r[2] as? String) ?? "")
    }
}

/// [FEAT-261105-15] This-device-only keychain items for handoff (snapshot
/// passwords, bundle keys, later the trust table): never synchronizable,
/// never in an iCloud or device backup restore to another phone.
enum HandoffSecrets {
    static let service = "com.openminis.app.handoff"

    /// The Mac app keeps every item in the data-protection keychain
    /// (src/macos/Security/DataProtectionKeychain.swift).
    private static func scoped(_ q: [String: Any]) -> [String: Any] {
        var q = q
        #if os(macOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    static func save(_ data: Data, account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(scoped(base) as CFDictionary)
        var add = scoped(base)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess { logger.error("[Handoff] keychain save \(account) failed: \(status)") }
    }

    static func load(account: String) -> Data? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(scoped(q) as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func delete(account: String) {
        SecItemDelete(scoped([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                              kSecAttrAccount as String: account]) as CFDictionary)
    }
}
