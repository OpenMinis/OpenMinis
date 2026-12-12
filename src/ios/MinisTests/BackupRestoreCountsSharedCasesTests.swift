import XCTest
@testable import Minis

/// [T-b01-restore-counts] The restore completion counts on the cases Android
/// runs too (src/shared/backup-restore/b01_restore_counts.json, written with
/// Android's f2c2e8149): the same local / backup pair must give the same
/// imported / updated / skipped on both platforms.
final class BackupRestoreCountsSharedCasesTests: XCTestCase {

    /// MinisTests/SharedFixtures/b01_restore_counts.json is a symlink to the
    /// shared file, so the test bundle carries the one copy Android reads (the
    /// sandboxed test host cannot open the repo path itself).
    private static var fixture: URL? {
        Bundle(for: BackupRestoreCountsSharedCasesTests.self)
            .url(forResource: "b01_restore_counts", withExtension: "json")
    }

    /// The fixture's `local` side stands for this device, whose dates carry
    /// fractions of a second; the `remote` side is a package (whole seconds).
    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let v = f.date(from: s) { return v }
            f.formatOptions = [.withInternetDateTime]
            if let v = f.date(from: s) { return v }
            throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: s))
        }
        return d
    }

    private func cases() throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: try XCTUnwrap(Self.fixture, "b01_restore_counts.json not in the test bundle"))
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(doc["cases"] as? [String: [String: Any]])
    }

    /// The shared documents carry only what the cases are about; an iOS
    /// package always writes these keys, so absent ones are filled empty.
    private func config(_ o: Any?) throws -> ProviderConfig {
        var doc = try XCTUnwrap(o as? [String: Any])
        for key in ["instances", "modelEntries", "modelGroups", "agentLoopModelEntryIds", "agentLoopGroupIds",
                    "deletedInstances", "deletedModelEntries", "deletedModelGroups"] where doc[key] == nil {
            doc[key] = [Any]()
        }
        for key in ["sessionBindings", "sessionInferenceConfigs"] where doc[key] == nil {
            doc[key] = [String: Any]()
        }
        // The shared groups are in Android's wire shape, which omits a default
        // `strategy` ("fallback") and names iOS's `limited` "default". iOS
        // requires `strategy` and drops a group without it, so this fills the
        // defaults in the way Android means them. (That Android -> iOS gap in
        // the real restore is reported separately.)
        if let groups = doc["modelGroups"] as? [[String: Any]] {
            doc["modelGroups"] = groups.map { g -> [String: Any] in
                var g = g
                if g["strategy"] == nil { g["strategy"] = "fallback" }
                if (g["fallbackStrategy"] as? String) == "default" { g["fallbackStrategy"] = "limited" }
                return g
            }
        }
        return try Self.decoder().decode(ProviderConfig.self, from: JSONSerialization.data(withJSONObject: doc))
    }

    func testEverySharedCaseCountsTheSameAsAndroid() throws {
        let all = try cases()
        XCTAssertGreaterThanOrEqual(all.count, 14, "the shared file lost cases")
        for name in all.keys.sorted() {
            let c = all[name]!
            let local = try config(c["local"])
            let remote = try config(c["remote"])
            let out = BackupProviderMerge.merge(local: local, backup: remote, now: Date())
            let creds = Set((c["credentialsWritten"] as? [String]) ?? [])
            let got = BackupProviderMerge.counts(out, packageInstanceIds: remote.instances.map(\.id), credentialsWritten: creds)
            let want = try XCTUnwrap(c["expect"] as? [String: Any])
            XCTAssertEqual([got.imported, got.updated, got.skipped],
                           [want["imported"] as? Int, want["updated"] as? Int, want["skipped"] as? Int].compactMap { $0 },
                           "\(name): imported/updated/skipped")
            if let m = want["mergedByName"] as? [String: String] {
                XCTAssertEqual(out.groupIdRewrites, m, "\(name): same-name rewrites")
            }
        }
    }
}
