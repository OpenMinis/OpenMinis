// [T-b01-restore-merge] Source guards for the restore-only provider merge.
// The merge rules themselves run in the XCTest
// BackupRestoreProviderSemanticsTests against the shipping functions; this
// script checks the wiring a unit test cannot see:
//   (i)  the restore no longer goes through the iCloud sync merger
//        (mergeProviderConfigForRestore) or renames groups
//        (disambiguateGroupNames), on iOS 16 and 17+ alike;
//   (f)  the restore still clears tombstones of what the package carries and
//        emits per-record v3 upserts (4fd6c74d0 kept);
//   (d)  a same-name group keeps this device's id: the package's sub-agent
//        definitions and agent-loop list follow it, nothing local is
//        rewritten and no tombstone is written;
//   (h)  credentials go through BackupCredentialPolicy, with this device's
//        state (incl. needs-re-login) read before anything is written;
//   the sync merger's own semantics are untouched, and the restore page copy
//   says what the restore does now.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift BackupRestoreSemanticsGuardTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return "" }
    return String(s[r1.upperBound..<r2.lowerBound])
}

let importer = source("Agent/Backup/BackupImporter+Categories.swift")
let secrets = source("Agent/Backup/BackupSecretsImporter.swift")
let engine = source("Agent/Sync/CloudSyncEngine.swift")
let view = source("Views/Settings/BackupRestoreView.swift")
let subAgents = source("Providers/SubAgentStore.swift")
let strings = source("Localizable.xcstrings")

let importProviders = between(importer, "private func importProviders(root: URL)", "/// [T-subagent-own-store] Merge restored sub agents into SubAgentStore.")
let forBackup = between(importer, "static func mergeProviderConfigForBackup(", "/// [T-subagent-own-store] Merge restored sub agents into SubAgentStore.")
let mergeRules = between(importer, "// BEGIN BackupProviderMerge", "// END BackupProviderMerge")

print("(i) The restore has its own merge")
check("importProviders located", !importProviders.isEmpty)
check("importProviders calls mergeProviderConfigForBackup",
      importProviders.contains("Self.mergeProviderConfigForBackup(config)"))
check("importProviders no longer calls disambiguateGroupNames", !importProviders.contains("disambiguateGroupNames("))
check("importProviders no longer calls the sync merger mergeProviderConfigForRestore",
      !importProviders.contains("mergeProviderConfigForRestore("))
check("importProviders no longer calls mergeProviderConfigFallback", !importProviders.contains("mergeProviderConfigFallback("))
check("no iOS 16 / 17 fork left in the restore", !importProviders.contains("#available(iOS 17.0, *)"))
check("the restore merge never calls the sync merger either",
      !forBackup.isEmpty && !forBackup.contains("mergeProviderConfigBody") && !forBackup.contains("CloudSyncEngine"))

print("\n(f) 4fd6c74d0 kept: tombstones and per-record v3 upserts")
check("tombstones of the package's instances are cleared",
      mergeRules.contains("out.deletedInstances = ProviderConfigTombstone.survivingRestore(\n            local.deletedInstances, restoring: Set(backup.instances.map(\\.id)))"))
check("…of its entries", mergeRules.contains("out.deletedModelEntries = ProviderConfigTombstone.survivingRestore(\n            local.deletedModelEntries, restoring: Set(backup.modelEntries.map(\\.id)))"))
check("…of its groups", mergeRules.contains("out.deletedModelGroups = ProviderConfigTombstone.survivingRestore(\n            local.deletedModelGroups, restoring: backupGroupIds.subtracting(rewrites.keys))"))
check("the package's own tombstones are never applied", !mergeRules.contains("backup.deleted"))
check("per-record v3 upserts against the pre-restore config",
      forBackup.contains("let prior = store.config") && forBackup.contains("await store.markRestoredRecordsDirty(prior: prior)"))
check("applied through the normal save path", forBackup.contains("store.applyConfig(outcome.config, orderReason: \"restore-merge\")"))

print("\n(a/b) every entry, backup's parameters")
check("no isUserModified filter in the restore merge", !mergeRules.contains("isUserModified"))
check("no userModifiedAt comparison in the restore merge",
      !mergeRules.contains("userModifiedAt <") && !mergeRules.contains("userModifiedAt >") && !mergeRules.contains("Stamp <="))

print("\n(d) a same-name group keeps this device's id; what the backup carries follows it")
check("the merge maps the backup's id onto the local one",
      mergeRules.contains("rewrites[bg.id] = byName.id"))
check("this device's sub agents are not rewritten (their ids are kept)",
      !importProviders.contains("SubAgentStore.shared.rewriteModelGroups(") && !subAgents.contains("func rewriteModelGroups("))
