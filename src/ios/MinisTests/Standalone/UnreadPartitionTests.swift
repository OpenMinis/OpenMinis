#!/usr/bin/env swift
// [FEAT-261024-04] [FEAT-261024-06]
//
// The home list's Unread section MIRRORS unread chats: each keeps its own row
// in its place (with its red dot) and also gets a mirror row at the top, id
// "unread:<sessionId>". Reading it from either row clears the one unread
// state; [FEAT-261025-01] the mirror row stays, read, until a return to the
// foreground past 15 minutes or a run (UnreadRetention). Which chats are mirrored, in what order,
// with what labels and counts is one pure function, UnreadPartition.partition;
// what changes between two layouts is UnreadListDiff.diff. Both blocks are
// compiled from the shipping source and run against:
//   - src/shared/session-list/unread-partition-cases.json, the cases shared
//     with Android and Windows (design PAR-261023-01, section 3.3);
//   - the diff cases of section 10.4 for mirror rows.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'UnreadPartition*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repoRoot = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
let source = (try? String(contentsOf: iosRoot.appendingPathComponent("Shared/UnreadPartition.swift"),
                          encoding: .utf8)) ?? ""
let casesPath = repoRoot.appendingPathComponent("src/shared/session-list/unread-partition-cases.json").path

func block(_ name: String) -> String? {
    guard let b = source.range(of: "// BEGIN \(name)\n"),
          let e = source.range(of: "// END \(name)", range: b.upperBound..<source.endIndex) else { return nil }
    return String(source[b.upperBound..<e.lowerBound])
}
guard let partition = block("UnreadPartition"), let retention = block("UnreadRetention"),
      let diff = block("UnreadListDiff") else {
    print("❌ BEGIN/END UnreadPartition, UnreadRetention or UnreadListDiff block not found")
    exit(1)
}
guard FileManager.default.fileExists(atPath: casesPath) else {
    print("❌ shared cases not found at \(casesPath)")
    exit(1)
}

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail())")
    if !cond { failures += 1 }
}

// MARK: shared partition cases
let path = CommandLine.arguments[1]
let root = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as! [String: Any]
let cases = root["cases"] as! [[String: Any]]
print("▶️  shared partition cases (\(cases.count))")
func inputs(_ c: [String: Any]) -> ([UnreadPartition.Folder], [String: String], [UnreadPartition.Session]) {
    let folders = (c["folders"] as! [[String: Any]]).map {
        UnreadPartition.Folder(id: $0["id"] as! String, name: $0["name"] as! String)
    }
    let names = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.name) })
    let sessions = (c["sessions"] as! [[String: Any]]).map {
        UnreadPartition.Session(id: $0["id"] as! String,
                                updatedAt: ($0["updatedAt"] as? Double) ?? 0,
                                isPinned: ($0["pinned"] as? Bool) ?? false,
                                folderId: $0["folderId"] as? String,
                                isChild: $0["parentId"] != nil)
    }
    return (folders, names, sessions)
}
func parseSection(_ any: Any?, names: [String: String]) -> (UnreadPartition.Section?, Bool) {
    guard let s = any as? [String: Any] else { return (nil, true) }
    var rowIdsOK = true
    let rows = (s["rows"] as! [[String: Any]]).map { r -> UnreadPartition.Row in
        let src = r["source"] as! String
        let source: UnreadPartition.Source
        if src == "pinned" { source = .pinned }
        else if src.hasPrefix("folder:") {
            let fid = String(src.dropFirst("folder:".count))
            source = .folder(id: fid, name: names[fid] ?? "?")
        } else { source = .none }
        let row = UnreadPartition.Row(id: r["id"] as! String, source: source, isRead: (r["read"] as? Bool) ?? false)
        if row.rowId != r["rowId"] as! String { rowIdsOK = false }
        return row
    }
    return (UnreadPartition.Section(
        rows: rows, hiddenCount: s["hiddenCount"] as! Int,
        totalUnread: s["totalUnread"] as! Int, readCount: s["readCount"] as! Int,
        collapsed: s["collapsed"] as! Bool), rowIdsOK)
}
func run(_ c: [String: Any], sessions: [UnreadPartition.Session], folders: [UnreadPartition.Folder],
         unread: [String: Double], readAt: [String: Double], aboveFold: Int? = nil) -> UnreadPartition.Output {
    UnreadPartition.partition(
        sessions: sessions, folders: folders, unread: unread, readAt: readAt,
        searchActive: (c["search"] as? Bool) ?? false,
        enabled: (c["enabled"] as? Bool) ?? true,
        maxVisible: (c["maxVisible"] as? Int) ?? 5,
        collapsed: (c["collapsed"] as? Bool) ?? false,
        showAll: (c["showAll"] as? Bool) ?? false,
        aboveFoldCount: aboveFold)
}
for c in cases {
    let (folders, names, sessions) = inputs(c)
    let out = run(c, sessions: sessions, folders: folders, unread: c["unread"] as! [String: Double],
                  readAt: (c["readAt"] as? [String: Double]) ?? [:])
    let expect = c["expect"] as! [String: Any]
    let (expectedSection, rowIdsOK) = parseSection(expect["section"], names: names)
    let expected = UnreadPartition.Output(section: expectedSection,
                                          mirroredIds: Set(expect["mirrored"] as! [String]))
    check("#\(c["id"]!) \(c["name"]!)", out == expected && rowIdsOK,
          "\n      got      \(out)\n      expected \(expected) rowIds=\(rowIdsOK)")
}

