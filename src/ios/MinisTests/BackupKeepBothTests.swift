import XCTest
@testable import Minis

/// [FIX-261105-10] (INV-261105-03 F2) Restore "keep both" and session lineage,
/// driven by the shared vectors in src/shared/backup-restore/keep_both_vectors.json
/// (contract: keep_both.md next to it). Each case seeds a ChatStore, writes the
/// vector's package as JSONL + blobs, and runs the importer's chats category.
final class BackupKeepBothTests: XCTestCase {

    private var root: URL!
    private var store: ChatStore!
    /// Session directories created under the real chat base, removed in tearDown.
    private var createdSessionDirs: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinisTests-F2-\(UUID().uuidString)", isDirectory: true)
        store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        ChatStore.testOverride = store
    }

    override func tearDown() async throws {
        ChatStore.testOverride = nil
        store = nil
        for dir in createdSessionDirs { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: - Vectors

    private static let vectorsURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // MinisTests
        .deletingLastPathComponent()   // ios
        .deletingLastPathComponent()   // src
        .appendingPathComponent("shared/backup-restore/keep_both_vectors.json")

    private func vectorCase(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.vectorsURL)
        let top = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try XCTUnwrap(top["cases"] as? [String: Any])
        return try XCTUnwrap(cases[name] as? [String: Any], "missing vector case \(name)")
    }

    private func date(_ iso: Any?) -> Date {
        ISO8601DateFormatter().date(from: iso as? String ?? "") ?? Date(timeIntervalSince1970: 0)
    }

    private func options(_ c: [String: Any]) -> BackupImporter.Options {
        var o = BackupImporter.Options()
        let wire = (c["options"] as? [String: Any])?["perItem"] as? [String: String] ?? [:]
        o.perItem = BackupImporter.ItemMode.perItem(fromWire: wire)
        return o
    }

    // MARK: - Seeding

    private func seedLocal(_ c: [String: Any]) async throws {
        let local = c["local"] as? [String: Any] ?? [:]
        for s in local["sessions"] as? [[String: Any]] ?? [] {
            let session = ChatSession(id: s["id"] as! String, title: s["title"] as? String,
                                      modelId: "test-model", createdAt: date(s["updatedAt"]),
                                      updatedAt: date(s["updatedAt"]))
            let outcome = await store.restoreSession(session, memoryEnabled: true, modelBinding: nil)
            XCTAssertEqual("\(outcome)", "inserted")
        }
        for m in local["messages"] as? [[String: Any]] ?? [] {
            let parts = #"[{"type":"text","value":"\#(m["text"] as? String ?? "")"}]"#
            let outcome = await store.restoreMessage(
                id: m["id"] as! String, sessionId: m["sessionId"] as! String,
                role: m["role"] as! String, partsJson: parts, createdAt: date(m["createdAt"]),
                tokenUsageJson: nil, sortOrder: m["sortOrder"] as? Int ?? 0,
                reasoningContent: nil, streamInterruptCount: 0, updatedAt: date(m["createdAt"]))
            XCTAssertEqual("\(outcome)", "inserted")
        }
    }

    /// The vector's package as data/*.jsonl, files.index entries and blobs.
    private func writePackage(_ c: [String: Any]) throws -> (root: URL, index: [BackupFileIndexEntry]) {
        let pkg = c["package"] as? [String: Any] ?? [:]
        let pkgRoot = root.appendingPathComponent("pkg-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let dataDir = pkgRoot.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        func writeLines(_ base: String, _ type: String, _ records: [[String: Any]]) throws {
            let lines = try records.map { d -> String in
                let env: [String: Any] = ["t": type, "v": 1, "d": d]
                return String(data: try JSONSerialization.data(withJSONObject: env), encoding: .utf8)!
            }
            try (lines.joined(separator: "\n") + "\n").write(
                to: dataDir.appendingPathComponent("\(base).jsonl"), atomically: true, encoding: .utf8)
        }

        let sessions = (pkg["sessions"] as? [[String: Any]] ?? []).map { s -> [String: Any] in
            var session: [String: Any] = ["id": s["id"]!, "modelId": "test-model",
                                          "createdAt": s["updatedAt"]!, "updatedAt": s["updatedAt"]!]
            if let t = s["title"] { session["title"] = t }
            if let f = s["folderId"], !(f is NSNull) { session["folderId"] = f }
            if let l = s["lineage"] { session["lineage"] = l }
            return ["session": session, "memoryEnabled": true]
        }
        try writeLines("sessions", "SessionV2", sessions)

        let messages = (pkg["messages"] as? [[String: Any]] ?? []).map { m -> [String: Any] in
            var out = m
            out["streamInterruptCount"] = 0
            return out
        }
        try writeLines("messages", "MessageV2", messages)

        let markers = (pkg["compactMarkers"] as? [[String: Any]] ?? []).map { k -> [String: Any] in
            var out = k
            out["summary"] = "summary"
            out["firstKeptSortOrder"] = 2
            out["compactedCount"] = 2
            out["createdAt"] = "2027-01-15T08:00:02Z"
            return out
        }
        if !markers.isEmpty { try writeLines("compact_markers", "CompactMarkerV2", markers) }

        var index: [BackupFileIndexEntry] = []
        for path in pkg["files"] as? [String] ?? [] {
            let bytes = Data("blob of \(path)".utf8)
            let sha = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let blobDir = pkgRoot.appendingPathComponent("blobs/\(sha.prefix(2))", isDirectory: true)
            try FileManager.default.createDirectory(at: blobDir, withIntermediateDirectories: true)
            try bytes.write(to: blobDir.appendingPathComponent(sha))
            index.append(.file(path: path, size: Int64(bytes.count), sha256: sha, category: .chats))
        }
        return (pkgRoot, index)
    }

    private func runChats(_ c: [String: Any]) async throws -> BackupImporter.CategoryReport {
        let pkg = try writePackage(c)
        return try await BackupImporter().importCategory(.chats, root: pkg.root, fileIndex: pkg.index,
                                                         options: options(c))
    }

    private func sessionDir(_ id: String) -> URL {
        AIChatViewModel.minisPersistentBase.appendingPathComponent(id, isDirectory: true)
    }

    private func kind(_ m: RawMessage) -> String {
        let types = m.parts.map { p -> String in
            switch p {
            case .text: return "text"
            case .mediaRef: return "media"
            case .toolUse: return "toolUse"
            case .toolResult: return "toolResult"
            }
        }
        switch types {
        case ["text", "media"]: return m.role == .user ? "userText+media" : "assistantText+media"
        case ["text"]: return m.role == .user ? "userText" : "assistantText"
        default: return types.joined(separator: "+")
        }
    }

    private func jsonObject(_ text: String?) -> NSDictionary? {
        guard let data = text?.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary
    }

    // MARK: - Cases

    func testKeepBothExistingSessionRestoresACopy() async throws {
        let c = try vectorCase("keep_both_existing_session")
        try await seedLocal(c)
        let report = try await runChats(c)
        let expect = c["expect"] as! [String: Any]
        let copyExpect = expect["copy"] as! [String: Any]

        // Report: one kept-both pair for S1, with a fresh id.
        XCTAssertEqual(report.keptBoth.map(\.id), ["S1"])
        let newId = try XCTUnwrap(report.keptBoth.first?.newId)
        createdSessionDirs.append(sessionDir(newId))
        XCTAssertNotEqual(newId, "S1")
        XCTAssertNotNil(UUID(uuidString: newId), "the copy id uses ChatStore's new-session format")
        // session + 4 messages + 1 marker
        XCTAssertEqual(report.imported, 6)
        XCTAssertEqual(report.updated, 0)

        // Local S1 untouched.
        let localRow = await store.getSession("S1")
        let local = try XCTUnwrap(localRow)
        let localExpect = expect["localUnchanged"] as! [String: Any]
        XCTAssertEqual(local.title, localExpect["title"] as? String)
        XCTAssertNil(local.lineage)
        let localMsgs = await store.loadMessages(sessionId: "S1")
        XCTAssertEqual(localMsgs.map(\.id), localExpect["messageIds"] as? [String])
        let localMarkers = await store.compactMarkers(sessionId: "S1")
        XCTAssertEqual(localMarkers.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionDir("S1").appendingPathComponent("attachments/p1.png").path),
                       "the local S1 directory is not written")

        // The copy row.
        let copyRow = await store.getSession(newId)
        let copy = try XCTUnwrap(copyRow)
        XCTAssertEqual(copy.title, BackupImporter.keepBothTitle("Trip"))
        let titles = copyExpect["titleSuffix"] as! [String: String]
        if AppLocalized("\("Trip") (from backup)") == titles["en"] {
            XCTAssertEqual(copy.title, titles["en"])
        }
        XCTAssertEqual(copy.updatedAt, date(copyExpect["updatedAt"]))
        XCTAssertEqual(jsonObject(copy.lineage), copyExpect["lineage"] as? NSDictionary)

        // Messages: new ids, same order / kinds / times, media moved to N/.
        let msgs = await store.loadMessages(sessionId: newId)
        XCTAssertEqual(msgs.map(kind), copyExpect["messageKinds"] as? [String])
        XCTAssertTrue(Set(msgs.map(\.id)).isDisjoint(with: ["M1", "M2", "M3", "M4", "L1"]))
        XCTAssertEqual(Set(msgs.map(\.id)).count, 4)
        XCTAssertEqual(msgs.map { Int64(($0.createdAt.timeIntervalSince1970 * 1000).rounded()) },
                       (copyExpect["createdAtMs"] as! [NSNumber]).map(\.int64Value))
        let mediaPath = msgs.first?.parts.compactMap { p -> String? in
            if case .mediaRef(let r) = p { return r.relativePath }
            return nil
        }.first
        XCTAssertEqual(mediaPath, (copyExpect["mediaRelativePath"] as! String).replacingOccurrences(of: "N/", with: "\(newId)/"))
        let toolUseIds = msgs.flatMap { m in m.parts.compactMap { p -> String? in
            if case .toolUse(let t) = p { return t.toolUseId }
            return nil
        } }
        XCTAssertEqual(toolUseIds, copyExpect["toolUseIdsUnchanged"] as? [String])

        // Marker: remapped onto the copies of M2 / M3.
        let markers = await store.compactMarkers(sessionId: newId)
        XCTAssertEqual(markers.count, 1)
        XCTAssertNotEqual(markers.first?.id, "C1")
        XCTAssertEqual(markers.first?.lastCompactedMessageId, msgs[1].id)
        XCTAssertEqual(markers.first?.firstKeptMessageId, msgs[2].id)

        // File: restored under N's directory.
        let file = sessionDir(newId).appendingPathComponent("attachments/p1.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(report.filesWritten, 1)

        // The copy's lineage reaches the backup wire as an object.
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: try enc.encode(copy)) as? [String: Any])
        XCTAssertEqual(wire["lineage"] as? NSDictionary, copyExpect["lineage"] as? NSDictionary)
    }

    /// The suffix the vectors expect, per locale, from the app's string
    /// catalog source (the test host ships no per-locale .lproj to load).
    func testKeepBothTitleSuffixIsLocalized() throws {
        let c = try vectorCase("keep_both_existing_session")
        let titles = ((c["expect"] as! [String: Any])["copy"] as! [String: Any])["titleSuffix"] as! [String: String]
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localizable.xcstrings")
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let key = "%@ (from backup)"
        let entry = try XCTUnwrap((catalog["strings"] as? [String: Any])?[key] as? [String: Any], "catalog has no \(key)")
        let locs = entry["localizations"] as? [String: Any] ?? [:]
        for (locale, expected) in titles.sorted(by: { $0.key < $1.key }) {
            let unit = (locs[locale] as? [String: Any])?["stringUnit"] as? [String: Any]
            let format = unit?["value"] as? String ?? key
            XCTAssertEqual(String(format: format, "Trip"), expected, locale)
        }
    }

    func testKeepBothOfAbsentSessionIsPlainInsert() async throws {
        let c = try vectorCase("keep_both_absent_session_is_plain_insert")
        try await seedLocal(c)
        let report = try await runChats(c)
        let expect = c["expect"] as! [String: Any]
        XCTAssertTrue(report.keptBoth.isEmpty)
        let ids = await store.listSessions().map(\.id)
        XCTAssertEqual(ids, expect["sessionIds"] as? [String])
        let row = await store.getSession("S2")
        let s = try XCTUnwrap(row)
        XCTAssertEqual(s.title, expect["title"] as? String)
        XCTAssertNil(s.lineage)
        let s2Msgs = await store.loadMessages(sessionId: "S2")
        XCTAssertEqual(s2Msgs.map(\.id), expect["messageIds"] as? [String])
    }

    func testSkipLeavesEverything() async throws {
        let c = try vectorCase("skip_leaves_everything")
        try await seedLocal(c)
        let report = try await runChats(c)
        let expect = c["expect"] as! [String: Any]
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(report.imported, 0)
        XCTAssertEqual(report.updated, 0)
        let s3 = await store.getSession("S3")
        let s3Msgs = await store.loadMessages(sessionId: "S3")
        let all = await store.listSessions()
        XCTAssertEqual(s3?.title, expect["title"] as? String)
        XCTAssertEqual(s3Msgs.map(\.id), expect["messageIds"] as? [String])
        XCTAssertEqual(all.count, expect["sessionCount"] as? Int)
    }

    func testUnknownModeReadsAsMerge() throws {
        let c = try vectorCase("unknown_mode_reads_as_merge")
        let o = options(c)
        XCTAssertEqual(o.perItem["S4"], .merge)
        XCTAssertEqual(BackupImporter.ItemMode(wire: "keep_both"), .keepBoth)
        XCTAssertEqual(BackupImporter.ItemMode(wire: "skip"), .skip)
        XCTAssertEqual(BackupImporter.ItemMode(wire: nil), .merge)
        let decoded = try JSONDecoder().decode([String: BackupImporter.ItemMode].self,
                                               from: Data(#"{"a":"replace","b":"keep_both","c":7}"#.utf8))
        XCTAssertEqual(decoded, ["a": .merge, "b": .keepBoth, "c": .merge])
        XCTAssertTrue(BackupImporter.Options().perItem.isEmpty, "no options = merge everything")
    }

    func testLineageWireTolerance() throws {
        let c = try vectorCase("lineage_wire")
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        func session(lineage: Any) throws -> ChatSession {
            let obj: [String: Any] = ["id": "S1", "modelId": "m", "createdAt": "2027-01-15T08:00:00Z",
                                      "updatedAt": "2027-01-15T08:00:00Z", "lineage": lineage]
            return try dec.decode(ChatSession.self, from: try JSONSerialization.data(withJSONObject: obj))
        }
        let parsed = try session(lineage: c["backupSessionRecordLineage"]!)
        XCTAssertEqual(jsonObject(parsed.lineage),
                       (c["expect"] as! [String: Any])["storedTextParsesTo"] as? NSDictionary,
                       "unknown keys are kept")
        XCTAssertNil(try session(lineage: c["unparsable"]!).lineage)
        XCTAssertNil(try session(lineage: 42).lineage)
        XCTAssertNil(try session(lineage: NSNull()).lineage)
        // A record with no lineage key (older package) still decodes.
        let old = try dec.decode(ChatSession.self, from: Data(
            #"{"id":"S1","modelId":"m","createdAt":"2027-01-15T08:00:00Z","updatedAt":"2027-01-15T08:00:00Z"}"#.utf8))
        XCTAssertNil(old.lineage)
        XCTAssertEqual(SessionLineage.sourceSessionId(SessionLineage.keepBoth(sourceSessionId: "S1")), "S1")
    }

    /// Restore of a session record: lineage from the package when present,
    /// otherwise the local value is kept (COALESCE).
    func testRestoreSessionKeepsLocalLineageWhenPackageHasNone() async throws {
        var s = ChatSession(id: "S5", title: "A", modelId: "m",
                            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                            updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        s.lineage = SessionLineage.keepBoth(sourceSessionId: "S0")
        _ = await store.restoreSession(s, memoryEnabled: true, modelBinding: nil)
        var newer = s
        newer.lineage = nil
        newer.updatedAt = Date(timeIntervalSince1970: 1_800_000_100)
        newer.title = "B"
        let outcome = await store.restoreSession(newer, memoryEnabled: true, modelBinding: nil)
        XCTAssertEqual("\(outcome)", "updated")
        let got = await store.getSession("S5")
        XCTAssertEqual(got?.title, "B")
        XCTAssertEqual(SessionLineage.sourceSessionId(got?.lineage), "S0")
    }

    // MARK: - Sync (SessionV2)

    func testSessionV2CarriesLineageField() {
        var s = ChatSession(id: "S6", modelId: "m", createdAt: Date(), updatedAt: Date())
        s.lineage = SessionLineage.keepBoth(sourceSessionId: "S1")
        let synced = SyncedSession.from(s, memoryEnabled: true, modelBinding: nil)
        XCTAssertEqual(synced.lineage, s.lineage)
        let field = SyncedSession.syncMetadata.fields.first { $0.cloudKey == "lineage" }
        XCTAssertNotNil(field, "SessionV2 declares the lineage field")
        XCTAssertEqual(field.map { $0.extract(synced) }, .string(s.lineage!))
    }

    /// An older peer sends no lineage: a newer inbound row must not erase ours;
    /// a peer that sends one fills ours.
    func testInboundSessionMergeCoalescesLineage() async throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var s = ChatSession(id: "S7", title: "A", modelId: "m", createdAt: t0, updatedAt: t0)
        s.lineage = SessionLineage.keepBoth(sourceSessionId: "S1")
        _ = await store.restoreSession(s, memoryEnabled: true, modelBinding: nil)

        let older = ChatSession(id: "S7", title: "B", modelId: "m", createdAt: t0,
                                updatedAt: t0.addingTimeInterval(60))
        await store.mergeRemoteSession(older, fromDeviceId: "", remoteLineage: nil)
        var got = await store.getSession("S7")
        XCTAssertEqual(got?.title, "B")
        XCTAssertEqual(SessionLineage.sourceSessionId(got?.lineage), "S1")

        let plain = ChatSession(id: "S8", title: "C", modelId: "m", createdAt: t0, updatedAt: t0)
        _ = await store.restoreSession(plain, memoryEnabled: true, modelBinding: nil)
        await store.mergeRemoteSession(plain, fromDeviceId: "",
                                       remoteLineage: SessionLineage.keepBoth(sourceSessionId: "S9"))
        got = await store.getSession("S8")
        XCTAssertEqual(SessionLineage.sourceSessionId(got?.lineage), "S9")
    }
}
