import Foundation

/// [FEAT-261105-15 M3] The receive-side states.
/// Pure logic (vectors `conflict.*`, `conflict_defaults`); `HandoffReceiver`
/// feeds it the local and incoming hashes.
enum HandoffConflict {
    enum State: String, Codable, CaseIterable {
        case new
        case same
        case incomingNewer = "incoming_newer"
        case localNewer = "local_newer"
        case bothChanged = "both_changed"

        /// Order of the groups on the receive page: the ones needing a decision first.
        var pageOrder: Int {
            switch self {
            case .bothChanged: return 0
            case .localNewer: return 1
            case .incomingNewer: return 2
            case .new: return 3
            case .same: return 4
            }
        }
    }

    enum Option: String, Codable, CaseIterable {
        case merge
        case replace
        case keepBoth = "keep_both"
        case skip
    }

    /// conflict.md 3. `offsetS` = sender clock minus receiver clock.
    struct Clock: Equatable {
        var offsetS: Int64 = 0
        var errorS: Int64 = 0
        static let offline = Clock()
        var tooFarApart: Bool { abs(offsetS) > 60 }
    }

    static func timeOrder(localMs: Int64, incomingMs: Int64, clock: Clock) -> State {
        if clock.tooFarApart { return .bothChanged }
        let l = floorDiv(localMs, 1000)
        let i = floorDiv(incomingMs, 1000) - clock.offsetS
        let tolerance = max(2, clock.errorS)
        if abs(i - l) <= tolerance { return .bothChanged }
        return i > l ? .incomingNewer : .localNewer
    }

    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        a >= 0 ? a / b : -((-a + b - 1) / b)
    }

    /// Three-way against the last exchanged hash; nil without a base.
    static func byBase(local: String, incoming: String, base: String?) -> State? {
        guard let base else { return nil }
        if local == base && incoming != base { return .incomingNewer }
        if incoming == base && local != base { return .localNewer }
        return .bothChanged
    }

    struct Input {
        var kind: String
        /// nil = not on this device.
        var localHash: String?
        var incomingHash: String
        var base: String?
        /// Sessions: the message-list relation (merge.md 2 step 3).
        var relation: HandoffMergeRelation.Relation?
        /// memory_daily: the two texts.
        var localText: String?
        var incomingText: String?
        var localUpdatedMs: Int64 = 0
        var incomingUpdatedMs: Int64 = 0
        var clock: Clock = .offline
        /// [M3] The sender's earlier hashes of the item.
        var recentHashes: [String] = []
    }

    static func classify(_ x: Input) -> State {
        guard let local = x.localHash else { return .new }
        if local == x.incomingHash { return .same }
        // [M3] This device's version is one the sender had before: the
        // package is a fast-forward of it, whoever passed it on in between.
        if x.recentHashes.contains(local) { return .incomingNewer }
        if let b = byBase(local: local, incoming: x.incomingHash, base: x.base) { return b }
        switch x.kind {
        case HandoffItem.Kind.session.rawValue:
            switch x.relation {
            case .localNewer: return .localNewer
            case .incomingNewer: return .incomingNewer
            case .diverged: return .bothChanged
            case .sameMessages, .none:
                return timeOrder(localMs: x.localUpdatedMs, incomingMs: x.incomingUpdatedMs, clock: x.clock)
            }
        case HandoffItem.Kind.memoryDaily.rawValue:
            let l = x.localText ?? "", i = x.incomingText ?? ""
            if i.utf8.starts(with: l.utf8) { return .incomingNewer }
            if l.utf8.starts(with: i.utf8) { return .localNewer }
            return .bothChanged
        case HandoffItem.Kind.envVar.rawValue, HandoffItem.Kind.mcpServer.rawValue:
            return .bothChanged
        default:
            return timeOrder(localMs: x.localUpdatedMs, incomingMs: x.incomingUpdatedMs, clock: x.clock)
        }
    }

    static func options(kind: String) -> [Option] {
        switch HandoffItem.Kind(rawValue: kind) {
        case .session, .provider, .modelGroup: return [.merge, .replace, .keepBoth, .skip]
        case .skill: return [.replace, .keepBoth, .skip]
        // [edge cases 6] Daily files merge by entry; GLOBAL / SOUL never merge
        // (keep this device's, replace with an undo snapshot, or keep both).
        case .memoryDaily: return [.merge, .replace, .keepBoth, .skip]
        case .memoryGlobal, .soul: return [.replace, .keepBoth, .skip]
        case .envVar, .mcpServer: return [.replace, .skip]
        case .none: return [.skip]
        }
    }

    /// conflict.md 4. A local change is never overwritten by default.
    static func defaultOption(kind: String, state: State, sameSyncUniverse: Bool, mergeOK: Bool) -> Option {
        guard let k = HandoffItem.Kind(rawValue: kind) else { return .skip }
        switch state {
        case .new:
            switch k {
            case .memoryGlobal, .soul, .envVar, .mcpServer: return .replace   // nothing here to replace: an insert
            default: return .merge
            }
        case .same: return .skip
        case .incomingNewer:
            switch k {
            case .session: return mergeOK ? .merge : .keepBoth
            case .skill: return .replace
            case .provider, .modelGroup, .memoryDaily: return .merge
            // [edge cases 6, 7] GLOBAL / SOUL keep this device's copy, and a
            // variable's value or an MCP server is never overwritten by default.
            case .memoryGlobal, .soul, .envVar, .mcpServer: return .skip
            }
        case .localNewer:
            switch k {
            case .provider, .modelGroup: return .merge
            default: return .skip
            }
        case .bothChanged:
            switch k {
            case .session: return sameSyncUniverse && mergeOK ? .merge : .keepBoth
            case .skill: return .keepBoth
            case .provider, .modelGroup, .memoryDaily: return .merge
            case .memoryGlobal, .soul, .envVar, .mcpServer: return .skip
            }
        }
    }
}

/// [FEAT-261105-15] merge.md 2 steps 1-3: how two message id lists relate.
/// The full merge (turn units, repairs) is `HandoffMerge`.
enum HandoffMergeRelation {
    enum Relation: String, Codable {
        case sameMessages = "same_messages"
        case localNewer = "local_newer"
        case incomingNewer = "incoming_newer"
        case diverged
    }

    struct Split: Equatable {
        var prefix: [String]
        var localTail: [String]
        var incomingTail: [String]
        var relation: Relation
    }

    static func split(local: [String], incoming rawIncoming: [String], tombstones: Set<String> = []) -> Split {
        let incoming = rawIncoming.filter { !tombstones.contains($0) }
        var k = 0
        while k < min(local.count, incoming.count) && local[k] == incoming[k] { k += 1 }
        let p = Array(local[..<k]), tl = Array(local[k...]), tr = Array(incoming[k...])
        let relation: Relation
        if Set(tr).isSubset(of: Set(tl)) {
            relation = tl.isEmpty && tr.isEmpty ? .sameMessages : .localNewer
        } else if Set(tl).isSubset(of: Set(tr)) {
            relation = .incomingNewer
        } else {
            relation = .diverged
        }
        return Split(prefix: p, localTail: tl, incomingTail: tr, relation: relation)
    }
}