// MARK: lifecycle cases (UnreadRetention.reduce, then the partition)
let life = root["lifecycle"] as! [[String: Any]]
print("\n▶️  shared lifecycle cases (\(life.count))")
typealias RE = UnreadRetention.Event
for c in life {
    let (folders, names, sessions) = inputs(c)
    var st = UnreadRetention.State()
    for e in c["events"] as! [[String: Any]] {
        let id = e["id"] as? String ?? "", at = (e["at"] as? Double) ?? 0, ret = (e["retention"] as? Double) ?? 0
        let ev: RE
        switch e["type"] as! String {
        case "unread": ev = .unread(id, at: at)
        case "read": ev = .read(id, at: at)
        case "markAllRead": ev = .markAllRead(at: at)
        case "undo": ev = .undo
        case "expire": ev = .expire(at: at, retention: ret)
        case "foreground": ev = .foreground(at: at, retention: ret)
        case "coldStart": ev = .coldStart(at: at, retention: ret)
        default: fatalError("unknown event \(e)")
        }
        st = UnreadRetention.reduce(st, ev)
    }
    let expect = c["expect"] as! [String: Any]
    let out = run(c, sessions: sessions, folders: folders, unread: st.unread, readAt: st.readAt)
    let (section, rowIdsOK) = parseSection(expect["section"], names: names)
    let ok = st.unread == expect["unread"] as! [String: Double] && st.readAt == expect["readAt"] as! [String: Double]
        && out.section == section && rowIdsOK
    check("#\(c["id"]!) \(c["name"]!)", ok,
          "\n      got      unread=\(st.unread) readAt=\(st.readAt) \(String(describing: out.section))\n      expected \(expect)")
}

// MARK: [FEAT-261028-02] above-the-fold rule
let af = root["aboveFold"] as! [String: Any]
check("threshold matches the shared cases (> \(af["enableAbove"]!))",
      UnreadPartition.enableAbove == af["enableAbove"] as! Int)
