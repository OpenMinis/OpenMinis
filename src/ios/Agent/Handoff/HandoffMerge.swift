import CryptoKit
import Foundation

/// [FEAT-261105-15 M5] Complementary merge of a chat's messages
/// - the sequence, the messages (parts, times, sort order), the repairs and
/// warnings in order.
///
/// Works on messages in the vector / package JSON shape
/// (`{"id","role","createdAtMs","updatedAtMs"?,"parts":[{"type","value"}]}`)
/// so the receiver can merge package records and this device's records
/// without a lossy round trip through RawMessage.
enum HandoffMerge {
    static let placeholderText = "Tool execution was interrupted by an unexpected error."

    /// One message; a class so the repairs can edit it in place, as the
    /// reference edits its dicts.
    final class Msg {
        var id: String
        var role: String
        var createdAtMs: Int64
        var updatedAtMs: Int64?
        var parts: [[String: Any]]
        var sortOrder: Int?
        /// The record it came from (package or this device), for writing back.
        var source: [String: Any]?
        /// "local" | "incoming" | "repair"
        var origin: String

        init(id: String, role: String, createdAtMs: Int64, updatedAtMs: Int64?, parts: [[String: Any]],
             source: [String: Any]? = nil, origin: String) {
            self.id = id; self.role = role; self.createdAtMs = createdAtMs; self.updatedAtMs = updatedAtMs
            self.parts = parts; self.source = source; self.origin = origin
        }

        convenience init?(json: [String: Any], origin: String) {
            guard let id = json["id"] as? String, let role = json["role"] as? String,
                  let created = (json["createdAtMs"] as? NSNumber)?.int64Value else { return nil }
            self.init(id: id, role: role, createdAtMs: created, updatedAtMs: (json["updatedAtMs"] as? NSNumber)?.int64Value,
                      parts: json["parts"] as? [[String: Any]] ?? [], source: json, origin: origin)
        }

        func copy() -> Msg {
            let m = Msg(id: id, role: role, createdAtMs: createdAtMs, updatedAtMs: updatedAtMs, parts: parts,
                        source: source, origin: origin)
            m.sortOrder = sortOrder
            return m
        }

        var updated: Int64 { updatedAtMs ?? createdAtMs }

        /// The vector shape.
        var json: [String: Any] {
            var o: [String: Any] = ["id": id, "role": role, "createdAtMs": createdAtMs, "parts": parts]
            if let updatedAtMs { o["updatedAtMs"] = updatedAtMs }
            if let sortOrder { o["sortOrder"] = sortOrder }
            return o
        }
    }

    struct Result {
        var outcome: String?            // "skipped_running"
        var relation: HandoffMergeRelation.Relation = .sameMessages
        var stable = true
        var shifted: [[String: Any]] = []
        var messages: [Msg] = []
        var markers: [String] = []
        var repairs: [[String: Any]] = []
        var warnings: [[String: Any]] = []
        var violations: [String] = []
        var sequence: [String] { messages.map(\.id) }
        var forkPointMessageId: String?
        /// Message ids both sides had (the preview's grey bar).
        var common: Set<String> = []

        /// merge.md 3.
        var recommendReasons: [String] {
            var r: [String] = []
            if !stable { r.append("unstable") }
            if !shifted.isEmpty { r.append("times_adjusted") }
            let structural: Set<String> = ["R1", "R2", "R3", "R4", "R5", "R7"]
            if repairs.filter({ structural.contains($0["rule"] as? String ?? "") }).count > 3 { r.append("many_repairs") }
            if repairs.contains(where: { $0["rule"] as? String == "R6" }) { r.append("edited_both_sides") }
            return r
        }
        var mergeOK: Bool { stable && violations.isEmpty }
    }

    // MARK: Part helpers

    static func value(_ p: [String: Any]) -> [String: Any] { p["value"] as? [String: Any] ?? [:] }
    static func type(_ p: [String: Any]) -> String { p["type"] as? String ?? "" }
    static func tid(_ p: [String: Any]) -> String { HandoffContentHash.normalizedToolId(value(p)["toolUseId"] as? String ?? "") }

    static func setToolId(_ p: inout [String: Any], _ id: String) {
        var v = value(p); v["toolUseId"] = id; p["value"] = v
    }

    static func status(_ v: [String: Any]) -> String {
        if let s = v["status"] as? String { return s }
        return (v["success"] as? Bool ?? true) ? "success" : "failed"
    }

    static func isResultOnly(_ m: Msg) -> Bool {
        m.role == "user" && !m.parts.isEmpty && m.parts.allSatisfy { type($0) == "toolResult" }
    }

