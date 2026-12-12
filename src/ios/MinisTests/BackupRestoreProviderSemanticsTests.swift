import XCTest
@testable import Minis

/// [T-b01-restore-merge] Restore semantics for the provider configuration and
/// provider credentials (owner decision 2026-10-15, the
/// same scenarios run on Android).
///
/// Reported: after restoring a backup on iOS the providers came back but the
/// model list, each model's parameters and the groups did not; a same-named
/// group was not replaced; iOS and Android disagreed. Root cause: iOS 17+
/// restored through the iCloud sync merger (which ignores non-custom entries
/// and compares userModifiedAt) after renaming same-named groups "X (from
/// backup)"; iOS 16 ran a local-wins merge.
///
/// Scenarios (spec letters):
///   (a) empty device → every backup entry back, overrides / isHidden intact,
///       non-custom entries included
///   (b) same entry with other parameters → the backup's
///   (c) same-id group → the backup's fields and order, local extras appended
///   (d) same-name group under another id → one group under THIS device's
///       id (owner decision, same as Android) with the backup's content; what
///       the backup carries that names its id is rewritten onto the local id
///   (e) agent-loop lists are unions
///   (f) tombstones: the package clears its ids' tombstones and applies none
///   (g) local-only items survive
///   (h) credentials: API key → backup; valid OAuth → kept; OAuth needing
///       re-login → backup; nothing local → backup
final class BackupRestoreProviderSemanticsTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    // MARK: - Fixtures

    private func instance(_ id: String, label: String? = nil, baseURL: String? = nil) -> ProviderInstance {
        var i = ProviderInstance(id: id, label: label ?? "P-\(id)", providerType: .openAI, credentialType: .apiKey,
                                 createdAt: Date(timeIntervalSince1970: 1_000_000))
        i.customBaseURL = baseURL
        return i
    }

    private func entry(_ inst: String, _ model: String, context: Int? = nil, name: String? = nil,
                       hidden: Bool = false, custom: Bool = false, modified: Date? = nil) -> ModelEntry {
        ModelEntry(providerInstanceId: inst,
                   model: LLMModel(id: model, displayName: model, provider: "OpenAI"),
                   overrides: ModelOverrides(displayName: name, contextWindow: context),
                   isCustom: custom, isHidden: hidden, userModifiedAt: modified)
    }

    private func group(_ id: String, _ name: String, _ members: [String], thinking: ThinkingLevel? = nil,
                       limit: Int? = nil, strategy: RoutingStrategy = .fallback) -> ModelGroup {
        ModelGroup(id: id, name: name, memberEntryIds: members, strategy: strategy,
                   defaultThinkingLevel: thinking, contextLimitTokens: limit)
    }

    private func config(_ instances: [ProviderInstance] = [], _ entries: [ModelEntry] = [], _ groups: [ModelGroup] = [],
                        defaultPrimary: String? = nil, defaultSub: String? = nil,
                        bindings: [String: SessionModelBinding] = [:],
                        loopEntries: [String] = [], loopGroups: [String] = []) -> ProviderConfig {
        ProviderConfig(instances: instances, modelEntries: entries, modelGroups: groups,
                       defaultPrimaryGroupId: defaultPrimary, defaultSubGroupId: defaultSub,
                       sessionBindings: bindings, agentLoopModelEntryIds: loopEntries, agentLoopGroupIds: loopGroups)
    }

    private func merge(_ local: ProviderConfig, _ backup: ProviderConfig) -> BackupProviderMerge.Outcome {
        BackupProviderMerge.merge(local: local, backup: backup, now: now)
    }

    // MARK: - (a) empty device

    func testA_emptyDeviceGetsEveryEntryIncludingNonCustom() {
        let backup = config([instance("A")],
                            [entry("A", "m1"),                                  // plain API entry
                             entry("A", "m2", context: 800_000, name: "Big"),   // edited
                             entry("A", "m3", hidden: true),                    // hidden
                             entry("A", "m4", custom: true)],                   // custom
                            [group("G", "Work", ["A/m1", "A/m2"])])
        let out = merge(config(), backup)
        XCTAssertEqual(out.config.modelEntries.count, backup.modelEntries.count)
        XCTAssertEqual(Set(out.config.modelEntries.map(\.id)), Set(backup.modelEntries.map(\.id)),
                       "non-custom entries must come back too")
        for be in backup.modelEntries {
            let e = out.config.modelEntries.first { $0.id == be.id }
            XCTAssertEqual(e?.overrides, be.overrides, be.id)
            XCTAssertEqual(e?.isHidden, be.isHidden, be.id)
        }
        XCTAssertEqual(out.config.modelGroups.map(\.memberEntryIds), [["A/m1", "A/m2"]])
        XCTAssertEqual(out.entriesAdded, 4)
    }

    // MARK: - (b) same entry, other parameters

    func testB_sameEntryTakesTheBackupsParametersWhateverTheTimestamps() {
        // Local edited LATER than the backup: the timestamp must not matter.
        let local = config([instance("A")], [entry("A", "m1", context: 1_000, name: "Local", hidden: false,
                                                   modified: Date(timeIntervalSince1970: 1_900_000_000))])
        let backup = config([instance("A")], [entry("A", "m1", context: 900_000, name: "Backup", hidden: true,
                                                    modified: nil)])
        let out = merge(local, backup)
        let e = out.config.modelEntries.first { $0.id == "A/m1" }
        XCTAssertEqual(out.config.modelEntries.count, 1)
        XCTAssertEqual(e?.overrides.contextWindow, 900_000)
        XCTAssertEqual(e?.overrides.displayName, "Backup")
        XCTAssertEqual(e?.isHidden, true)
        XCTAssertEqual(e?.userModifiedAt, now, "stamped as a local edit so peers take it")
        XCTAssertEqual(out.entriesUpdated, 1)
    }

    func testB_identicalEntryIsNotRestamped() {
        let stamp = Date(timeIntervalSince1970: 1_500_000_000)
        let e = entry("A", "m1", context: 5, modified: stamp)
        let out = merge(config([instance("A")], [e]), config([instance("A")], [e]))
        XCTAssertEqual(out.config.modelEntries.first?.userModifiedAt, stamp)
        XCTAssertEqual(out.entriesUpdated, 0)
    }

    func testB_instanceContentTakesTheBackup() {
        let out = merge(config([instance("A", label: "Mine", baseURL: "https://local")]),
                        config([instance("A", label: "Theirs", baseURL: "https://backup")]))
        XCTAssertEqual(out.config.instances.first?.label, "Theirs")
        XCTAssertEqual(out.config.instances.first?.customBaseURL, "https://backup")
        XCTAssertEqual(out.instancesChanged, ["A"])
    }

    // MARK: - (c) same-id group

    func testC_sameIdGroupTakesTheBackupFieldsAndOrderWithLocalExtrasAppended() {
        let local = config([], [], [group("G", "Old name", ["x", "b", "a"], thinking: .low, limit: 100)])
        let backup = config([], [], [group("G", "Work", ["a", "b"], thinking: .high, limit: 800_000,
                                           strategy: .loadBalance)])
        let g = merge(local, backup).config.modelGroups.first
        XCTAssertEqual(g?.name, "Work")
        XCTAssertEqual(g?.defaultThinkingLevel, .high)
        XCTAssertEqual(g?.contextLimitTokens, 800_000)
        XCTAssertEqual(g?.strategy, .loadBalance)
        XCTAssertEqual(g?.memberEntryIds, ["a", "b", "x"], "backup order first, local-only member after")
    }

    func testC_restoredMemberIsNotLeftMarkedRemoved() {
        var bg = group("G", "Work", ["a"])
        bg.removedMembers = ["a": Date(timeIntervalSince1970: 10)]
        bg.addedMembers = ["a": Date(timeIntervalSince1970: 5)]
        let g = merge(config(), config([], [], [bg])).config.modelGroups.first
        XCTAssertEqual(g?.memberEntryIds, ["a"])
        XCTAssertGreaterThanOrEqual(g?.addedMembers["a"] ?? .distantPast, g?.removedMembers["a"] ?? .distantFuture)
    }

    // MARK: - (d) same name, other id

    func testD_sameNameGroupKeepsTheLocalIdWithTheBackupsContent() {
        let localGroup = group("L", "Work", ["x", "a"], thinking: .low)
        let other = group("K", "Keep", ["k"])
        let bind = SessionModelBinding(sessionId: "s1", primarySource: .group(groupId: "L", resolvedEntryId: "x"),
                                       subModelSource: .group(groupId: "L", resolvedEntryId: "a"))
        let untouched = SessionModelBinding(sessionId: "s2", primarySource: .group(groupId: "K", resolvedEntryId: "k"))
        var local = config([], [], [localGroup, other], defaultPrimary: "L", defaultSub: "L",
                           bindings: ["s1": bind, "s2": untouched], loopGroups: ["L", "K"])
        local.voiceInputGroupId = "L"
        local.voiceOutputGroupId = "L"
        local.visionGroupId = "L"
        // The backup's own pointers name its id; they are per-device and not
        // adopted, but its agent-loop list is, and must follow the local id.
        let backup = config([], [], [group("B", "Work", ["a", "b"], thinking: .high, limit: 64_000,
                                           strategy: .loadBalance)],
                            defaultPrimary: "B", loopGroups: ["B"])

        let out = merge(local, backup)
        let work = out.config.modelGroups.filter { $0.name == "Work" }
        XCTAssertEqual(work.count, 1, "no second group of the same name")
        XCTAssertEqual(work.first?.id, "L", "this device's id is kept")
        XCTAssertEqual(work.first?.defaultThinkingLevel, .high, "the backup's content")
        XCTAssertEqual(work.first?.contextLimitTokens, 64_000)
        XCTAssertEqual(work.first?.strategy, .loadBalance)
        XCTAssertEqual(work.first?.memberEntryIds, ["a", "b", "x"], "backup order first, local-only member after")
        XCTAssertNil(out.config.modelGroups.first { $0.id == "B" })
        XCTAssertEqual(out.groupIdRewrites, ["B": "L"], "backup id -> the local id it merged into")
        XCTAssertFalse(out.config.modelGroups.contains { $0.name.contains("(from backup)") })

        // This device's references already name L and stay as they are.
        XCTAssertEqual(out.config.defaultPrimaryGroupId, "L")
        XCTAssertEqual(out.config.defaultSubGroupId, "L")
        XCTAssertEqual(out.config.voiceInputGroupId, "L")
        XCTAssertEqual(out.config.voiceOutputGroupId, "L")
        XCTAssertEqual(out.config.visionGroupId, "L")
        XCTAssertEqual(out.config.sessionBindings, ["s1": bind, "s2": untouched])
        // The backup's reference is rewritten onto the local id.
        XCTAssertEqual(out.config.agentLoopGroupIds, ["L", "K"])
        // Neither id is tombstoned: L is live, and B was never on this device -
        // a tombstone for it would travel to the peer that still uses it.
        XCTAssertFalse(out.config.deletedModelGroups.contains { $0.id == "L" })
        XCTAssertFalse(out.config.deletedModelGroups.contains { $0.id == "B" })
    }

    func testD_mergedGroupDiffersFromTheBackupsOnlyInItsId() throws {
        // The merge copies the backup group's fields onto the local group one
        // by one (ModelGroup.id is a let); a field added later and not copied
        // would silently keep the local value. Compare every stored property.
        var bg = group("B", "Work", ["a"], thinking: .high, limit: 64_000, strategy: .loadBalance)
        bg.fallbackStrategy = .always
        bg.lastContextLimitTokens = 32_000
        bg.addedMembers = ["a": now]
        bg.removedMembers = ["z": Date(timeIntervalSince1970: 1)]
        var lg = group("L", "Work", [], thinking: .low, limit: 1)
        lg.lastContextLimitTokens = 2
        let merged = try XCTUnwrap(merge(config([], [], [lg]), config([], [], [bg])).config.modelGroups.first)
        XCTAssertEqual(merged.id, "L")
        let got = Mirror(reflecting: merged).children.map { $0 }
        let want = Mirror(reflecting: bg).children.map { $0 }
        XCTAssertEqual(got.count, want.count)
        for (g, w) in zip(got, want) where w.label != "id" {
            XCTAssertEqual(String(describing: g.value), String(describing: w.value), w.label ?? "?")
        }
    }

    func testD_backupSubAgentsFollowTheLocalId() {
        let out = merge(config([], [], [group("L", "Work", [])]), config([], [], [group("B", "Work", [])]))
        func rec(_ id: String, _ gid: String?) -> BackupSubAgentRecord {
            BackupSubAgentRecord(id: id, name: id, subAgentDescription: "", instructions: "", modelGroupId: gid,
                                 thinkingLevelOverride: nil, sortOrder: 0, updatedAt: now)
        }
        let rewritten = BackupProviderMerge.rewriteSubAgents([rec("a1", "B"), rec("a2", "K"), rec("a3", nil)],
                                                             out.groupIdRewrites)
        XCTAssertEqual(rewritten.map(\.modelGroupId), ["L", "K", nil])
    }

    func testD_aTombstoneOfTheMergedAwayBackupIdIsKept() {
        // The backup's id is not restored (its content lands on L), so a
        // deletion this device recorded for it stays in force.
        var local = config([], [], [group("L", "Work", [])])
        local.deletedModelGroups = [.init(id: "B", deletedAt: now)]
        let out = merge(local, config([], [], [group("B", "Work", ["a"])]))
        XCTAssertEqual(out.config.modelGroups.map(\.id), ["L"])
        XCTAssertEqual(out.config.deletedModelGroups.map(\.id), ["B"])
    }

    func testD_oneBackupGroupMergesIntoOneLocalGroup() {
        // Two local groups already share the name: the first takes the
        // backup's content, the second is left alone (same rule as Android).
        let local = config([], [], [group("L1", "Work", ["x"]), group("L2", "Work", ["y"])])
        let out = merge(local, config([], [], [group("B", "Work", ["a"])]))
        XCTAssertEqual(out.config.modelGroups.map(\.id), ["L1", "L2"])
        XCTAssertEqual(out.config.modelGroups.map(\.memberEntryIds), [["a", "x"], ["y"]])
        XCTAssertEqual(out.groupIdRewrites, ["B": "L1"])
    }

    func testD_aGroupTheBackupCarriesUnderItsOwnIdIsNotFolded() {
        // Two backup groups, one per id: a local group sharing a NAME with one
        // but carried by the backup under its own id stays itself.
        let local = config([], [], [group("A", "Work", ["a"])])
        let backup = config([], [], [group("B", "Work", ["b"]), group("A", "Work", ["a2"])])
        let out = merge(local, backup)
        XCTAssertEqual(Set(out.config.modelGroups.map(\.id)), ["A", "B"])
        XCTAssertTrue(out.groupIdRewrites.isEmpty)
    }

    // MARK: - (e) agent loop

    func testE_agentLoopListsAreUnions() {
        let out = merge(config(loopEntries: ["e1", "e2"], loopGroups: ["g1"]),
                        config(loopEntries: ["e2", "e3"], loopGroups: ["g2", "g1"]))
        XCTAssertEqual(out.config.agentLoopModelEntryIds, ["e1", "e2", "e3"])
        XCTAssertEqual(out.config.agentLoopGroupIds, ["g1", "g2"])
    }

    // MARK: - (f) tombstones

    func testF_packageClearsItsTombstonesAndAppliesNone() {
        var local = config([], [], [])
        local.deletedModelGroups = [.init(id: "G", deletedAt: now), .init(id: "X", deletedAt: now)]
        local.deletedInstances = [.init(id: "A", deletedAt: now)]
        local.deletedModelEntries = [.init(id: "A/m1", deletedAt: now)]
        var backup = config([instance("A")], [entry("A", "m1")], [group("G", "Work", ["A/m1"])])
        backup.deletedModelGroups = [.init(id: "Z", deletedAt: now)]
        let out = merge(local, backup)
        XCTAssertEqual(out.config.deletedModelGroups.map(\.id), ["X"], "G cleared, X kept, the package's Z not applied")
        XCTAssertTrue(out.config.deletedInstances.isEmpty)
        XCTAssertTrue(out.config.deletedModelEntries.isEmpty)
        XCTAssertEqual(out.config.modelGroups.map(\.id), ["G"], "a deleted group comes back")
        XCTAssertEqual(out.config.modelEntries.map(\.id), ["A/m1"])
    }

    // MARK: - (g) local-only items

    func testG_localOnlyItemsSurviveAndOrderIsBackupFirst() {
        let local = config([instance("L1"), instance("A")], [entry("L1", "x"), entry("A", "m1")],
                           [group("LG", "Mine", ["L1/x"]), group("G", "Work", [])])
        let backup = config([instance("A"), instance("B")], [entry("A", "m1"), entry("B", "m2")],
                            [group("G", "Work", ["A/m1"]), group("H", "Other", ["B/m2"])])
        let out = merge(local, backup)
        XCTAssertEqual(out.config.instances.map(\.id), ["A", "B", "L1"])
        XCTAssertEqual(Set(out.config.modelEntries.map(\.id)), ["L1/x", "A/m1", "B/m2"])
        XCTAssertEqual(out.config.modelGroups.map(\.id), ["G", "H", "LG"])
    }

    func testG_perDevicePointersStayLocal() {
        let out = merge(config(defaultPrimary: "mine", defaultSub: "mine2"),
                        config(defaultPrimary: "theirs", defaultSub: "theirs2"))
        XCTAssertEqual(out.config.defaultPrimaryGroupId, "mine")
        XCTAssertEqual(out.config.defaultSubGroupId, "mine2")
    }

    // MARK: - Restore counts ([T-b01-restore-counts], same rule as Android)

    /// The providers package as the restore reads it: written by the exporter's
    /// encoder (`BackupJSONFile`, ISO-8601, whole seconds) and decoded by
    /// `importProviders` (ISO-8601).
    private func viaPackage(_ c: ProviderConfig) throws -> ProviderConfig {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(ProviderConfig.self, from: enc.encode(c))
    }

    private func counts(_ out: BackupProviderMerge.Outcome, _ backup: ProviderConfig,
                        credentials: Set<String> = []) -> BackupProviderMerge.RestoreCounts {
        BackupProviderMerge.counts(out, packageInstanceIds: backup.instances.map(\.id), credentialsWritten: credentials)
    }

    /// A device whose dates carry fractions of a second, as Date() makes them.
    private func fractionalLocal() -> ProviderConfig {
        var a = ProviderInstance(id: "A", label: "P-A", providerType: .openAI, credentialType: .apiKey,
                                 createdAt: Date(timeIntervalSince1970: 1_791_515_828.679161))
        a.customBaseURL = "https://a"
        let b = ProviderInstance(id: "B", label: "P-B", providerType: .openAI, credentialType: .apiKey,
                                 createdAt: Date(timeIntervalSince1970: 1_791_371_755.182107))
        var g = group("G", "Work", ["A/m1", "B/m2"])
        g.addedMembers = ["A/m1": Date(timeIntervalSince1970: 1_791_500_000.25),
                          "B/m2": Date(timeIntervalSince1970: 1_791_500_001.75)]
        g.removedMembers = ["A/gone": Date(timeIntervalSince1970: 1_791_500_002.5)]
        return config([a, b], [entry("A", "m1", context: 1_000, name: "One",
                                     modified: Date(timeIntervalSince1970: 1_791_500_003.9)),
                               entry("B", "m2")], [g])
    }

    func testCounts_identicalPackageIsAllUpToDate() throws {
        // 93cad55ae: restoring onto the device that made the package must not
        // read "Updated N".
        let local = config([instance("A"), instance("B")], [entry("A", "m1", context: 5), entry("B", "m2")],
                           [group("G", "Work", ["A/m1", "B/m2"])])
        let out = merge(local, local)
        let c = counts(out, local)
        XCTAssertEqual(c, .init(imported: 0, updated: 0, skipped: 2))
    }

    func testCounts_packageDatesCutToWholeSecondsAreStillUpToDate() throws {
        // vphone B01 follow-up 4b: the package's dates are whole seconds, the
        // device's are not, and every instance with a fraction in createdAt
        // was counted "updated" - then written back truncated.
        let local = fractionalLocal()
        let backup = try viaPackage(local)
        XCTAssertNotEqual(backup.instances[0].createdAt, local.instances[0].createdAt,
                          "precondition: the package really loses the fraction")
        let out = merge(local, backup)
        XCTAssertEqual(counts(out, backup), .init(imported: 0, updated: 0, skipped: 2))
        XCTAssertTrue(out.instancesChanged.isEmpty)
        XCTAssertEqual(out.groupsChanged, 0)
        XCTAssertEqual(out.entriesUpdated, 0)
        XCTAssertEqual(out.config.instances.map(\.createdAt), local.instances.map(\.createdAt),
                       "this device's createdAt is kept, not the truncated copy")
    }

    func testCounts_mergedInstanceTakesEveryBackupFieldButCreatedAt() throws {
        // createdAt is a `let`, so the merge rebuilds the instance field by
        // field; a field added later and not copied would keep the local value.
        var bi = ProviderInstance(id: "A", label: "Theirs", providerType: .openAI, credentialType: .apiKey,
                                  isEnabled: false, createdAt: Date(timeIntervalSince1970: 100),
                                  customBaseURL: "https://b", appendV1Suffix: false,
                                  imageEndpointMode: .chatCompletions, imageEndpointResolved: .chatCompletions,
                                  customUserAgent: "UA", azureMode: true)
        bi.unknownProviderTypeRaw = nil
        let li = ProviderInstance(id: "A", label: "Mine", providerType: .openAI, credentialType: .apiKey,
                                  createdAt: Date(timeIntervalSince1970: 200.5))
        let merged = try XCTUnwrap(merge(config([li]), config([bi])).config.instances.first)
        XCTAssertEqual(merged.createdAt, li.createdAt)
        let got = Mirror(reflecting: merged).children.map { $0 }
        let want = Mirror(reflecting: bi).children.map { $0 }
        XCTAssertEqual(got.count, want.count)
        for (g, w) in zip(got, want) where w.label != "createdAt" {
            XCTAssertEqual(String(describing: g.value), String(describing: w.value), w.label ?? "?")
        }
    }

    func testCounts_changedInstanceIsUpdatedOnce() {
        // Its own fields AND two of its entries changed: still one provider.
        let local = config([instance("A", label: "Mine"), instance("B")],
                           [entry("A", "m1", context: 1), entry("A", "m2", context: 2), entry("B", "m3")])
        let backup = config([instance("A", label: "Theirs"), instance("B")],
                            [entry("A", "m1", context: 10), entry("A", "m2", context: 20), entry("B", "m3")])
        XCTAssertEqual(counts(merge(local, backup), backup), .init(imported: 0, updated: 1, skipped: 1))
    }

    func testCounts_aModelParameterAloneMakesItsProviderUpdated() {
        let local = config([instance("A")], [entry("A", "m1", name: "Old")])
        let backup = config([instance("A")], [entry("A", "m1", name: "New")])
        XCTAssertEqual(counts(merge(local, backup), backup), .init(imported: 0, updated: 1, skipped: 0))
    }

    func testCounts_aModelTheDeviceLackedMakesItsProviderUpdated() {
        let local = config([instance("A")], [entry("A", "m1")])
        let backup = config([instance("A")], [entry("A", "m1"), entry("A", "m2")])
        XCTAssertEqual(counts(merge(local, backup), backup), .init(imported: 0, updated: 1, skipped: 0))
    }

    func testCounts_aCredentialWrittenMakesItsProviderUpdated() {
        let local = config([instance("A"), instance("B")])
        let out = merge(local, local)
        XCTAssertEqual(counts(out, local, credentials: ["B"]), .init(imported: 0, updated: 1, skipped: 1))
        // A credential for a provider the package does not carry is not counted.
        XCTAssertEqual(counts(out, config([instance("A")]), credentials: ["B"]),
                       .init(imported: 0, updated: 0, skipped: 1))
    }

    func testCounts_newProviderIsImportedNotAlsoUpdated() {
        // Its entries and credential are part of arriving, not an update.
        let local = config([instance("A")], [entry("A", "m1")])
        let backup = config([instance("A"), instance("N")], [entry("A", "m1"), entry("N", "x")])
        XCTAssertEqual(counts(merge(local, backup), backup, credentials: ["N"]),
                       .init(imported: 1, updated: 0, skipped: 1))
    }

    func testCounts_groups() {
        // Restored group → imported; changed same-id group → updated; a
        // same-name merge → updated even when the content matched; an
        // unchanged group is not counted at all.
        let local = config([instance("A")], [entry("A", "m1")],
                           [group("S", "Same", ["A/m1"]), group("C", "Changed", ["A/m1"]),
                            group("L", "Twin", ["A/m1"])])
        let backup = config([instance("A")], [entry("A", "m1")],
                            [group("S", "Same", ["A/m1"]), group("C", "Changed", ["A/m1"], thinking: .high),
                             group("B", "Twin", ["A/m1"]), group("N", "New", ["A/m1"])])
        let out = merge(local, backup)
        XCTAssertEqual(out.groupsAdded, 1)
        XCTAssertEqual(out.groupsChanged, 2)
        XCTAssertEqual(counts(out, backup), .init(imported: 1, updated: 2, skipped: 1))
    }

    func testCounts_restoredDeletedGroupIsImported() {
        // The Android device case: a deleted group, a model name and a key
        // came back and the page said "Up to date 27".
        let local = config([instance("A")], [entry("A", "m1", name: "Renamed")])
        let backup = config([instance("A")], [entry("A", "m1", name: "Original")], [group("G", "Gone", ["A/m1"])])
        XCTAssertEqual(counts(merge(local, backup), backup, credentials: ["A"]),
                       .init(imported: 1, updated: 1, skipped: 0))
    }

    // MARK: - (h) credentials

    private typealias Policy = BackupCredentialPolicy
    private let tokenOld = Data("local-token".utf8)
    private let tokenNew = Data("backup-token".utf8)

    func testH_apiKeyClassTakesTheBackup() {
        let plan = Policy.plan(local: .init(apiKey: "local-key", manualOAuthToken: "local-manual", oauthNeedsReauth: false),
                               backup: .init(apiKey: "backup-key", manualOAuthToken: "backup-manual"))
        XCTAssertEqual(plan.apiKey, "backup-key")
        XCTAssertEqual(plan.manualOAuthToken, "backup-manual")
    }

    func testH_identicalApiKeyIsNotRewritten() {
        let plan = Policy.plan(local: .init(apiKey: "k", oauthNeedsReauth: false), backup: .init(apiKey: "k"))
        XCTAssertNil(plan.apiKey)
        XCTAssertTrue(plan.keptLocal)
    }

    func testH_validOAuthLoginIsKeptWhole() {
        let plan = Policy.plan(local: .init(oauthToken: tokenOld, oauthEmail: "me@local", oauthGcpProject: nil,
                                            oauthNeedsReauth: false),
                               backup: .init(oauthToken: tokenNew, oauthEmail: "me@backup", oauthGcpProject: "proj"))
        XCTAssertNil(plan.oauthToken)
        XCTAssertNil(plan.oauthEmail, "the email belongs to the kept login")
        XCTAssertEqual(plan.oauthGcpProject, "proj", "a field this device lacks is filled")
        XCTAssertTrue(plan.keptLocalOAuth)
    }

    func testH_oauthNeedingReloginTakesTheBackup() {
        let plan = Policy.plan(local: .init(oauthToken: tokenOld, oauthEmail: "me@local", oauthNeedsReauth: true),
                               backup: .init(oauthToken: tokenNew, oauthEmail: "me@backup"))
        XCTAssertEqual(plan.oauthToken, tokenNew)
        XCTAssertEqual(plan.oauthEmail, "me@backup")
        XCTAssertFalse(plan.keptLocalOAuth)
    }

    func testH_nothingLocalTakesTheBackup() {
        let plan = Policy.plan(local: .init(oauthNeedsReauth: false),
                               backup: .init(apiKey: "k", oauthToken: tokenNew, oauthEmail: "e", oauthGcpProject: "p"))
        XCTAssertEqual(plan, .init(apiKey: "k", oauthToken: tokenNew, oauthEmail: "e", oauthGcpProject: "p"))
        XCTAssertTrue(plan.wroteAny)
    }

    func testH_backupWithoutCredentialsWritesNothing() {
        let plan = Policy.plan(local: .init(apiKey: "k", oauthToken: tokenOld, oauthNeedsReauth: true), backup: .init())
        XCTAssertFalse(plan.wroteAny)
    }
}
