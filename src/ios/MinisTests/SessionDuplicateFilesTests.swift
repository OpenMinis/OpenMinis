import XCTest
@testable import Minis

/// [FIX-261105-13] (INV-261105-03 F3) Duplicating a chat copies its session
/// folder, and the copy's media references point into the copy's folder: the
/// copy keeps its attachments after the source is deleted, and starts with
/// the source's workspace instead of an empty one.
@MainActor
final class SessionDuplicateFilesTests: XCTestCase {

    private var root: URL!
    private var store: ChatStore!
    private var created: [String] = []
    private let base = AIChatViewModel.minisPersistentBase

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinisTests-F3-\(UUID().uuidString)", isDirectory: true)
        store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        ChatStore.testOverride = store
    }

    override func tearDown() async throws {
        for id in created { try? FileManager.default.removeItem(at: base.appendingPathComponent(id)) }
        ChatStore.testOverride = nil
        store = nil
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private func write(_ text: String, _ rel: String, in sid: String) throws {
        let url = base.appendingPathComponent(sid).appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func testDuplicateCopiesTheFolderAndRebasesMedia() async throws {
        let src = await store.createSession(modelId: "test-model", title: "Trip")
        created.append(src.id)
        try write("png", "images/a.png", in: src.id)
        try write("# notes", "workspace/notes.md", in: src.id)
        try write("snap", "browser/page.png", in: src.id)
        // A link out of the session folder is not followed or copied.
        try FileManager.default.createSymbolicLink(
            at: base.appendingPathComponent(src.id).appendingPathComponent("workspace/out"),
            withDestinationURL: root)
        let shared = MediaRef(id: "G", relativePath: "shared/elsewhere.png", mimeType: "image/png", originalFileName: nil)
        await store.appendMessage(RawMessage(
            id: UUID().uuidString, sessionId: src.id, role: .user,
            parts: [.text("look"),
                    .mediaRef(MediaRef(id: "P", relativePath: "\(src.id)/images/a.png",
                                       mimeType: "image/png", originalFileName: "a.png")),
                    .mediaRef(shared)],
            createdAt: Date()))

        let duplicated = await SessionForkManager.shared.duplicateSession(sessionId: src.id)
        let copy = try XCTUnwrap(duplicated)
        created.append(copy.id)
        let copyDir = base.appendingPathComponent(copy.id)
        for rel in ["images/a.png", "workspace/notes.md", "browser/page.png"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: copyDir.appendingPathComponent(rel).path), rel)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: copyDir.appendingPathComponent("workspace/out").path),
                       "symlinks are not copied")

        let copied = await store.loadMessages(sessionId: copy.id)
        let parts = try XCTUnwrap(copied.first?.parts)
        let paths = parts.compactMap { part -> String? in
            if case .mediaRef(let r) = part { return r.relativePath }
            return nil
        }
        XCTAssertEqual(paths, ["\(copy.id)/images/a.png", "shared/elsewhere.png"])

        // The source's folder goes away with the source; the copy's media stays.
        try FileManager.default.removeItem(at: base.appendingPathComponent(src.id))
        XCTAssertEqual(try String(contentsOf: copyDir.appendingPathComponent("images/a.png"), encoding: .utf8), "png")
    }

    func testDuplicateOfAChatWithNoFolderStillWorks() async throws {
        let src = await store.createSession(modelId: "test-model", title: "Plain")
        created.append(src.id)
        await store.appendMessage(RawMessage(id: UUID().uuidString, sessionId: src.id, role: .user,
                                             parts: [.text("hi")], createdAt: Date()))
        let duplicated = await SessionForkManager.shared.duplicateSession(sessionId: src.id)
        let copy = try XCTUnwrap(duplicated)
        created.append(copy.id)
        let n = await store.loadMessages(sessionId: copy.id).count
        XCTAssertEqual(n, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent(copy.id).path))
    }

    func testCopyTreeRefusesNonSessionIds() async {
        let n = await SessionForkManager.copySessionFiles(from: "memory", to: UUID().uuidString)
        XCTAssertEqual(n, 0)
    }
}