    static func isRealUser(_ m: Msg) -> Bool { m.role == "user" && !isResultOnly(m) }

    static func toolUses(_ m: Msg) -> [Int] {
        m.role == "assistant" ? m.parts.indices.filter { type(m.parts[$0]) == "toolUse" } : []
    }

    static func isPlaceholder(_ p: [String: Any]) -> Bool {
        let v = value(p)
        return v["repaired"] as? Bool == true
            || (status(v) == "cancelled" && (v["output"] as? String ?? "").hasPrefix("Tool execution was interrupted"))
    }

    static func realResults(_ m: Msg) -> Int {
        m.parts.filter { type($0) == "toolResult" && !isPlaceholder($0) }.count
    }

    static func hashPart(_ p: [String: Any]) -> HandoffContentHash.Part {
        let v = value(p)
        switch type(p) {
        case "text": return .text(p["value"] as? String ?? "")
        case "toolUse": return .toolUse(id: v["toolUseId"] as? String ?? "", name: v["name"] as? String ?? "", input: v["input"] as? String ?? "")
        case "toolResult": return .toolResult(id: v["toolUseId"] as? String ?? "", output: v["output"] as? String ?? "", status: status(v))
        case "mediaRef": return .mediaRef(relativePath: v["relativePath"] as? String ?? "", sha256: v["sha256"] as? String)
        default: return .other(type(p))
        }
    }

    static func messageHash(_ m: Msg) -> String {
        HandoffContentHash.messageHash(.init(id: m.id, role: m.role, createdAtMs: m.createdAtMs, parts: m.parts.map(hashPart)))
    }

    static func partHash(_ p: [String: Any]) -> String {
        HandoffHash.sha256Hex(HandoffContentHash.canonical(hashPart(p)).canonicalData)
    }

    static func placeTime(_ prev: Int64, _ next: Msg?) -> Int64 {
        let t = prev + 1
        if let next, next.createdAtMs < t { return prev }
        return t
    }

    /// Stable sort (Swift's `sort` is not).
    static func stableSorted<T>(_ xs: [T], by less: (T, T) -> Bool) -> [T] {
        xs.enumerated().sorted { a, b in less(a.element, b.element) || (!less(b.element, a.element) && a.offset < b.offset) }.map(\.element)
    }

    // MARK: Merge

