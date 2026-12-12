// Tests for [FEAT-261104-01] - per-group auto-grouping switch (`autoAssign`)
// and the manual / auto placement source of a filed chat (`folderSource`).
//
// 1. Runs the REAL ChatFolder (Codable: an old backup without autoAssign
//    decodes as off) and FolderSource / FolderSourceMerge (what an inbound
//    SessionV2 leaves in folder_source), compiled out of ChatStoreModels.swift.
// 2. Source checks of the wiring: schema (nullable, both in CREATE and the
//    migration), store writes, sync (optional fields, absent = keep local),
//    backup, UI (switch, marks, Remove from Group), localization.
//    [FIX-261108-01] The global switch (first Groups row, Settings,
//    minis-config) on one key; the group's own Include in Auto-Grouping in
//    the new-group form (default on) and in Edit Group.
// 3. [FIX-261104-32] Every group-creation path, iOS and Mac: the create form
//    has the switch and passes it on; no unreviewed createFolder caller.
//
// Standalone: `swift AutoGroupAssignTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return "" }
    return String(s[r1.lowerBound..<r2.lowerBound])
}

let models = source("Agent/Chat/ChatStoreModels.swift")
let block = between(models, "struct ChatFolder: Identifiable, Codable, Hashable {", "// END FolderSource")
check("ChatFolder + FolderSource block found", block.contains("enum FolderSourceMerge"))

let harness = "import Foundation\n" + block + #"""
let dec = JSONDecoder()
// A folder as a backup written before the field stored it.
let old = #"{"id":"f1","name":"Work","origin":"manual","sortIndex":0,"createdAt":0,"updatedAt":0}"#
let f = try! dec.decode(ChatFolder.self, from: Data(old.utf8))
print("old.autoAssign=\(f.autoAssign)")
var on = f; on.autoAssign = true
let round = try! dec.decode(ChatFolder.self, from: JSONEncoder().encode(on))
print("round.autoAssign=\(round.autoAssign)")
print("new.default=\(ChatFolder(name: "X").autoAssign)")
print("norm=\(FolderSource.normalized("auto") ?? "nil"),\(FolderSource.normalized("manual") ?? "nil"),\(FolderSource.normalized("bogus") ?? "nil"),\(FolderSource.normalized(nil) ?? "nil")")
func r(_ before: String?, _ now: String?, _ src: String?, _ rf: String?, _ rs: String?, _ has: Bool) -> String {
    FolderSourceMerge.resolve(folderBefore: before, folderNow: now, sourceNow: src,
                              remoteFolderId: rf, remoteSource: rs, remoteHasSource: has) ?? "nil"
}
print("ungrouped=" + r("A", nil, "auto", nil, "auto", true))
print("peer-applied=" + r(nil, "A", nil, "A", "auto", true))
print("peer-manual=" + r("A", "B", "auto", "B", "manual", true))
print("old-peer-moved=" + r("A", "B", "manual", "B", nil, false))
print("old-peer-same=" + r("A", "A", "auto", "A", nil, false))
print("local-kept=" + r("A", "A", "manual", "B", "auto", true))
print("peer-bogus=" + r(nil, "A", nil, "A", "weird", true))
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aga-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift"); try! harness.write(to: mainFile, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, mainFile.path])
check("ChatFolder / FolderSourceMerge compile standalone", cs == 0)
if cs != 0 { print(cout); exit(1) }
let (_, o) = run(bin, [])
let out = Set(o.split(separator: "\n").map(String.init))
func has(_ l: String) -> Bool { out.contains(l) }

print("▶️  model")
check("an old backup's folder (no autoAssign key) decodes as off", has("old.autoAssign=false"))
check("autoAssign survives encode/decode", has("round.autoAssign=true"))
check("a new folder starts off", has("new.default=false"))
check("only manual / auto are kept", has("norm=auto,manual,nil,nil"))

