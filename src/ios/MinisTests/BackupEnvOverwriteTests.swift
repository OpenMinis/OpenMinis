import XCTest
@testable import Minis

/// [FIX-261105-11] (INV-261105-03 F4) Restore option `overwrite` for
/// environment variable values, driven by the shared vectors
/// `env_overwrite` / `env_no_overwrite_default` in
/// src/shared/backup-restore/keep_both_vectors.json (contract: keep_both.md §5).
///
/// EnvVarStore has no test override, so the cases run against the shared
/// store; every variable a case touches is removed again in tearDown, and a
/// case is skipped when one of its names already exists on the simulator.
@MainActor
final class BackupEnvOverwriteTests: XCTestCase {

    private var root: URL!
    private var touchedKeys: Set<String> = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinisTests-F4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("data"),
                                                withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        let store = EnvVarStore.shared
        for key in touchedKeys {
            if let e = store.entries.first(where: { $0.key == key }) { store.delete(id: e.id) }
        }
        touchedKeys = []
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

    private func vars(_ side: Any?) -> [[String: Any]] {
        (side as? [String: Any])?["envVars"] as? [[String: Any]] ?? []
    }

    /// Seeds the local side, writes the package (env_vars.json + secrets.json)
    /// and runs the environment variables category.
    private func run(_ c: [String: Any]) async throws -> BackupImporter.CategoryReport {
        let store = EnvVarStore.shared
        let local = vars(c["local"]), pkg = vars(c["package"])
        let all = Set((local + pkg).compactMap { ($0["key"] as? String)?.uppercased() })
        for k in all where store.entries.contains(where: { $0.key == k })
            || EnvVarStore.loadValueSync(forKey: k) != nil {
            throw XCTSkip("simulator already has env var \(k); not touching it")
        }
        touchedKeys = all

        for v in local {
            let key = v["key"] as! String
            store.add(key: key, value: v["value"] as? String ?? "", note: v["note"] as? String ?? "")
            let entry = try XCTUnwrap(store.entries.first(where: { $0.key == key.uppercased() }))
            if (v["enabled"] as? Bool) == false { store.setEnabled(id: entry.id, false) }
        }

        let entries = pkg.enumerated().map { i, v in
            EnvVarBackupEntry(id: "pkg-\(i)", key: v["key"] as! String, createdAt: Date(),
                              note: v["note"] as? String ?? "", enabled: v["enabled"] as? Bool ?? true)
        }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(entries).write(to: root.appendingPathComponent("data/env_vars.json"))
        var secrets = BackupSecrets()
        secrets.envVars = pkg.map {
            BackupSecrets.EnvVarSecret(name: $0["key"] as! String,
                                       value: Data(($0["value"] as? String ?? "").utf8).base64EncodedString())
        }
        try JSONEncoder().encode(secrets).write(to: root.appendingPathComponent("secrets.json"))

        var o = BackupImporter.Options()
        o.overwrite = Set((c["options"] as? [String: Any])?["overwrite"] as? [String] ?? [])
        return try await BackupImporter().importCategory(.environmentVariables, root: root,
                                                         fileIndex: [], options: o)
    }

    /// "old -> new" in the vector means the final value is "new".
    private func checkValues(_ expect: [String: Any]) {
        for (k, v) in expect["values"] as? [String: String] ?? [:] {
            let want = v.components(separatedBy: " -> ").last!
            XCTAssertEqual(EnvVarStore.loadValueSync(forKey: k), want, "value of \(k)")
        }
    }

    // MARK: - Cases

    func testEnvOverwrite() async throws {
        let c = try vectorCase("env_overwrite")
        let report = try await run(c)
        let expect = try XCTUnwrap(c["expect"] as? [String: Any])
        checkValues(expect)
        XCTAssertEqual(report.updated, expect["updated"] as? Int)
        XCTAssertEqual(report.imported, expect["imported"] as? Int)
        XCTAssertEqual(report.skipped, 1, "OTHER is present and not named in overwrite")

        let want = try XCTUnwrap(expect["API_TOKEN"] as? [String: Any])
        let store = EnvVarStore.shared
        let entry = try XCTUnwrap(store.entries.first(where: { $0.key == "API_TOKEN" }))
        XCTAssertEqual(entry.note, want["note"] as? String)
        XCTAssertEqual(store.isEnabled(id: entry.id), want["enabled"] as? Bool)
        XCTAssertEqual(store.entries.filter { $0.key == "API_TOKEN" }.count, 1)
    }

    func testEnvNoOverwriteDefault() async throws {
        let c = try vectorCase("env_no_overwrite_default")
        let report = try await run(c)
        let expect = try XCTUnwrap(c["expect"] as? [String: Any])
        checkValues(expect)
        XCTAssertEqual(report.updated, expect["updated"] as? Int)
    }

    /// An empty package value never overwrites, even when named.
    func testEmptyPackageValueNeverOverwrites() async throws {
        let c: [String: Any] = [
            "local": ["envVars": [["key": "F4_EMPTY_PROBE", "value": "old"]]],
            "package": ["envVars": [["key": "F4_EMPTY_PROBE", "value": ""]]],
            "options": ["overwrite": ["env:f4_empty_probe"]],
        ]
        let report = try await run(c)
        XCTAssertEqual(EnvVarStore.loadValueSync(forKey: "F4_EMPTY_PROBE"), "old")
        XCTAssertEqual(report.updated, 0)
        XCTAssertEqual(report.skipped, 1)
    }

    func testOverwriteKeyParsing() {
        var o = BackupImporter.Options()
        o.overwrite = ["env:api_token", "mcp:x", "provider:y", "bogus", "env:", "ENV:NOPE"]
        XCTAssertEqual(o.overwriteEnvNames, ["API_TOKEN"])
    }
}