let afCases = af["cases"] as! [[String: Any]]
print("\n▶️  above-fold cases (\(afCases.count))")
for c in afCases {
    let (folders, names, sessions) = inputs(c)
    let count = UnreadPartition.aboveFoldCount(sessions: sessions, folders: folders)
    let out = run(c, sessions: sessions, folders: folders, unread: c["unread"] as! [String: Double],
                  readAt: (c["readAt"] as? [String: Double]) ?? [:], aboveFold: count)
    let expect = c["expect"] as! [String: Any]
    let (expectedSection, rowIdsOK) = parseSection(expect["section"], names: names)
    let expected = UnreadPartition.Output(section: expectedSection,
                                          mirroredIds: Set(expect["mirrored"] as! [String]))
    check("#\(c["id"]!) \(c["name"]!)", count == expect["aboveFold"] as! Int && out == expected && rowIdsOK,
          "\n      got      count=\(count) \(out)\n      expected \(expect)")
}
let crossing = af["crossing"] as! [[String: Any]]
print("\n▶️  above-fold crossing (\(crossing.count))")
for c in crossing {
    let (folders, _, sessions) = inputs(c)
    var got: [Bool] = [], want: [Bool] = []
    for step in c["steps"] as! [[String: Any]] {
        let out = run(c, sessions: sessions, folders: folders, unread: c["unread"] as! [String: Double],
                      readAt: [:], aboveFold: step["aboveFoldCount"] as? Int)
        got.append(out.section != nil)
        want.append(step["section"] as! Bool)
    }
    check("#\(c["id"]!) \(c["name"]!)", got == want, "got \(got) expected \(want)")
}
check("no count (macOS): the rule does not apply", UnreadPartition.aboveFoldAllows(nil))
check("4 is not enough, 5 is", !UnreadPartition.aboveFoldAllows(4) && UnreadPartition.aboveFoldAllows(5))

// MARK: retention helpers
print("\n▶️  retention helpers")
check("30 minutes by default", UnreadRetention.defaultSeconds == 1800)
check("sweep keeps under the retention, drops at it",
      UnreadRetention.sweep(readAt: ["A": 100, "B": 200], now: 1000, retention: 900) == ["B": 200])
check("[FIX-261030-18] sweep never drops a chat that is unread again",
      UnreadRetention.sweep(readAt: ["A": 100], unread: ["A"], now: 5000, retention: 900) == ["A": 100])
check("[FIX-261030-18] expired: due read rows only, not one unread again",
      UnreadRetention.expired(readAt: ["A": 100, "B": 200, "C": 50], unread: ["C"], now: 1000, retention: 900) == ["A"])
check("[FIX-261030-18] next expiry: the earliest read row's readAt + retention",
      UnreadRetention.nextExpiry(readAt: ["A": 300, "B": 200], unread: [], retention: 900) == 1100)
check("[FIX-261030-18] next expiry skips a chat unread again",
      UnreadRetention.nextExpiry(readAt: ["A": 300, "B": 200], unread: ["B"], retention: 900) == 1200)
check("[FIX-261030-18] nothing read: nothing to wait for",
      UnreadRetention.nextExpiry(readAt: [:], unread: ["A"], retention: 900) == nil)

// MARK: row ids
print("\n▶️  mirror row ids")
check("rowId adds the prefix", UnreadPartition.rowId(for: "S1") == "unread:S1")
check("sessionId(ofRow:) takes it off", UnreadPartition.sessionId(ofRow: "unread:S1") == "S1")
check("any other row id is a session id as it is", UnreadPartition.sessionId(ofRow: "S1") == "S1")
check("a mirror id never equals its chat's id", UnreadPartition.rowId(for: "S1") != "S1")