print("▶️  folder_source after an inbound SessionV2")
check("ungrouped → no source", has("ungrouped=nil"))
check("the peer's folder was applied and it says auto → auto", has("peer-applied=auto"))
check("the peer moved it and says manual → manual", has("peer-manual=manual"))
check("an older-build peer moved it (no field) → unknown", has("old-peer-moved=nil"))
check("an older-build peer, folder unchanged → ours kept", has("old-peer-same=auto"))
check("the peer's folder lost (local newer) → ours kept", has("local-kept=manual"))
check("an unknown value from a peer → nil", has("peer-bogus=nil"))

print("▶️  schema")
let schema = source("Agent/Chat/ChatStore+Schema.swift")
check("folders.auto_assign: nullable, in CREATE and in the migration",
      between(schema, "CREATE TABLE IF NOT EXISTS folders (", ")\n        \"\"\")").contains("auto_assign INTEGER,")
      && schema.contains(#"addColumnIfMissing(table: "folders", column: "auto_assign", definition: "INTEGER")"#))
check("sessions.folder_source: nullable, no default",
      schema.contains(#"addColumnIfMissing(table: "sessions", column: "folder_source", definition: "TEXT")"#))

print("▶️  store")
let store = source("Agent/Chat/ChatStore+Folders.swift")
check("listFolders reads auto_assign, NULL = off",
      store.contains("autoAssign: sqlite3_column_type(stmt, 10) != SQLITE_NULL && sqlite3_column_int64(stmt, 10) != 0"))
check("createFolder takes autoAssign (default off)",
      store.contains("autoAssign: Bool = false) -> ChatFolder {") && store.contains("sqlite3_bind_int(stmt, 10, folder.autoAssign ? 1 : 0)"))
let setAA = between(store, "func setFolderAutoAssign(", "\n    }\n")
check("setFolderAutoAssign bumps updated_at and marks the folder dirty",
      setAA.contains("UPDATE folders SET auto_assign = ?, updated_at = ? WHERE id = ?")
      && setAA.contains(#"markDirty(recordType: "Folder", recordId: id)"#))
let setF = between(store, "func setFolder(_ folderId: String?, forSessions", "\n    }\n")
check("a user move records manual, ungrouping clears the source",
      setF.contains("UPDATE sessions SET folder_id = ?, folder_source = ? WHERE id = ?")
      && setF.contains("FolderSource.manual") && setF.contains("sqlite3_bind_null(stmt, 2)"))
let unf = between(store, "func setFolderIfUnfiled(", "\n    }\n")
check("setFolderIfUnfiled requires a source and still only fills ungrouped chats",
      unf.contains("source: String) -> Bool")
      && unf.contains("UPDATE sessions SET folder_id = ?, folder_source = ? WHERE id = ? AND folder_id IS NULL"))
check("dissolving (local or remote) clears folder_source too",
      store.components(separatedBy: "SET folder_id = NULL, folder_source = NULL WHERE folder_id = ?").count == 3)
check("applyRemoteFolder: absent autoAssign keeps the local value",
      store.contains("func applyRemoteFolder(_ f: ChatFolder, autoAssign: Bool?)")
      && store.contains("auto_assign = COALESCE(excluded.auto_assign, folders.auto_assign)"))
// [FEAT-261108-19] Changed: every group is a candidate, so the lookup has no
// auto-grouping filter any more; the column stays (deprecated, compatibility).
check("findFolderByName matches every group (no per-group filter)",
      store.contains("func findFolderByName(_ name: String) -> ChatFolder? {") && !store.contains("autoAssignOnly"))
check("setFolderAutoAssign kept but marked deprecated",
      store.contains("[FEAT-261108-19] Deprecated: kept for compatibility only"))
let headers = source("Views/ContentView/ContentView+SectionHeaders.swift")
check("New Chat in Group is a manual placement",
      headers.contains("setFolderIfUnfiled(pending.folderId, forSession: newId, source: FolderSource.manual)"))
check("both session reads carry folder_source",
      // b707d930b (FIX-261105-10) appended `lineage` to this query.
      source("Agent/Chat/ChatStore+SessionQueries.swift").contains("parent_tool_use_id, folder_source, lineage FROM sessions WHERE id = ?")
      && source("Agent/Chat/ChatStore+SessionList.swift").contains("row.folderSource = Self.colTextOpt(stmt, 19)"))

print("▶️  sync")
let synced = source("Agent/Sync/V2/SyncedTypes.swift")
check("FolderV2 carries autoAssign as an optional int",
      synced.contains(#"F.optionalInt("autoAssign", \SyncedFolder.autoAssign),"#)
      && synced.contains("autoAssign: f.autoAssign ? 1 : 0,"))
check("SessionV2 carries folderSource as an optional string",
      synced.contains(#"F.optionalString("folderSource", \SyncedSession.folderSource),"#))
let hyd = source("Agent/Sync/V2/ChatStoreSyncHydrators.swift")
check("inbound FolderV2 without the key keeps the local switch",
      hyd.contains(#"record.fields["autoAssign"] != nil ? intField(record, "autoAssign").map { $0 != 0 } : nil"#)
      && hyd.contains("applyRemoteFolder(folder, autoAssign: autoAssign)"))
check("inbound SessionV2 passes folderSource with its presence",
      hyd.contains(#"let folderSourcePresent = record.fields["folderSource"] != nil"#)
      && hyd.contains("remoteHasFolderSourceField: folderSourcePresent"))
let merge = source("Agent/Chat/ChatStore+SyncRemoteSessions.swift")
check("mergeRemoteSession settles folder_source after folder_id",
      merge.contains("reconcileFolderSource(") && merge.contains("FolderSourceMerge.resolve("))

print("▶️  backup")
let restore = source("Agent/Chat/ChatStore+BackupRestore.swift")
check("restore writes folder_source (update and insert)",
      restore.components(separatedBy: "FolderSource.normalized(session.folderSource)").count == 3)
check("import passes the folder's switch",
      source("Agent/Backup/BackupImporter+Categories.swift").contains("applyRemoteFolder(env, autoAssign: env.autoAssign)"))

print("▶️  UI")
let picker = source("Views/ContentView/Sidebar/FolderPickerSheet.swift")
// [FEAT-261108-19] Changed (owner): one global switch only. The new-group
// form has no auto-grouping field; the global switch is the Groups list's
// first row, on the shared key.
check("New group form: no auto-grouping field, Create passes name and description only",
      !picker.contains("newFolderAutoAssign") && !picker.contains("IncludeInAutoGroupingToggle")
      && !picker.contains("Include in Auto-Grouping") && picker.contains("case create(name: String, desc: String?)")
      && picker.contains("onChoose(.create(name: trimmedName, desc: d.isEmpty ? nil : d))"))
let groupsSection = between(picker, #"Section("Groups") {"#, "if anyFiled {")
check("Groups list: the global switch is the first row, always shown",
      groupsSection.contains("GlobalAutoGroupingRow(isOn: $autoGroupingOn)")
      && !picker.contains("if !items.isEmpty || anyFiled {")
      && picker.contains(#"Text("Global Auto-Grouping")"#))
let settingsView = source("Views/Settings/AppearanceSettingsView.swift")
let alerts = source("Views/ContentView/Sidebar/FolderAlertsModifier.swift")
let storageDecl = "@AppStorage(AutoGroupingSetting.key) private var autoGroupingOn = AutoGroupingSetting.defaultValue"
check("picker and Settings read the one global key through @AppStorage (Edit Group has no switch)",
      picker.contains(storageDecl) && settingsView.contains(storageDecl) && !alerts.contains(storageDecl)
      && settingsView.contains(#"Toggle("Global Auto-Grouping", isOn: $autoGroupingOn)"#))
// No second copy of the key anywhere in the app.
var keyLiteralFiles: [String] = []
if let e = FileManager.default.enumerator(at: ios, includingPropertiesForKeys: nil) {
    for case let u as URL in e where u.pathExtension == "swift" && !u.path.contains("/MinisTests/") {
        if let t = try? String(contentsOf: u, encoding: .utf8), t.contains("\"autoGroupingEnabled\"") {
            keyLiteralFiles.append(u.lastPathComponent)
        }
    }
}
check("the key literal appears only in AutoGroupingSetting (\(keyLiteralFiles))",
      keyLiteralFiles == ["ChatStoreModels.swift"])
let titleGen = source("Agent/Chat/AIChatViewModel+TitleGeneration.swift")
check("[FEAT-261108-19] filed only when the global switch is on; every group is a candidate",
      titleGen.contains("guard AutoGroupingSetting.isOn else")
      && titleGen.contains("for f in await ChatStore.shared.listFolders() where seen.insert(")
      && titleGen.contains("findFolderByName(folderName) {") && !titleGen.contains("f.autoAssign") && !titleGen.contains("autoAssignOnly"))
let editSheet = between(alerts, "struct EditGroupSheet", "/// ContentView.body's type-check budget")
check("Edit Group: name and description only, no per-group switch, nothing writes it",
      !editSheet.contains("autoAssign") && alerts.contains("onRename(folder, name, renameFolderDesc)")
      && !headers.contains("renameFolderAutoAssign")
      && !source("Views/ContentView/ContentView.swift").contains("setFolderAutoAssign"))
// [FIX-261104-32] The user asked for the switch only in the new-group form.
check("group header menu: no auto-grouping switch",
      !headers.contains("setFolderAutoAssign") && !headers.contains(#"Text("Auto-Group New Chats")"#))
check("no auto-grouping mark on the group card or the picker row",
      !headers.contains("AutoAssignBadge") && !picker.contains("AutoAssignBadge")
      && !source("Views/ContentView/Sidebar/SidebarGroups.swift").contains("isFolderAutoAssign"))
let menu = source("Views/ContentView/Sidebar/SessionContextMenu.swift")
check("auto-filed chat: menu hint + Remove from Group",
      menu.contains("if key.autoFiled {") && menu.contains("actions.send(.removeFromFolder(key.sid))")
      && menu.contains(#"Text("Added by Auto-Grouping")"#))
check("Remove from Group ungroups through setFolder",
      source("Views/ContentView/ContentView+SessionMenu.swift").contains("case .removeFromFolder(let sid):\n                Task { @MainActor in\n                    await ChatStore.shared.setFolder(nil, forSessions: [sid])"))
let row = source("Views/ContentView/Sidebar/SessionRow.swift")
check("the row shows a bolt for an auto-filed chat and re-renders when that changes",
      row.contains("} else if session.isAutoFiled {") && row.contains("lhs.session.isAutoFiled == rhs.session.isAutoFiled"))
check("both menu call sites pass autoFiled",
      source("Views/ContentView/Sidebar/SessionListRows.swift").components(separatedBy: "autoFiled: session.isAutoFiled),").count == 3)

// [FIX-261104-32] Every place a group is created. A UI that creates one has
// the switch (off by default) and passes it to createFolder; a path with no
// UI (the agent's minis-sessions CLI, the debug RPC) is listed here by name,
// so a new creation path fails this test until it is reviewed.
print("▶️  every group-creation path")
let fm = FileManager.default
let repo = ios.deletingLastPathComponent()   // src/
var createSites: [String: String] = [:]      // path relative to src/ -> text
for top in ["ios", "macos"] {
    let root = repo.appendingPathComponent(top)
    guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
    for case let u as URL in e where u.pathExtension == "swift" && !u.path.contains("/MinisTests/") && !u.path.contains("/Tests/") {
        guard let t = try? String(contentsOf: u, encoding: .utf8),
              t.range(of: #"createFolder\(\s*name:"#, options: .regularExpression) != nil else { continue }
        createSites[String(u.path.dropFirst(repo.path.count + 1))] = t
    }
}
let expectedSites: Set<String> = [
    "ios/Agent/Chat/ChatStore+Folders.swift",               // the definition
    "ios/Views/ContentView/ContentView.swift",              // FolderPickerSheet (row menu, multi-select toolbar)
    "macos/Integration/LiveSidebarSource.swift",            // Mac GroupPickerSheet via SidebarStore.createGroup
    "ios/Debug/DebugRPCProviderChat.swift",                 // debug.folders.create {autoAssign}
    "ios/NativeOffloads/SessionsOffloadBridge.swift",       // minis-sessions update --folder <new name> (no UI)
]
check("createFolder is called only from the reviewed paths", Set(createSites.keys) == expectedSites)
for k in Set(createSites.keys).subtracting(expectedSites).sorted() { print("     unreviewed: \(k)") }
let contentView = createSites["ios/Views/ContentView/ContentView.swift"] ?? ""
check("iOS picker Create: createFolder without the legacy switch (stored false)",
      contentView.contains("case .create(let name, let desc):\n                        let folder = await ChatStore.shared.createFolder(name: name, desc: desc)"))
check("debug.folders.create takes autoAssign",
      (createSites["ios/Debug/DebugRPCProviderChat.swift"] ?? "").contains(#"autoAssign: params["autoAssign"] as? Bool ?? false)"#))
let live = createSites["macos/Integration/LiveSidebarSource.swift"] ?? ""
check("Mac: a created group is stored without the legacy switch, which the sidebar no longer reads",
      live.contains("case .createFolder(let id, let name, let desc):\n                let folder = await store.createFolder(name: name, desc: desc)")
      && !live.contains("autoAssign"))
func mac(_ rel: String) -> String {
    (try? String(contentsOf: repo.appendingPathComponent("macos/" + rel), encoding: .utf8)) ?? ""
}
let macDialogs = mac("Sidebar/SidebarDialogs.swift")
let macPicker = between(macDialogs, "private struct GroupPickerSheet", "private struct PickerChoice")
check("Mac picker: the global switch (iOS key) heads the Groups list; no per-group field; Create without it",
      macPicker.contains("@AppStorage(AutoGroupingSetting.key) private var autoGroupingOn = AutoGroupingSetting.defaultValue")
      && macPicker.contains("Toggle(isOn: $autoGroupingOn)")
      && macPicker.contains(#"String(localized: "Global Auto-Grouping")"#)
      && !macPicker.contains("autoAssign")
      && macPicker.contains("store.createGroup(GroupText(name: name, desc: desc), with: targets)")
      && between(macPicker, #"Text("Groups")"#, "if anyFiled {").contains("Toggle(isOn: $autoGroupingOn)"))
let macMenus = mac("Sidebar/SidebarMenus.swift")
check("Mac group menu: no auto-grouping switch",
      !macMenus.contains("Auto-Group New Chats") && !macMenus.contains("autoAssign"))
let macStore = mac("Sidebar/SidebarStore.swift")
check("Mac store: no per-group switch anywhere in the sidebar model",
      macStore.contains("func createGroup(_ typed: GroupText, with ids: [String])")
      && !macStore.contains("autoAssign") && !mac("Sidebar/SidebarModel.swift").contains("var autoAssign")
      && !mac("Integration/SidebarProjection.swift").contains("autoAssign"))

print("▶️  localization")
let cat = source("Localizable.xcstrings")
// [FEAT-261108-19] The strings shown now (the per-group ones are no longer used).
for key in ["Added by Auto-Grouping", "Remove from Group", "Global Auto-Grouping", "Edit Group",
            "Files new chats into your groups automatically, based on their title and content. Also in Settings.",
            "When a chat's title is first generated, also file it into the best-matching group. Runs once per chat and leaves the chat ungrouped when nothing matches."] {
    let entry = between(cat, "\"\(key)\" : {", "\n    },\n")
    check("“\(key)” has zh-Hans and zh-Hant", entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\""))
}

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
