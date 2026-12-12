import XCTest
@testable import Minis

/// [FIX-261105-09] (INV-261105-03 F7) Backup JSONL encodes `createdAt` with
/// `.iso8601` (whole seconds), so a turn whose messages were all written
/// within one second came back with identical `created_at`, and opening the
/// session renumbered them by id (random UUID order), putting a tool result
/// before its call. Packages now carry `createdAtMs`, and ties keep their
/// sort_order.
///
/// The fixture's ids DESCEND along the true order, so id order is the exact
/// reverse of conversation order and the two cannot be confused.
final class BackupSameSecondOrderTests: XCTestCase {

    private var root: URL!
    private var store: ChatStore!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinisTests-F7-\(UUID().uuidString)", isDirectory: true)
        store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        ChatStore.testOverride = store
    }

    override func tearDown() async throws {
        ChatStore.testOverride = nil
        store = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    /// user -> assistant(toolUse) -> user(toolResult) -> assistant, 0.2 s apart,
    /// all inside one wall-clock second.
    private func fixture(sessionId: String) -> [RawMessage] {
        let t0 = 1_800_000_000.1
        let specs: [(id: String, role: MessageRole, part: ContentPart)] = [
            ("DDDDDDDD-0000-0000-0000-000000000001", .user, .text("run ls")),
            ("CCCCCCCC-0000-0000-0000-000000000002", .assistant,
             .toolUse(ToolUse(toolUseId: "toolu_f7", name: "shell", input: "{\"cmd\":\"ls\"}",
                              description: nil, thoughtSignature: nil))),
            ("BBBBBBBB-0000-0000-0000-000000000003", .user,
             .toolResult(ToolResult(toolUseId: "toolu_f7", output: "a.txt", success: true,
                                    mediaRef: nil, snapshot: nil, pageURL: nil, status: "success"))),
            ("AAAAAAAA-0000-0000-0000-000000000004", .assistant, .text("there is a.txt")),
        ]
        return specs.enumerated().map { i, s in
            var m = RawMessage(id: s.id, sessionId: sessionId, role: s.role, parts: [s.part],
                               createdAt: Date(timeIntervalSince1970: t0 + 0.2 * Double(i)))
            m.sortOrder = i
            return m
        }
    }

    private func kinds(_ msgs: [RawMessage]) -> [String] {
        msgs.map { m in
            switch m.parts.first {
            case .toolUse: return "toolUse"
            case .toolResult: return "toolResult"
            case .text: return m.role == .user ? "userText" : "assistantText"
            default: return "?"
            }
        }
    }

    private let expected = ["userText", "toolUse", "toolResult", "assistantText"]

    private func insert(_ msgs: [RawMessage]) async throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        for m in msgs {
            let parts = String(data: try enc.encode(m.parts), encoding: .utf8)!
            let outcome = await store.restoreMessage(
                id: m.id, sessionId: m.sessionId, role: m.role.rawValue, partsJson: parts,
                createdAt: m.createdAt, tokenUsageJson: nil, sortOrder: m.sortOrder,
                reasoningContent: nil, streamInterruptCount: 0, updatedAt: m.createdAt)
            XCTAssertEqual("\(outcome)", "inserted")
        }
    }

    /// Control: the same rows inserted WITHOUT the backup round trip (sub-second
    /// created_at intact) survive the open-session repair untouched.
    func testControlWithoutBackupRoundTripKeepsOrder() async throws {
        let session = await store.createSession(modelId: "test-model", title: "F7 control")
        try await insert(fixture(sessionId: session.id))
        let report = await store.repairSessionIfNeeded(sessionId: session.id)
        let loaded = await store.loadMessages(sessionId: session.id)
        print("F7 control: sortOrderFixed=\(report.sortOrderFixed) order=\(kinds(loaded))")
        XCTAssertEqual(report.sortOrderFixed, 0)
        XCTAssertEqual(kinds(loaded), expected)
    }

    /// Backup writer -> package reader -> restoreMessage (as importChats
    /// calls it) -> the repair AIChatView runs before loadSession.
    private func roundTrip(sessionId: String, legacy: Bool) async throws -> (before: [RawMessage], after: [RawMessage], fixed: Int, line: String) {
        let original = fixture(sessionId: sessionId)
        let dataDir = root.appendingPathComponent("pkg-\(legacy)/data", isDirectory: true)
        let writer = BackupJSONLWriter(directory: dataDir, baseName: "messages")
        for m in original {
            // legacy: a package written before createdAtMs existed.
            if legacy { try writer.write(BackupRecordEnvelope(t: "MessageV2", d: m)) }
            else { try writer.write(BackupRecordEnvelope(t: "MessageV2", d: BackupMessageRecord(m))) }
        }
        try writer.close()
        let line = try String(contentsOf: dataDir.appendingPathComponent("messages.jsonl"), encoding: .utf8)
            .split(separator: "\n").first.map(String.init) ?? ""

        let decoded = await BackupImporter().readJSONL(dataDir, base: "messages", as: BackupMessageRecord.self)
        XCTAssertEqual(decoded.count, 4)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        for r in decoded {
            let m = r.message
            let parts = String(data: try enc.encode(m.parts), encoding: .utf8)!
            let outcome = await store.restoreMessage(
                id: m.id, sessionId: m.sessionId, role: m.role.rawValue, partsJson: parts,
                createdAt: r.createdAt, tokenUsageJson: nil, sortOrder: m.sortOrder,
                reasoningContent: nil, streamInterruptCount: 0, updatedAt: r.createdAt)
            XCTAssertEqual("\(outcome)", "inserted")
        }
        let before = await store.loadMessages(sessionId: sessionId)
        let report = await store.repairSessionIfNeeded(sessionId: sessionId)
        let after = await store.loadMessages(sessionId: sessionId)
        return (before, after, report.sortOrderFixed, line)
    }

    /// The package carries createdAtMs: the restored rows get their real
    /// sub-second times back, and opening the session changes nothing.
    func testSameSecondTurnSurvivesBackupRoundTripAndOpenRepair() async throws {
        let session = await store.createSession(modelId: "test-model", title: "F7")
        let r = try await roundTrip(sessionId: session.id, legacy: false)
        XCTAssertTrue(r.line.contains("\"createdAt\":\"2027-01-15T08:00:00Z\""), "createdAt keeps its old shape: \(r.line)")
        XCTAssertTrue(r.line.contains("\"createdAtMs\":1800000000100"), r.line)
        let ms = { (m: RawMessage) in Int64((m.createdAt.timeIntervalSince1970 * 1000).rounded()) }
        XCTAssertEqual(r.after.map(ms), fixture(sessionId: session.id).map(ms))
        XCTAssertEqual(r.fixed, 0)
        XCTAssertEqual(kinds(r.after), expected)
    }

    /// A package written before createdAtMs: all four rows share one second.
    /// Opening the session must keep the package's sort_order (the tie-break)
    /// rather than renumber by id.
    func testLegacyWholeSecondPackageKeepsOrderOnOpen() async throws {
        let session = await store.createSession(modelId: "test-model", title: "F7 legacy")
        let r = try await roundTrip(sessionId: session.id, legacy: true)
        XCTAssertFalse(r.line.contains("createdAtMs"))
        XCTAssertEqual(Set(r.after.map { $0.createdAt.timeIntervalSince1970 }).count, 1)
        XCTAssertEqual(kinds(r.before), expected)
        XCTAssertEqual(r.fixed, 0)
        XCTAssertEqual(kinds(r.after), expected,
                       "opening the restored session must not reorder a same-second turn")
    }

    /// The record decodes a line with no createdAtMs, and one whose
    /// createdAtMs is not a number, without losing the message.
    func testRecordToleratesMissingOrBadCreatedAtMs() throws {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let base = #"{"id":"m1","sessionId":"s1","role":"user","parts":[],"createdAt":"2027-01-15T08:00:00Z","sortOrder":3,"streamInterruptCount":0"#
        let plain = try dec.decode(BackupMessageRecord.self, from: Data((base + "}").utf8))
        XCTAssertNil(plain.createdAtMs)
        XCTAssertEqual(plain.createdAt.timeIntervalSince1970, 1_800_000_000)
        let bad = try dec.decode(BackupMessageRecord.self, from: Data((base + #","createdAtMs":"x"}"#).utf8))
        XCTAssertNil(bad.createdAtMs)
        XCTAssertEqual(bad.message.sortOrder, 3)
    }
}