let rewriteAt = importProviders.range(of: "BackupProviderMerge.rewriteSubAgents(")
let agentsAt = importProviders.range(of: "Self.importSubAgents(agents)")
check("the package's sub agents are rewritten after the merge, before they are merged in",
      rewriteAt != nil && agentsAt != nil && rewriteAt!.lowerBound < agentsAt!.lowerBound)
check("the backup's agent-loop group ids are rewritten",
      mergeRules.contains("backup.agentLoopGroupIds.map { rewrites[$0] ?? $0 }"))
check("no tombstone is written for a merged id",
      !mergeRules.contains("out.deletedModelGroups.append("))
check("a merged-away backup id's local tombstone is not cleared",
      mergeRules.contains("restoring: backupGroupIds.subtracting(rewrites.keys)"))

print("\n(h) credentials")
let loop = between(secrets, "for p in secrets.providers {", "let env = restoreEnvVarValues(secrets.envVars)")
let reauthRead = loop.range(of: "oauthNeedsReauth: ProviderKeychainHelper.oauthNeedsReauth(instanceId: id)")
let firstWrite = loop.range(of: "ProviderKeychainHelper.save")
check("decided by BackupCredentialPolicy.plan", loop.contains("BackupCredentialPolicy.plan(local: local, backup: incoming)"))
check("needs-re-login is the existing ProviderKeychainHelper.oauthNeedsReauth, read before any write",
      reauthRead != nil && firstWrite != nil && reauthRead!.lowerBound < firstWrite!.lowerBound)
check("the old keep-if-present gate for API keys is gone",
      !loop.contains("if ProviderKeychainHelper.loadAPIKey(instanceId: p.instanceId) == nil {"))

print("\n[T-b01-restore-counts] The completion counts say what really changed")
let countsAt = importProviders.range(of: "BackupProviderMerge.counts(outcome,")
let credsAt = importProviders.range(of: "BackupSecretsImporter.restore(from: root)")
check("providers counts come from BackupProviderMerge.counts", countsAt != nil)
check("…after the credentials restore, so a written key counts",
      countsAt != nil && credsAt != nil && credsAt!.lowerBound < countsAt!.lowerBound)
check("…with the instances whose credential was written",
      importProviders.contains("credentialsWritten: creds?.providerIdsWritten ?? []"))
check("the old 'every present instance is skipped' arithmetic is gone",
      !importProviders.contains("max(0, after - before)") && !importProviders.contains("config.instances.count - report.imported - report.updated"))
check("the secrets restore names the instances it wrote", secrets.contains("result.providerIdsWritten.insert(id)"))
check("the merge keeps this device's createdAt (the package's is whole seconds)",
      mergeRules.contains("createdAt: li.createdAt"))
check("the completion page labels are unchanged",
      view.contains("LabeledContent(\"Restored\", value: \"\\(r.totalImported)\")")
      && view.contains("LabeledContent(\"Already up to date\", value: \"\\(r.totalSkipped)\")"))

print("\nSync merger untouched (it still serves iCloud sync)")
let body = between(engine, "private static func mergeProviderConfigBody(", "private static func mergeTombstones(")
check("sync merge still only consumes user-modified entries", body.contains("guard re.isUserModified else {"))
check("sync merge still compares userModifiedAt", body.contains("remoteStamp <= localStamp"))
check("mergeProviderConfigForRestore still exists", engine.contains("static func mergeProviderConfigForRestore(_ remote: ProviderConfig) async"))

print("\nRestore page copy")
check("old confirmation text gone from the view",
      !view.contains("Nothing is deleted, and anything you've changed more recently is kept."))
check("old footer text gone from the view",
      !view.contains("Merge: items are matched by id. Existing items are only replaced when the backup's copy is newer. Nothing is deleted."))
check("new copy says: backup's settings, older backup can overwrite incl. API keys, local-only kept",
      view.contains("take the backup's settings, so an older backup can overwrite newer settings, including API keys. Nothing that exists only on this device is deleted."))
check("both new keys are in the string catalog",
      strings.contains("\"Items from the backup are merged into your existing data. Providers, models and model groups")
      && strings.contains("\"Merge: providers, models and model groups (matched by id, and groups also by name)"))

print("\n[T-b01-xplat-decode] A provider_config.json that does not decode leaves its reason")
let importerCore = source("Agent/Backup/BackupImporter.swift")
check("importProviders no longer swallows the decode error with try?",
      !importProviders.contains("try? decoder.decode(ProviderConfig.self"))
check("importProviders decodes through decodePackageProviderConfig",
      importProviders.contains("Self.decodePackageProviderConfig(data)"))
check("the failure is logged under [Restore] and added to the category's warnings",
      importProviders.contains("logger.error(\"[Restore] providers: data/provider_config.json")
      && importProviders.contains("report.warnings.append("))
check("the restore copies each category's warnings into the result",
      importerCore.contains("report.warnings.append(contentsOf: cat.warnings)"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