// MARK: diff (design section 10.4, mirror rows)
typealias D = UnreadListDiff
func sec(_ id: String, _ rows: [D.Row], header: Bool = true, unread: Int = 0, hidden: Int = 0) -> D.Section {
    D.Section(id: id, headerVisible: header, rows: rows, unreadCount: unread, hiddenCount: hidden)
}
func r(_ id: String, unread: Bool = false) -> D.Row { D.Row(id: id, isUnread: unread) }
func m(_ id: String) -> D.Row { D.Row(id: UnreadPartition.rowId(for: id), isUnread: true) }
let empty = sec("unread", [], header: false)
func noMoves(_ ops: [D.Op]) -> Bool { !ops.contains { if case .move = $0 { return true }; return false } }
print("\n▶️  diff cases")
do {
    let s0 = [empty, sec("d:Today", [r("X"), r("Y"), r("A")])]
    check("M1 no change, no ops", try D.diff(before: s0, after: s0) == [])

    // A turns unread: its own row stays in Today (dot only), the mirror row
    // is inserted at the top.
    let s1 = [sec("unread", [m("A")], unread: 1), sec("d:Today", [r("X"), r("Y"), r("A", unread: true)])]
    let d2 = try D.diff(before: s0, after: s1)
    check("M2 first unread: header, mirror insert, own row update - nothing moves",
          d2 == [.headerInsert("unread"), .insert(id: "unread:A", to: "unread", index: 0),
                 .update(id: "A"), .sectionUpdate("unread")], "\(d2)")
    check("M2 the mirror row is the arrival", D.arrivals(d2, before: s0, after: s1) == ["unread:A"])

    // Read from either row: one state, so the same batch either way.
    let d3 = try D.diff(before: s1, after: s0)
    check("M3 read: mirror delete + header goes + own row update, no move",
          d3 == [.headerDelete("unread"), .delete(id: "unread:A", from: "unread"), .update(id: "A"),
                 .sectionUpdate("unread")], "\(d3)")
    check("M3 nothing flashed", D.arrivals(d3, before: s1, after: s0).isEmpty)

    // Folded: the header stays, no mirror rows come or go.
    let folded0 = [sec("unread", [], unread: 1), sec("d:Today", [r("X", unread: true), r("A")])]
    let folded1 = [sec("unread", [], unread: 2), sec("d:Today", [r("X", unread: true), r("A", unread: true)])]
    let d4 = try D.diff(before: folded0, after: folded1)
    check("M4 folded: new unread is an update and the count, no insert",
          d4 == [.update(id: "A"), .sectionUpdate("unread")], "\(d4)")

    // Over the quota: the new one comes in on top, the fifth goes behind Show N More.
    let five = [sec("unread", ["E", "D", "C", "B", "A"].map(m), unread: 5),
                sec("d:Today", ["A", "B", "C", "D", "E", "F"].map { r($0, unread: $0 != "F") })]
    let six = [sec("unread", ["F", "E", "D", "C", "B"].map(m), unread: 6, hidden: 1),
               sec("d:Today", ["A", "B", "C", "D", "E", "F"].map { r($0, unread: true) })]
    let d5 = try D.diff(before: five, after: six)
    check("M5 truncated: insert on top, delete at the foot, own rows untouched but F's dot",
          d5.contains(.insert(id: "unread:F", to: "unread", index: 0)) && d5.contains(.delete(id: "unread:A", from: "unread"))
          && d5.contains(.update(id: "F")) && noMoves(d5), "\(d5)")
    check("M5 only F flashes", D.arrivals(d5, before: five, after: six) == ["unread:F"])
    // ... and reading F brings A back from behind Show N More: an insert, not an arrival.
    let backA = [sec("unread", ["E", "D", "C", "B", "A"].map(m), unread: 5),
                 sec("d:Today", ["A", "B", "C", "D", "E", "F"].map { r($0, unread: $0 != "F") })]
    let d6 = try D.diff(before: six, after: backA)
    check("M6 a row out from behind Show N More is not flashed",
          d6.contains(.insert(id: "unread:A", to: "unread", index: 4)) && D.arrivals(d6, before: six, after: backA).isEmpty, "\(d6)")

    // Mark All as Read and Undo.
    let three = [sec("unread", ["C", "B", "A"].map(m), unread: 3),
                 sec("d:Today", ["A", "B", "C"].map { r($0, unread: true) })]
    let none = [empty, sec("d:Today", ["A", "B", "C"].map { r($0) })]
    let d7 = try D.diff(before: three, after: none)
    check("M7 Mark All as Read: three deletes, three updates, header goes, no move",
          d7.filter { if case .delete = $0 { return true }; return false }.count == 3
          && d7.filter { if case .update = $0 { return true }; return false }.count == 3
          && d7.first == .headerDelete("unread") && noMoves(d7), "\(d7)")
    let d8 = try D.diff(before: none, after: three)
    check("M8 Undo: the three mirror rows back, in their old order",
          d8.contains(.insert(id: "unread:C", to: "unread", index: 0)) && d8.contains(.insert(id: "unread:A", to: "unread", index: 2))
          && noMoves(d8), "\(d8)")
    check("M8 Undo flashes them (they were read a moment ago)", D.arrivals(d8, before: none, after: three).count == 3)

    // [FEAT-261025-01] Read rows kept in the section.
    func k(_ id: String) -> D.Row { D.Row(id: UnreadPartition.rowId(for: id), isUnread: false) }
    let kept0 = [sec("unread", [m("C"), m("B"), m("A")], unread: 3),
                 sec("d:Today", ["A", "B", "C"].map { r($0, unread: true) })]
    let kept1 = [sec("unread", [m("B"), m("A"), k("C")], unread: 2),
                 sec("d:Today", ["A", "B", "C"].map { r($0, unread: $0 != "C") })]
    let d12 = try D.diff(before: kept0, after: kept1)
    check("M12 read: the row stays, goes below the unread ones (one move) and dims (update); nothing deleted",
          d12.contains(.move(id: "unread:C", from: "unread", to: "unread", index: 2))
          && d12.contains(.update(id: "unread:C")) && d12.contains(.update(id: "C"))
          && !d12.contains { if case .delete = $0 { return true }; return false }, "\(d12)")
    check("M12 nothing flashed", D.arrivals(d12, before: kept0, after: kept1).isEmpty)
    let d13 = try D.diff(before: kept1, after: kept0)
    check("M13 unread again: back up, flashed", d13.contains(.update(id: "unread:C"))
          && D.arrivals(d13, before: kept1, after: kept0) == ["unread:C"], "\(d13)")
    let onlyKept = [sec("unread", [k("A")]), sec("d:Today", [r("A")])]
    let d14 = try D.diff(before: onlyKept, after: [empty, sec("d:Today", [r("A")])])
    check("M14 a return past 15 minutes: the read row and the header go, its own row is untouched",
          d14 == [.headerDelete("unread"), .delete(id: "unread:A", from: "unread")], "\(d14)")
    let inPlace0 = [sec("unread", [k("A")]), sec("d:Today", [r("A")])]
    let inPlace1 = [sec("unread", [m("A")], unread: 1), sec("d:Today", [r("A", unread: true)])]
    let d15 = try D.diff(before: inPlace0, after: inPlace1)
    check("M15 the only row unread again: in place, an update, flashed",
          noMoves(d15) && d15.contains(.update(id: "unread:A"))
          && D.arrivals(d15, before: inPlace0, after: inPlace1) == ["unread:A"], "\(d15)")

    // [FEAT-261028-02] Crossing the above-the-fold threshold: the section
    // (always the first, never inserted or moved) gains or loses its header
    // and rows; the chats' own rows keep their dots, no update for them.
    let gated = [empty, sec("d:Today", [r("A", unread: true), r("B", unread: true)])]
    let open2 = [sec("unread", [m("B"), m("A")], unread: 2), sec("d:Today", [r("A", unread: true), r("B", unread: true)])]
    let d16 = try D.diff(before: gated, after: open2)
    check("M16 threshold crossed up: header + row inserts in the section, nothing else",
          d16 == [.headerInsert("unread"), .insert(id: "unread:B", to: "unread", index: 0),
                  .insert(id: "unread:A", to: "unread", index: 1), .sectionUpdate("unread")], "\(d16)")
    let d17 = try D.diff(before: open2, after: gated)
    check("M17 threshold crossed down: header + row deletes, the own rows untouched",
          d17 == [.headerDelete("unread"), .delete(id: "unread:A", from: "unread"),
                  .delete(id: "unread:B", from: "unread"), .sectionUpdate("unread")], "\(d17)")

    // [FIX-261023-02] rule 3 over every case: one structural op per id.
    for (name, ops) in [("M2", d2), ("M3", d3), ("M4", d4), ("M5", d5), ("M6", d6), ("M7", d7), ("M8", d8),
                        ("M12", d12), ("M13", d13), ("M14", d14), ("M15", d15), ("M16", d16), ("M17", d17)] {
        check("\(name) one structural op per id", D.oneStructuralOpPerId(ops), "\(ops)")
    }
    check("the rule catches two ops on one id",
          !D.oneStructuralOpPerId([.delete(id: "x", from: "a"), .insert(id: "x", to: "b", index: 0)]))

    check("M9 search: reset only", try D.diff(before: s0, after: s1, reset: true) == [.reset])

    var thrown = false
    do { _ = try D.diff(before: [sec("unread", [r("A")]), sec("d:Today", [r("A")])], after: s0) }
    catch { thrown = true }
    check("M10 a duplicate id is refused, no ops", thrown)
    check("M10 a chat and its mirror row are not duplicates", (try? D.diff(before: s1, after: s1)) == [])

    let d11 = try D.diff(before: s1, after: [empty, sec("d:Today", [r("X"), r("Y")])])
    check("M11 the unread chat is deleted: both its rows go",
          d11.contains(.delete(id: "unread:A", from: "unread")) && d11.contains(.delete(id: "A", from: "d:Today"))
          && d11.contains(.headerDelete("unread")), "\(d11)")
} catch {
    check("diff threw \(error)", false)
}
"""#

// [FEAT-261107-09] spec v2: the Recent section (root["recent"]). Compiled only
// once the shipping source has the Recent code; until then every Recent case
// counts as a failure, so the driver itself always builds.
let hasRecent = source.contains("// BEGIN RecentRetention") && partition.contains("static func partitionRecent(")
let recentHarness = hasRecent ? #"""

