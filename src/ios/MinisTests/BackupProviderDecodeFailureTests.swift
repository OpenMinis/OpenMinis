import XCTest
@testable import Minis

/// [T-b01-xplat-decode] A provider_config.json the restore cannot decode used
/// to be swallowed by `try?`: the page said "Unreadable 1", the log said
/// nothing, and the result's warnings were empty. The restore now decodes
/// through `decodePackageProviderConfig` and turns a failure into a warning
/// that names the error kind, the key and where it is.
final class BackupProviderDecodeFailureTests: XCTestCase {

    private func json(_ s: String) -> Data { Data(s.utf8) }

    private func failure(_ s: String) -> String? {
        switch BackupImporter.decodePackageProviderConfig(json(s)) {
        case .success: return nil
        case .failure(let message): return message.description
        }
    }

    func testMissingRequiredKeyNamesTheKeyAndPath() throws {
        let w = try XCTUnwrap(failure(#"{"instances":[{"label":"B01X-P1","providerType":"openAI","credentialType":"apiKey","createdAt":"2026-10-16T04:31:29Z"}]}"#))
        XCTAssertTrue(w.contains("keyNotFound"), w)
        XCTAssertTrue(w.contains("'id'"), w)
        XCTAssertTrue(w.contains("instances[0]"), w)
    }

    func testWrongTypeNamesTheKeyAndPath() throws {
        let w = try XCTUnwrap(failure(#"{"instances":[{"id":"B01X-1","label":"B01X-P1","providerType":"openAI","credentialType":"apiKey","isEnabled":"yes","createdAt":"2026-10-16T04:31:29Z"}]}"#))
        XCTAssertTrue(w.contains("typeMismatch"), w)
        XCTAssertTrue(w.contains("instances[0].isEnabled"), w)
    }

    func testBrokenJSONIsReported() throws {
        let w = try XCTUnwrap(failure(#"{"instances":["#))
        XCTAssertTrue(w.contains("dataCorrupted"), w)
    }

    func testBadDateNamesThePath() throws {
        let w = try XCTUnwrap(failure(#"{"instances":[{"id":"B01X-1","label":"B01X-P1","providerType":"openAI","credentialType":"apiKey","createdAt":1760000000}]}"#))
        XCTAssertTrue(w.contains("instances[0].createdAt"), w)
    }

    /// The package's dates are ISO-8601 (the backup's coder), and Android's
    /// shape decodes.
    func testAndroidShapeDecodes() throws {
        let data = json(#"{"instances":[{"id":"B01X-1","label":"B01X-P1","providerType":"openAI","credentialType":"apiKey","createdAt":"2026-10-16T04:31:29Z"}],"modelGroups":[{"id":"G","name":"B01X-G","memberEntryIds":[]}]}"#)
        guard case .success(let c) = BackupImporter.decodePackageProviderConfig(data) else {
            return XCTFail("did not decode")
        }
        XCTAssertEqual(c.instances.map(\.label), ["B01X-P1"])
        XCTAssertEqual(c.modelGroups.map(\.name), ["B01X-G"])
    }
}