    static func merge(local: [Msg], incoming: [Msg], nowMs: Int64, tombstones: Set<String> = [],
                      markersLocal: [[String: Any]] = [], markersIncoming: [[String: Any]] = [],
                      running: Bool = false) -> Result {
        var r = Result()
        if running { r.outcome = "skipped_running"; return r }
        for m in incoming where tombstones.contains(m.id) { r.repairs.append(["rule": "tombstone", "message_id": m.id]) }
        let inc = incoming.filter { !tombstones.contains($0.id) }

        var lmap: [String: Msg] = [:]; for m in local { lmap[m.id] = m }
        var rmap: [String: Msg] = [:]; for m in inc { rmap[m.id] = m }
        var chosen: [String: Msg] = [:]
        for m in local {
            guard let other = rmap[m.id] else { continue }
            let (c, side, rule) = pick(m, other)
            chosen[m.id] = c
            if let rule { r.repairs.append(["rule": rule, "message_id": m.id, "kept": side]) }
        }
        r.common = Set(lmap.keys).intersection(rmap.keys)
        for (id, m) in lmap where chosen[id] == nil { chosen[id] = m }
        for (id, m) in rmap where chosen[id] == nil { chosen[id] = m }

        let split = HandoffMergeRelation.split(local: local.map(\.id), incoming: inc.map(\.id))
        let prefix = split.prefix, tl = split.localTail, tr = split.incomingTail
        r.relation = split.relation
        r.forkPointMessageId = prefix.last
        var seq: [String]
        switch split.relation {
        case .sameMessages, .localNewer: seq = local.map(\.id)
        case .incomingNewer: seq = prefix + tr
        case .diverged:
            var firstOrder: [String] = []
            var bySide: [String: [String: [String]]] = [:]
            for (side, tail) in [("local", tl), ("incoming", tr)] {
                for u in units(tail.compactMap { chosen[$0] }) {
                    let first = u[0].id
                    if bySide[first] == nil { firstOrder.append(first); bySide[first] = [:] }
                    bySide[first]![side] = u.map(\.id)
                }
            }
            var merged: [[String]] = firstOrder.map { first in
                let a = bySide[first]?["local"] ?? [], b = bySide[first]?["incoming"] ?? []
                let (base, other) = a.count >= b.count ? (a, b) : (b, a)
                return base + other.filter { !base.contains($0) }
            }
            merged = stableSorted(merged) { x, y in
                let tx = chosen[x[0]]!.createdAtMs, ty = chosen[y[0]]!.createdAtMs
                return tx != ty ? tx < ty : x[0] < y[0]
            }
            var seen = Set(prefix)
            var unitList: [[String]] = []
            for u in merged {
                let kept = u.filter { !seen.contains($0) }
                seen.formUnion(kept)
                if !kept.isEmpty { unitList.append(kept) }
            }
            let blocks = (prefix.isEmpty ? [] : [prefix]) + unitList
            var prevMax: Int64?
            for blk in blocks {
                var times = blk.map { chosen[$0]!.createdAtMs }
                if let pm = prevMax, times.min()! < pm {
                    r.stable = false
                    let delta = pm + 1 - times.min()!
                    for x in blk {
                        let m = chosen[x]!.copy()
                        r.shifted.append(["message_id": x, "from": m.createdAtMs, "to": m.createdAtMs + delta])
                        m.createdAtMs += delta
                        m.updatedAtMs = nowMs
                        chosen[x] = m
                    }
                    times = times.map { $0 + delta }
                }
                prevMax = prevMax.map { max($0, times.max()!) } ?? times.max()!
            }
            seq = blocks.flatMap { $0 }
        }

        var msgs = seq.map { chosen[$0]!.copy() }
        let inPrefix = Set(prefix)

        // R7 markers
        var seenMarkers = Set<String>()
        for mk in markersLocal + markersIncoming {
            guard let id = mk["id"] as? String, seenMarkers.insert(id).inserted else { continue }
            let bounds = ["firstKeptMessageId", "lastCompactedMessageId", "boundaryMessageId"].compactMap { mk[$0] as? String }
            let allowed = split.relation == .diverged ? inPrefix : Set(seq)
            if bounds.allSatisfy(allowed.contains) { r.markers.append(id) }
            else { r.repairs.append(["rule": "R7", "marker_id": id]) }
        }

        // R5 duplicate tool ids
        var seenT = Set<String>()
        for idx in msgs.indices {
            let m = msgs[idx]
            for pi in toolUses(m) {
                var id = tid(m.parts[pi])
                if seenT.contains(id) {
                    var n = 2
                    while seenT.contains("\(id)~\(n)") { n += 1 }
                    let new = "\(id)~\(n)"
                    setToolId(&m.parts[pi], new)
                    if idx + 1 < msgs.count, isResultOnly(msgs[idx + 1]) {
                        let next = msgs[idx + 1]
                        if let qi = next.parts.firstIndex(where: { tid($0) == id }) { setToolId(&next.parts[qi], new) }
                    }
                    r.repairs.append(["rule": "R5", "message_id": m.id, "tool_use_id": id, "renamed": new])
                    id = new
                }
                seenT.insert(id)
            }
        }

        // R3 one call, several results
        var occOrder: [String] = []
        var occ: [String: [(Msg, Int)]] = [:]
        for m in msgs where isResultOnly(m) {
            for pi in m.parts.indices {
                let id = tid(m.parts[pi])
                if occ[id] == nil { occOrder.append(id); occ[id] = [] }
                occ[id]!.append((m, pi))
            }
        }
        var drop: [ObjectIdentifier: Set<Int>] = [:]
        for id in occOrder {
            let list = occ[id]!
            guard list.count >= 2 else { continue }
            func rank(_ e: (Msg, Int)) -> (Int, Int64, String) {
                let p = e.0.parts[e.1]
                let st = isPlaceholder(p) ? 0 : (["success": 3, "failed": 2, "cancelled": 1][status(value(p))] ?? 0)
                return (st, e.0.updated, partHash(p))
            }
            var best = list[0]
            for e in list.dropFirst() where rank(e) > rank(best) { best = e }
            var dropped = Set<String>()
            for e in list where !(e.0 === best.0 && e.1 == best.1) {
                drop[ObjectIdentifier(e.0), default: []].insert(e.1)
                dropped.insert(e.0.id)
            }
            r.repairs.append(["rule": "R3", "tool_use_id": id, "kept_message_id": best.0.id, "dropped_message_ids": dropped.sorted()])
        }
        for m in msgs {
            if let set = drop[ObjectIdentifier(m)] { m.parts = m.parts.enumerated().filter { !set.contains($0.offset) }.map(\.element) }
        }
        for m in msgs where m.parts.isEmpty { r.repairs.append(["rule": "empty_removed", "message_id": m.id]) }
        msgs.removeAll { $0.parts.isEmpty }

        // R2 results not answering the message right before them
        for _ in 0...msgs.count {
            var changed = false
            var callAt: [String: Int] = [:]
            for (idx, m) in msgs.enumerated() { for pi in toolUses(m) { callAt[tid(m.parts[pi])] = idx } }
            for idx in msgs.indices where isResultOnly(msgs[idx]) {
                let m = msgs[idx]
                let prevIds = Set(idx > 0 ? toolUses(msgs[idx - 1]).map { tid(msgs[idx - 1].parts[$0]) } : [])
                let orphans = m.parts.indices.filter { !prevIds.contains(tid(m.parts[$0])) }
                if orphans.isEmpty { continue }
                let targets = Set(orphans.map { callAt[tid(m.parts[$0])] })
                if orphans.count == m.parts.count, targets.count == 1, let t = targets.first, var x = t {
                    if x + 1 >= msgs.count || !isResultOnly(msgs[x + 1]) {
                        msgs.remove(at: idx)
                        if x >= idx { x -= 1 }
                        let next = x + 1 < msgs.count ? msgs[x + 1] : nil
                        m.createdAtMs = placeTime(msgs[x].createdAtMs, next)
                        m.updatedAtMs = nowMs
                        msgs.insert(m, at: x + 1)
                        r.repairs.append(["rule": "R2", "message_id": m.id, "moved": "message", "after": msgs[x].id])
                        changed = true
                        break
                    }
                }
                let orphanParts = orphans.map { m.parts[$0] }
                m.parts = m.parts.enumerated().filter { !orphans.contains($0.offset) }.map(\.element)
                for p in orphanParts {
                    let id = tid(p)
                    guard let x = callAt[id] else {
                        r.repairs.append(["rule": "R2", "message_id": m.id, "tool_use_id": id, "moved": "dropped"])
                        continue
                    }
                    let into: String
                    if x + 1 < msgs.count, isResultOnly(msgs[x + 1]) {
                        msgs[x + 1].parts.append(p)
                        into = msgs[x + 1].id
                    } else {
                        let next = x + 1 < msgs.count ? msgs[x + 1] : nil
                        let nm = Msg(id: msgs[x].id + "~r", role: "user", createdAtMs: placeTime(msgs[x].createdAtMs, next),
                                     updatedAtMs: nowMs, parts: [p], source: msgs[x].source, origin: "repair")
                        msgs.insert(nm, at: x + 1)
                        into = nm.id
                    }
                    r.repairs.append(["rule": "R2", "message_id": m.id, "tool_use_id": id, "moved": "part", "into": into])
                }
                if m.parts.isEmpty {
                    msgs.removeAll { $0 === m }
                    r.repairs.append(["rule": "empty_removed", "message_id": m.id])
                }
                changed = true
                break
            }
            if !changed { break }
        }

        // R1 calls without a result
        var idx = 0
        while idx < msgs.count {
            let m = msgs[idx]
            let uses = toolUses(m)
            if !uses.isEmpty {
                var next: Msg? = idx + 1 < msgs.count && isResultOnly(msgs[idx + 1]) ? msgs[idx + 1] : nil
                let have = Set(next?.parts.map(tid) ?? [])
                for pi in uses {
                    let id = tid(m.parts[pi])
                    if have.contains(id) { continue }
                    let part: [String: Any] = ["type": "toolResult",
                                               "value": ["toolUseId": id, "output": placeholderText, "status": "cancelled", "repaired": true]]
                    if next == nil {
                        let after = idx + 1 < msgs.count ? msgs[idx + 1] : nil
                        let nm = Msg(id: m.id + "~r", role: "user", createdAtMs: placeTime(m.createdAtMs, after),
                                     updatedAtMs: nowMs, parts: [], source: m.source, origin: "repair")
                        msgs.insert(nm, at: idx + 1)
                        next = nm
                    }
                    next!.parts.append(part)
                    r.repairs.append(["rule": "R1", "message_id": m.id, "tool_use_id": id, "into": next!.id])
                }
            }
            idx += 1
        }

        // R4 results in call order
        for i in 0..<max(0, msgs.count - 1) {
            let m = msgs[i], next = msgs[i + 1]
            let uses = toolUses(m)
            guard !uses.isEmpty, isResultOnly(next) else { continue }
            let order = uses.map { tid(m.parts[$0]) }
            let want = stableSorted(next.parts) { (order.firstIndex(of: tid($0)) ?? 0) < (order.firstIndex(of: tid($1)) ?? 0) }
            if want.map(tid) != next.parts.map(tid) {
                next.parts = want
                r.repairs.append(["rule": "R4", "message_id": next.id])
            }
        }

        // W1
        for (a, b) in zip(msgs, msgs.dropFirst()) {
            if (isRealUser(a) && isRealUser(b)) || (a.role == "assistant" && b.role == "assistant") {
                r.warnings.append(["warning": "W1", "message_ids": [a.id, b.id]])
            }
        }
        for (n, m) in msgs.enumerated() { m.sortOrder = n }
        r.messages = msgs
        r.violations = validate(msgs, kept: Set(r.markers), all: markersLocal + markersIncoming)
        return r
    }