// MARK: [FEAT-261107-09] Recent section (spec v2)
let recent = root["recent"] as! [String: Any]
check("Recent window matches the shared cases",
      RecentRetention.windowSeconds == recent["windowSeconds"] as! Double)
check("shared spec ships the Recent mode", (root["mode"] as? String) == "recent")
func recentSection(_ any: Any?, names: [String: String]) -> (UnreadPartition.Section?, Bool) {
    guard let s = any as? [String: Any] else { return (nil, true) }
    var (section, ok) = parseSection(s, names: names)
    let rows = s["rows"] as! [[String: Any]]
    for (i, r) in rows.enumerated() { section?.rows[i].isRunning = (r["running"] as? Bool) ?? false }
    if section?.rows.count != rows.count { ok = false }
    return (section, ok)
}
func runRecent(_ c: [String: Any], sessions: [UnreadPartition.Session], folders: [UnreadPartition.Folder],
               unread: [String: Double], activeAt: [String: Double], running: Set<String>) -> UnreadPartition.Output {
    UnreadPartition.partitionRecent(
        sessions: sessions, folders: folders, unread: unread, activeAt: activeAt, running: running,
        searchActive: (c["search"] as? Bool) ?? false,
        enabled: (c["enabled"] as? Bool) ?? true,
        maxVisible: (c["maxVisible"] as? Int) ?? 5,
        collapsed: (c["collapsed"] as? Bool) ?? false,
        showAll: (c["showAll"] as? Bool) ?? false,
        aboveFoldCount: c["aboveFoldCount"] as? Int)
}
let rCases = recent["cases"] as! [[String: Any]]
print("\n▶️  Recent partition cases (\(rCases.count))")
for c in rCases {
    let (folders, names, sessions) = inputs(c)
    let out = runRecent(c, sessions: sessions, folders: folders, unread: c["unread"] as! [String: Double],
                        activeAt: (c["activeAt"] as? [String: Double]) ?? [:],
                        running: Set((c["running"] as? [String]) ?? []))
    let expect = c["expect"] as! [String: Any]
    let (expectedSection, rowIdsOK) = recentSection(expect["section"], names: names)
    let expected = UnreadPartition.Output(section: expectedSection,
                                          mirroredIds: Set(expect["mirrored"] as! [String]))
    check("#\(c["id"]!) \(c["name"]!)", out == expected && rowIdsOK,
          "\n      got      \(out)\n      expected \(expected) rowIds=\(rowIdsOK)")
}
let rLife = recent["lifecycle"] as! [[String: Any]]
print("\n▶️  Recent lifecycle cases (\(rLife.count))")
typealias RR = RecentRetention.Event
for c in rLife {
    let (folders, names, sessions) = inputs(c)
    var st = RecentRetention.State()
    for e in c["events"] as! [[String: Any]] {
        let id = e["id"] as? String ?? "", at = (e["at"] as? Double) ?? 0
        let ret = (e["retention"] as? Double) ?? RecentRetention.windowSeconds
        let ev: RR
        switch e["type"] as! String {
        case "unread": ev = .unread(id, at: at)
        case "read": ev = .read(id, at: at)
        case "markAllRead": ev = .markAllRead(at: at)
        case "undo": ev = .undo
        case "active": ev = .active(id, at: at)
        case "runStart": ev = .runStart(id, at: at)
        case "runEnd": ev = .runEnd(id, at: at)
        case "remoteUpdate": ev = .remoteUpdate(id, at: at)
        case "expire": ev = .expire(at: at, retention: ret)
        case "foreground": ev = .foreground(at: at, retention: ret)
        case "coldStart": ev = .coldStart(at: at, retention: ret)
        default: fatalError("unknown event \(e)")
        }
        st = RecentRetention.reduce(st, ev)
    }
    let expect = c["expect"] as! [String: Any]
    let out = runRecent(c, sessions: sessions, folders: folders, unread: st.unread, activeAt: st.activeAt,
                        running: st.running)
    let (section, rowIdsOK) = recentSection(expect["section"], names: names)
    let ok = st.unread == expect["unread"] as! [String: Double]
        && st.activeAt == expect["activeAt"] as! [String: Double]
        && st.running == Set(expect["running"] as! [String])
        && out.section == section && rowIdsOK
    check("#\(c["id"]!) \(c["name"]!)", ok,
          "\n      got      unread=\(st.unread) activeAt=\(st.activeAt) running=\(st.running) \(String(describing: out.section))\n      expected \(expect)")
}
print("\n▶️  Recent retention helpers")
check("one hour by default", RecentRetention.windowSeconds == 3600)
check("next expiry: the earliest idle member's activeAt + window, skipping unread and running",
      RecentRetention.nextExpiry(activeAt: ["A": 100, "B": 200, "C": 300], unread: ["A"], running: ["B"],
                                 retention: 3600) == 3900)
