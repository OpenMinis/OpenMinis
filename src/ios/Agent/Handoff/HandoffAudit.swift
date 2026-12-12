import Foundation

private let logger = AppLogger(category: "Handoff")

/// [FEAT-261105-15] Device-local record of every handoff sent or received: time, peer, transfer id, items,
/// credential NAMES (never values), outcome.
///
/// A JSONL file of its own under Application Support/Handoff rather than the
/// config audit database: that table models one config key changing from an
/// old to a new value, which a transfer of several items is not. Never in a
/// backup or a handoff package (Application Support/Handoff is not exported).
enum HandoffAudit {
    enum Direction: String, Codable { case send, receive, undo }

    struct Entry: Codable, Equatable {
        var at: Date = Date()
        var direction: Direction
        var transferId: String
        var peerName: String?
        var peerFp: String?
        var items: [String]
        var credentials: [String]
        var outcome: String
        /// receive: item id -> chosen option and result.
        var details: [String: String]? = nil
        /// [routes] send: the kind of route that carried it (lan, usb, ...).
        var route: String? = nil
    }

    static var fileURL: URL {
        AppDirectories.applicationSupport.appendingPathComponent("Handoff/audit.jsonl")
    }

    private static let queue = DispatchQueue(label: "handoff.audit")

    static func record(_ e: Entry) {
        queue.sync {
            let url = fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard var line = try? enc.encode(e) else { return }
            line.append(0x0A)
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: line)
            } else {
                try? line.write(to: url, options: .atomic)
            }
        }
        logger.info("[Handoff] audit \(e.direction.rawValue) transfer=\(e.transferId) items=\(e.items.count) credentials=\(e.credentials.count) outcome=\(e.outcome)")
    }

    /// Newest first.
    static func entries(limit: Int = 200) -> [Entry] {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL) else { return [] }
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let rows = data.split(separator: 0x0A).compactMap { try? dec.decode(Entry.self, from: Data($0)) }
            return Array(rows.suffix(limit).reversed())
        }
    }
}

/// [FEAT-261105-15] `sync_universe` (package.md 9): a hash naming this
/// device's iCloud sync domain, nil when V2 sync is off or no account.
///
/// The account part is the archived `ubiquityIdentityToken`, which is opaque
/// and changes with the iCloud account; whether the iOS app and the Mac app
/// (different bundle ids, same container) get the same token is unverified,
/// so the receive page treats "different" as cross-domain - the safe default.
enum HandoffSyncUniverse {
    static let container = "iCloud.com.openminis.app"

    static func current() -> String? {
        guard UserDefaults.standard.bool(forKey: "cloudSync.v2.enabled"),
              let token = FileManager.default.ubiquityIdentityToken,
              let archived = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        else { return nil }
        return HandoffContentHash.syncUniverse(container: container, zoneOwner: HandoffHash.sha256Hex(archived))
    }
}