    static func pick(_ l: Msg, _ r: Msg) -> (Msg, String, String?) {
        let hl = messageHash(l), hr = messageHash(r)
        if hl == hr { return (l, "local", nil) }
        if realResults(l) != realResults(r) {
            return realResults(l) > realResults(r) ? (l, "local", "R3") : (r, "incoming", "R3")
        }
        if l.updated != r.updated { return l.updated > r.updated ? (l, "local", "R6") : (r, "incoming", "R6") }
        return hl > hr ? (l, "local", "R6") : (r, "incoming", "R6")
    }

    static func units(_ msgs: [Msg]) -> [[Msg]] {
        var out: [[Msg]] = [], cur: [Msg] = []
        for m in msgs {
            if isRealUser(m) && !cur.isEmpty { out.append(cur); cur = [] }
            cur.append(m)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static func validate(_ msgs: [Msg], kept: Set<String>, all markers: [[String: Any]]) -> [String] {
        var v = Set<String>()
        let ids = msgs.map(\.id)
        if Set(ids).count != ids.count { v.insert("I1") }
        if zip(msgs, msgs.dropFirst()).contains(where: { $1.createdAtMs < $0.createdAtMs })
            || msgs.map(\.sortOrder) != Array(0..<msgs.count).map(Optional.some) { v.insert("I2") }
        var tids: [String] = []
        for (i, m) in msgs.enumerated() {
            if isResultOnly(m) {
                let prev = i > 0 ? msgs[i - 1] : nil
                if prev == nil || toolUses(prev!).isEmpty { v.insert("I5") }
                let prevIds = prev.map { p in toolUses(p).map { tid(p.parts[$0]) } } ?? []
                let resIds = m.parts.map(tid)
                if resIds.contains(where: { r in prevIds.filter { $0 == r }.count != 1 }) || Set(resIds).count != resIds.count { v.insert("I3") }
                if resIds != prevIds.filter(resIds.contains) { v.insert("I7") }
            }
            let uses = toolUses(m)
            if !uses.isEmpty {
                let next = i + 1 < msgs.count && isResultOnly(msgs[i + 1]) ? msgs[i + 1] : nil
                let res = next?.parts.map(tid) ?? []
                for pi in uses {
                    let id = tid(m.parts[pi])
                    tids.append(id)
                    if res.filter({ $0 == id }).count != 1 { v.insert("I4") }
                }
            }
        }
        if Set(tids).count != tids.count { v.insert("I6") }
        let present = Set(ids)
        for mk in markers where kept.contains(mk["id"] as? String ?? "") {
            for f in ["firstKeptMessageId", "lastCompactedMessageId", "boundaryMessageId"] {
                if let b = mk[f] as? String, !present.contains(b) { v.insert("I8") }
            }
        }
        return v.sorted()
    }

    /// The receive page's default before content is loaded: from the index
    /// only (no roles), each diverged tail one block - never "stable" when the
    /// turn-level check would say otherwise.
    static func isStable(local: [HandoffItem.MessageIndex], incoming: [HandoffItem.MessageIndex]) -> Bool {
        let split = HandoffMergeRelation.split(local: local.map(\.id), incoming: incoming.map(\.id))
        let time = Dictionary((local + incoming).map { ($0.id, $0.createdAtMs) }, uniquingKeysWith: { a, _ in a })
        let tails = [split.localTail, split.incomingTail].filter { !$0.isEmpty }
            .sorted { (time[$0[0]] ?? 0, $0[0]) < (time[$1[0]] ?? 0, $1[0]) }
        var latest = split.prefix.compactMap { time[$0] }.max()
        for tail in tails {
            let ts = tail.compactMap { time[$0] }
            if let latest, let first = ts.min(), first < latest { return false }
            latest = max(latest ?? Int64.min, ts.max() ?? Int64.min)
        }
        return true
    }
}
