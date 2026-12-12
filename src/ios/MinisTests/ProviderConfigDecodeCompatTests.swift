import XCTest
@testable import Minis

/// [T-b01-xplat-decode] ProviderConfig is decoded by three readers: the local
/// provider-config.json (ProviderConfigStore), iCloud sync (CloudSyncEngine)
/// and backup restore (BackupImporter). These tests pin what an iOS-written
/// config decodes to, so making the decoder accept Android's shape cannot
/// change the meaning of data that already decodes.
final class ProviderConfigDecodeCompatTests: XCTestCase {

    private static func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: ProviderConfigDecodeCompatTests.self)
            .url(forResource: name, withExtension: "json"), "\(name).json not in the test bundle")
        return try Data(contentsOf: url)
    }

    /// The backup's coders (BackupImporter / BackupExporter).
    private static func backupDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func backupEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return e
    }

    // MARK: - Data that already decodes

    /// An iOS config with every field set decodes and re-encodes to exactly the
    /// bytes recorded from the decoder as it was before Android's shape was
    /// accepted (the .golden file was written by this test on that code).
    func testFullIOSConfigDecodesToTheRecordedResult() throws {
        let config = try Self.backupDecoder().decode(ProviderConfig.self,
                                                     from: Self.fixture("b01x_ios_full_provider_config"))
        let actual = String(decoding: try Self.backupEncoder().encode(config), as: UTF8.self)
        guard let golden = try? Self.fixture("b01x_ios_full_provider_config.golden") else {
            print("=== GOLDEN BEGIN ===\n\(actual)\n=== GOLDEN END ===")
            return XCTFail("b01x_ios_full_provider_config.golden.json is missing; actual output printed above")
        }
        let expected = String(decoding: golden, as: UTF8.self)
        if actual != expected.trimmingCharacters(in: .newlines) {
            print("=== GOLDEN BEGIN ===\n\(actual)\n=== GOLDEN END ===")
        }
        XCTAssertEqual(actual, expected.trimmingCharacters(in: .newlines))
    }

    /// The local file and iCloud sync use the default date coding; a config
    /// survives that round trip unchanged, field for field.
    func testFullIOSConfigSurvivesTheLocalStoreAndSyncCoding() throws {
        let config = try Self.backupDecoder().decode(ProviderConfig.self,
                                                     from: Self.fixture("b01x_ios_full_provider_config"))
        let local = try JSONEncoder().encode(config)
        let back = try JSONDecoder().decode(ProviderConfig.self, from: local)
        XCTAssertEqual(back, config)
        XCTAssertEqual(back.instances.map(\.isEnabled), [true, false])
        XCTAssertEqual(back.instances.map(\.appendV1Suffix), [true, false])
        XCTAssertEqual(back.modelEntries.map(\.isHidden), [true, false, false])
        XCTAssertEqual(back.modelEntries.map(\.isCustom), [true, false, false])
        XCTAssertEqual(back.modelGroups.map(\.strategy), [.fallback, .loadBalance, .fallback])
        XCTAssertEqual(back.modelGroups.map(\.fallbackStrategy), [.limited, .always, .limited])
        XCTAssertEqual(back.sessionBindings.count, 2)
    }

    // MARK: - Android's package (fields equal to their default are omitted)

    /// data/provider_config.json from the Pixel 4a package of the B01 cross
    /// platform run, cut to its B01X- test data. Before the fix this failed
    /// with keyNotFound "isEnabled" at instances[0].
    func testAndroidPackageDecodes() throws {
        let config = try Self.backupDecoder().decode(ProviderConfig.self,
                                                     from: Self.fixture("b01x_android_provider_config"))
        let inst = try XCTUnwrap(config.instances.first { $0.label == "B01X-P1" })
        XCTAssertTrue(inst.isEnabled)
        XCTAssertTrue(inst.appendV1Suffix)
        XCTAssertEqual(inst.customBaseURL, "https://b01x.invalid")

        let m1 = try XCTUnwrap(config.modelEntries.first { $0.baseModel.id == "b01x-m1" })
        let m2 = try XCTUnwrap(config.modelEntries.first { $0.baseModel.id == "b01x-m2" })
        XCTAssertTrue(m1.isHidden)
        XCTAssertFalse(m2.isHidden)
        XCTAssertTrue(m1.isCustom)
        XCTAssertTrue(m2.isCustom)
        XCTAssertEqual(m1.overrides.displayName, "Y")
        XCTAssertEqual(m1.overrides.contextWindow, 200000)

        XCTAssertEqual(config.modelGroups.map(\.name), ["B01X-G-CODEX", "B01X-G-SAME", "B01X-G-NEW"])
        let p = inst.id
        let codex = config.modelGroups[0], same = config.modelGroups[1], new = config.modelGroups[2]
        XCTAssertEqual(codex.memberEntryIds, ["\(p)/b01x-m1", "\(p)/b01x-m2"])
        XCTAssertEqual(codex.strategy, .fallback)
        XCTAssertEqual(codex.fallbackStrategy, .limited)
        XCTAssertEqual(codex.defaultThinkingLevel, .high)
        XCTAssertEqual(same.memberEntryIds, ["\(p)/b01x-m2"])
        XCTAssertEqual(same.strategy, .loadBalance)
        XCTAssertEqual(same.fallbackStrategy, .always)
        XCTAssertEqual(same.defaultThinkingLevel, .medium)
        XCTAssertEqual(new.memberEntryIds, ["\(p)/b01x-m2", "\(p)/b01x-m1"])
        XCTAssertEqual(new.strategy, .fallback)
        XCTAssertNil(new.defaultThinkingLevel)

        XCTAssertTrue(config.sessionBindings.isEmpty)
    }

    // MARK: - One field missing at a time

    private func fullDoc() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Self.fixture("b01x_ios_full_provider_config")) as? [String: Any])
    }

    private func decode(_ doc: [String: Any]) throws -> ProviderConfig {
        try Self.backupDecoder().decode(ProviderConfig.self, from: JSONSerialization.data(withJSONObject: doc))
    }

    private func editing(_ key: String, _ body: (inout [String: Any]) -> Void) throws -> [String: Any] {
        var doc = try fullDoc()
        var items = try XCTUnwrap(doc[key] as? [[String: Any]])
        for i in items.indices { body(&items[i]) }
        doc[key] = items
        return doc
    }

    func testMissingIsEnabledMeansEnabled() throws {
        let c = try decode(editing("instances") { $0["isEnabled"] = nil })
        XCTAssertEqual(c.instances.map(\.isEnabled), [true, true])
    }

    func testMissingIsHiddenAndIsCustomMeanFalse() throws {
        let c = try decode(editing("modelEntries") { $0["isHidden"] = nil; $0["isCustom"] = nil })
        XCTAssertEqual(c.modelEntries.map(\.isHidden), [false, false, false])
        XCTAssertEqual(c.modelEntries.map(\.isCustom), [false, false, false])
    }

    func testMissingSessionBindingsMeansNone() throws {
        var doc = try fullDoc()
        doc["sessionBindings"] = nil
        let c = try decode(doc)
        XCTAssertTrue(c.sessionBindings.isEmpty)
        XCTAssertEqual(c.instances.count, 2)
        XCTAssertEqual(c.modelGroups.count, 3)
    }

    func testMissingGroupStrategyMeansFallbackAndKeepsTheGroup() throws {
        let c = try decode(editing("modelGroups") { $0["strategy"] = nil })
        XCTAssertEqual(c.modelGroups.map(\.name), ["B01X-G-CODEX", "B01X-G-SAME", "B01X-G-EMPTY"])
        XCTAssertEqual(c.modelGroups.map(\.strategy), [.fallback, .fallback, .fallback])
    }

    func testMissingGroupMembersMeansEmptyAndKeepsTheGroup() throws {
        let c = try decode(editing("modelGroups") { $0["memberEntryIds"] = nil })
        XCTAssertEqual(c.modelGroups.count, 3)
        XCTAssertTrue(c.modelGroups.allSatisfy { $0.memberEntryIds.isEmpty })
    }

    func testMissingTopLevelListsMeanEmpty() throws {
        var doc = try fullDoc()
        doc["instances"] = nil
        doc["modelEntries"] = nil
        doc["modelGroups"] = nil
        let c = try decode(doc)
        XCTAssertTrue(c.instances.isEmpty)
        XCTAssertTrue(c.modelEntries.isEmpty)
        XCTAssertTrue(c.modelGroups.isEmpty)
        XCTAssertEqual(c.sessionBindings.count, 2)
    }

    /// Android names iOS's `limited` "default".
    func testAndroidDefaultFallbackStrategyIsLimited() throws {
        let c = try decode(editing("modelGroups") { $0["fallbackStrategy"] = "default" })
        XCTAssertEqual(c.modelGroups.map(\.fallbackStrategy), [.limited, .limited, .limited])
        // iOS keeps writing its own name for it.
        let out = String(decoding: try Self.backupEncoder().encode(c), as: UTF8.self)
        XCTAssertFalse(out.contains("\"default\""))
    }

    // MARK: - Wrong types are not relaxed

    func testWrongTypeIsEnabledStillFails() throws {
        let doc = try editing("instances") { $0["isEnabled"] = "yes" }
        XCTAssertThrowsError(try decode(doc)) { error in
            guard case DecodingError.typeMismatch = error else { return XCTFail("\(error)") }
        }
    }

    func testWrongTypeIsHiddenStillFails() throws {
        let doc = try editing("modelEntries") { $0["isHidden"] = 1 }
        XCTAssertThrowsError(try decode(doc))
    }

    func testMissingGroupIdOrNameStillDropsOnlyThatGroup() throws {
        var doc = try fullDoc()
        var groups = try XCTUnwrap(doc["modelGroups"] as? [[String: Any]])
        groups[1]["name"] = nil
        doc["modelGroups"] = groups
        XCTAssertEqual(try decode(doc).modelGroups.map(\.name), ["B01X-G-CODEX", "B01X-G-EMPTY"])
    }

    func testUnknownGroupStrategyStillDropsOnlyThatGroup() throws {
        var doc = try fullDoc()
        var groups = try XCTUnwrap(doc["modelGroups"] as? [[String: Any]])
        groups[0]["strategy"] = "roundRobin"
        groups[2]["fallbackStrategy"] = "sometimes"
        doc["modelGroups"] = groups
        XCTAssertEqual(try decode(doc).modelGroups.map(\.name), ["B01X-G-SAME"])
    }
}