check("next expiry: only unread or running members, nothing to wait for",
      RecentRetention.nextExpiry(activeAt: ["A": 100], unread: [], running: ["A"], retention: 3600) == nil)
check("activity only moves forward", RecentRetention.reduce(
    RecentRetention.State(activeAt: ["A": 500]), .active("A", at: 400)).activeAt == ["A": 500])
"""# : #"""

// MARK: [FEAT-261107-09] Recent section (spec v2) - not in the shipping source yet
let recent = root["recent"] as! [String: Any]
let pending = (recent["cases"] as! [[String: Any]]) + (recent["lifecycle"] as! [[String: Any]])
print("\n▶️  Recent cases (\(pending.count)): RecentRetention / partitionRecent not found in UnreadPartition.swift")
for c in pending { check("#\(c["id"]!) \(c["name"]!)", false, "(not implemented)") }
"""#
let tail = "\nexit(failures == 0 ? 0 : 1)\n"
let recentBlock = hasRecent ? (block("RecentRetention") ?? "") : ""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("unread-partition-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (partition + "\n" + retention + "\n" + recentBlock + "\n" + diff + "\n" + harness + recentHarness + tail).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path, casesPath]
try! proc.run(); proc.waitUntilExit()
print(proc.terminationStatus == 0 ? "\nALL PASSED" : "\nFAILED")
exit(proc.terminationStatus == 0 ? 0 : 1)
