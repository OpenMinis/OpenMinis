#!/usr/bin/env swift
// [FEAT-261024-04] [FEAT-261024-06] The Unread section's wiring, and the
// regression guard for the iOS 16 List crash it must not bring back.
//
// [FIX-261023-02] iOS 16's List (a UICollectionView) aborts on a batch update
// that both inserts and moves a section to the same index: "attempt to
// perform an insert and a move to the same section (0)". A section that
// appears at the top whenever a chat turns unread is exactly that input: it is
// inserted at 0 while the section that was at 0 moves down. So the Unread
// section is a FIXED slot: always the first group, empty (no rows, no
// header) when there is nothing in it. Appearing is rows only.
//
// [FEAT-261024-06] The section MIRRORS: a chat keeps its own row and gets a
// second one at the top, with its own id ("unread:<sessionId>"), so the list
// never carries one identity twice.
//
// [FEAT-261025-01] A read chat's mirror row stays, read, for 15 minutes.
// [FIX-261030-18] It leaves on time: the store's expiry timer in the
// foreground, the sweep at a return to the foreground or a cold start.
// Running no longer releases it.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'UnreadSectionWiring*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let grouping = read("Views/ContentView/ContentView+SidebarGrouping.swift")
let groups = read("Views/ContentView/Sidebar/SidebarGroups.swift")
let list = read("Views/ContentView/ContentView+SessionList.swift")
let headers = read("Views/ContentView/ContentView+SectionHeaders.swift")
let store = read("Shared/SessionBadgeStore.swift")
let model = read("Views/ContentView/Sidebar/UnreadSectionModel.swift")
let row = read("Views/ContentView/Sidebar/SessionRow.swift")
let menu = read("Views/ContentView/Sidebar/SessionContextMenu.swift")
let settings = read("Views/Settings/AppearanceSettingsView.swift")

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)")
    if !ok { failures += 1 }
}

print("▶️  slot 0 (FIX-261023-02)")
check("both assembly paths put the Unread group first",
      grouping.contains("return [unreadGroup, first] + folderGroups + dateGroups.dropFirst()")
      && grouping.contains("return [unreadGroup] + folderGroups + dateGroups"))
check("the Unread group is built even with no section (nil -> no rows, no header)",
      grouping.contains("let unreadGroup = SidebarGroup.unreadSection(unreadPartition.section)")
      && groups.contains("var g = SidebarGroup(label: \"Unread\", ids: section?.rows.map(\\.rowId) ?? [])")
      && groups.contains("guard let section else { return g }"))
check("its id is fixed", groups.contains("static let unreadSectionId = \"u:unread\"")
      && groups.contains("if isUnreadSection { return Self.unreadSectionId }"))
check("its header is a ROW, the section header slot stays empty",
      list.components(separatedBy: "if group.showsUnreadHeader, !isSelecting {\n                        unreadHeaderRow(group)").count == 3
      && headers.contains("if group.isUnreadSection {\n            EmptyView()"))
check("the first ordinary section's header no longer flips with the Unread section",
      headers.contains("} else if index > 0 || group.label == \"Pinned\" {"))
check("both Lists still key sections through SidebarSectionSlot",
      list.components(separatedBy: "ForEach(SidebarSectionSlot.slots(groups)) { slot in").count == 3)

// The section keys SwiftUI diffs, on the change that matters: a chat that
// was the only pinned one turns unread. Pinned empties and goes, the chat
// lands in the Unread section.
func keys(_ ids: [String], byPosition: Bool) -> [String] {
    ids.enumerated().map { byPosition ? "p:\($0.offset)" : $0.element }
}
func sectionMoves(_ old: [String], _ new: [String]) -> Int {
    let common = old.filter(new.contains)
    let newOrder = new.filter(old.contains)
    return zip(common, newOrder).filter { $0 != $1 }.count
}
func insertedAtZero(_ old: [String], _ new: [String]) -> Bool {
    guard let first = new.first else { return false }
    return !old.contains(first)
}
let shippedBefore = ["u:unread", "b:Pinned", "f:A", "b:Today"]
let shippedAfter  = ["u:unread", "f:A", "b:Today"]
for byPosition in [true, false] {
    let k0 = keys(shippedBefore, byPosition: byPosition), k1 = keys(shippedAfter, byPosition: byPosition)
    let label = byPosition ? "iOS 16 (by position)" : "iOS 17+ (by group id)"
    check("\(label): section 0 is the same section before and after", k0.first == k1.first)
    check("\(label): no section is inserted at 0", !insertedAtZero(k0, k1))
    check("\(label): no section moves", sectionMoves(k0, k1) == 0)
}
// What the fixed slot avoids: a section that only exists while it has rows.
let naiveBefore = ["b:Pinned", "f:A", "b:Today"]
let naiveAfter  = ["u:unread", "f:A", "b:Today"]
check("a section appearing on demand WOULD be an insert at 0 (the crash input)",
      insertedAtZero(keys(naiveBefore, byPosition: false), keys(naiveAfter, byPosition: false)))

// [FEAT-261024-06] The same, with mirror rows: A (in Today) turns unread.
// Sections and Today's rows are unchanged; the only structural change is the
// mirror row's insert in slot 0, under an id A's own row does not have.
func rowIds(_ groups: [(String, [String])]) -> [String] { groups.flatMap(\.1) }
let mirrorBefore: [(String, [String])] = [("u:unread", []), ("b:Today", ["X", "A"])]
let mirrorAfter: [(String, [String])] = [("u:unread", ["unread:A"]), ("b:Today", ["X", "A"])]
check("mirror: the sections are the same before and after", mirrorBefore.map(\.0) == mirrorAfter.map(\.0))
check("mirror: the chat's own row stays where it was", mirrorBefore[1].1 == mirrorAfter[1].1)
check("mirror: row identities stay unique across the list",
      Set(rowIds(mirrorAfter)).count == rowIds(mirrorAfter).count)
check("mirror: one identity changes in the batch (one thing per id)",
      Set(rowIds(mirrorAfter)).symmetricDifference(rowIds(mirrorBefore)) == ["unread:A"])

print("\n▶️  mirror rows (the list is laid out as without the section)")
check("the Unread group's ids are the mirror rows' own ids",
      groups.contains("var g = SidebarGroup(label: \"Unread\", ids: section?.rows.map(\\.rowId) ?? [])"))
check("both row builders map a mirror id back to the chat",
      list.components(separatedBy: "let sessionId = group.isUnreadSection ? UnreadPartition.sessionId(ofRow: rowId) : rowId").count == 3)
check("the split list's mirror rows carry their own tag, the selection maps it back",
      list.contains("rowTag: group.isUnreadSection ? rowId : nil")
      && list.contains("List(selection: Self.unreadMirrorSelection($selectedSessionId))")
      && list.contains("set: { selection.wrappedValue = $0.map(UnreadPartition.sessionId(ofRow:)) })"))
check("nothing is taken out of the date buckets or the groups",
      grouping.contains("let dateGroups = groupedSessions(unfiled).map {")
      && grouping.contains("let displayOrdered = m.filter(\\.isPinned) + m.filter { !$0.isPinned }")
      && !grouping.contains("lifted"))
check("the group card is back to its own rule: a dot while folded",
      headers.contains("if group.isCollapsed && group.anyUnread {") && !headers.contains("UnreadCountBadge")
      && !groups.contains("var unreadCount = 0"))
check("rows and group cards read unread from the store, the section from the snapshot",
      grouping.contains("let unreadIds = sidebarBadgeStore.unreadSessionIds")
      && grouping.contains("let unreadSnapshot = unreadSection.snapshot"))
check("search and select mode hide the section",
      grouping.contains("searchActive: isSearching || isSelecting, enabled: unreadSection.isEnabled"))
check("the memo key carries the snapshot and the settings",
      groups.contains("let unreadSnapshot: UnreadSnapshot") && groups.contains("let unreadCollapsed: Bool")
      && grouping.contains("unreadShowAll: unreadSection.showAll"))

print("\n▶️  unread state (SessionBadgeStore)")
check("unread is saved now (no longer stripped)", !store.contains("$0.filter { $0 != .unread }")
      && !store.contains("for (state, date) in perState where state != .unread"))
check("an older build still decodes it: the enum case is unchanged",
      store.contains("enum SessionBadgeState: String, Codable {") && store.contains("    case unread\n"))
check("a chat already unread keeps its first unread time",
      store.contains("let restamp = state == .unread ? (restamp && !queue.contains(.unread)) : restamp"))
check("no hold: nothing kept after reading, no background release",
      !store.contains("heldUnread") && !store.contains("releaseHold") && !store.contains("didEnterBackground")
      && !model.contains("held") && !row.contains("isHeldRow"))
check("undo restores the original unread times, skipping chats on screen, unread again or deleted",
      store.contains("for (sid, at) in snapshot where !hasUnread(for: sid) && !excluding.contains(sid) && exists(sid) {")
      && store.contains("badgeTimestamps[sid, default: [:]][.unread] = at")
      && model.contains("if await ChatStore.shared.sessionExists(id: sid) { alive.insert(sid) }"))

print("\n▶️  read rows kept (FEAT-261025-01)")
check("readAt is saved with the badges, under its own key",
      store.contains("private static let readAtKey = \"sessionUnreadReadAt.v1\"")
      && store.contains("UserDefaults.standard.set(data, forKey: Self.readAtKey)"))
check("reading an unread chat stamps readAt; unread again clears it",
      store.contains("if state == .unread { readTimestamps[sessionId] = Date() }")
      && store.contains("if state == .unread { readTimestamps.removeValue(forKey: sessionId) }"))
check("a deleted chat loses its read row", store.contains("func clearAll(for sessionId: String) {\n        readTimestamps.removeValue(forKey: sessionId)"))
check("cold start sweeps before the first frame", store.contains("sweepRead(trigger: \"coldStart\", persistIfChanged: false)")
      && model.contains("snapshot = Self.currentSnapshot(SessionBadgeStore.shared, aboveFold: reportedGroups)"))
check("a return from the background sweeps (not an inactive blip)",
      model.contains("forName: UIApplication.didEnterBackgroundNotification") && model.contains("guard let self, self.wentBackground else { return }")
      && model.contains("self.returnedToForeground(trigger: \"foreground\")"))
check("15 minutes by default, sweep by the pure function",
      store.contains("static var readRetention: TimeInterval = UnreadRetention.defaultSeconds")
      && store.contains("UnreadRetention.sweep(readAt:"))
print("\n▶️  read-row expiry timer (FIX-261030-18)")
check("(d) running never releases a read row: the model no longer watches running chats",
      !model.contains("SessionActivityTracker") && !model.contains("runningSince") && !model.contains("checkRunning")
      && !model.contains("reason: \"running\")") && !store.contains("reason: \"running\")"))
check("the timer lives in the store: every readTimestamps change re-arms it",
      store.contains("@Published private(set) var readTimestamps: [String: Date] = [:] {\n        didSet { if readTimestamps != oldValue { scheduleReadExpiry() } }"))
check("a debug retention change re-arms it too",
      store.contains("static var readRetention: TimeInterval = UnreadRetention.defaultSeconds {\n        didSet { SessionBadgeStore.shared.scheduleReadExpiry() }"))
check("armed for the earliest read row that is not unread again, by the pure function",
      store.contains("UnreadRetention.nextExpiry(readAt: readTimestamps.mapValues(\\.timeIntervalSince1970),\n                                              unread: unreadSessionIds, retention: Self.readRetention)"))
check("no read row left: the armed timer is cancelled",
      store.contains("readExpiryWork?.cancel()\n        readExpiryWork = nil\n        readExpiryAt = next\n        guard let next else { return }"))
check("(b) at fire time the unread set is read again: unread wins",
      store.contains("let gone = UnreadRetention.expired(readAt: readTimestamps.mapValues(\\.timeIntervalSince1970),\n                                           unread: unreadSessionIds,"))
check("…and nothing due re-arms instead of dropping", store.contains("guard !gone.isEmpty else {\n            scheduleReadExpiry()\n            return\n        }"))
check("(e) the foreground / cold-start sweep skips a chat unread again too",
      store.contains("UnreadRetention.sweep(readAt: readTimestamps.mapValues(\\.timeIntervalSince1970),\n                                         unread: unreadSessionIds,"))
check("the model still never reads the retention itself (the store owns the clock)",
      !model.contains(".readRetention") && !model.contains("defaultSeconds"))
check("the list coming back lays out what changed while covered", model.contains("func listDidAppear() {\n        // [FEAT-261025-01]"))
check("the grouping passes the read rows in",
      grouping.contains("readAt: snapshot.readAt.mapValues(\\.timeIntervalSince1970)")
      && grouping.contains("let wanted = Set(snapshot.unread.keys).union(snapshot.readAt.keys)"))

print("\n▶️  coalescer and animation (UnreadSectionModel)")
check("one snapshot assigned once per batch", model.contains("withTransaction(transaction) { snapshot = target }")
      && model.contains("@Published private(set) var snapshot: UnreadSnapshot"))
check("200 ms debounce, 500 ms max wait, 1.5 s max scroll deferral",
      model.contains("static let debounce: TimeInterval = 0.2") && model.contains("static let maxWait: TimeInterval = 0.5")
      && model.contains("static let maxScrollDeferral: TimeInterval = 1.5"))
check("waits for a scroll or a drag to end", model.contains("if onScreen, isUserScrolling || HomeListDragGuard.isDragInFlight() {"))
check("no batch on top of the previous animation", model.contains("at = max(at, animatingUntil)"))
check("iOS 16 gets no animated batch", model.contains("guard #available(iOS 17.0, *) else { return nil }"))
check("spring on iOS 17+", model.contains("return .spring(response: 0.35, dampingFraction: 0.85)"))
check("Reduce Motion and big batches cross-fade",
      model.contains("if reduceMotion || structuralChanges > 12 { return .easeInOut(duration: 0.15) }"))
check("off screen: no animation, highlight later", model.contains("guard onScreen else { return nil }")
      && model.contains("pendingFlashIds = Array((arrivals + pendingFlashIds).prefix(5))"))
check("only mirror rows that turned unread are flashed, by session id",
      model.contains("UnreadListDiff.arrivals(ops, before: before, after: after).map(UnreadPartition.sessionId(ofRow:))"))
// [FEAT-261028-02] Only with more than 4 pinned chats + group cards above it.
check("the grouping pass reports pinned chats and group cards, outside search and select mode",
      grouping.contains("if !isSearching && !isSelecting {\n            let pinnedCount = dateGroups.first?.label == \"Pinned\" ? dateGroups[0].ids.count : 0\n            unreadSection.reportAboveFold(pinned: pinnedCount, groups: folderGroups.count)"))
check("the partition reads the applied count, not the live one",
      grouping.contains("showAll: unreadSection.showAll, aboveFoldCount: unreadSnapshot.aboveFold)")
      && grouping.contains("collapsed: collapsed, showAll: showAll, aboveFoldCount: aboveFoldCount)"))
check("a count change goes through the batch (200 ms)",
      model.contains("UserDefaults.standard.set(pinned + groups, forKey: Self.aboveFoldKey)")
      && model.contains("        scheduleApply()\n    }\n")
      && model.contains("let target = Self.currentSnapshot(badgeStore, aboveFold: reportedAboveFold)"))
check("below the threshold no read row is kept",
      model.contains("badgeStore.releaseRead(Set(badgeStore.readTimestamps.keys), reason: \"above-fold\")"))
check("below the threshold the batch has no mirror rows (row ops only, section 0 stays)",
      model.contains("let rows = !s.aboveFoldAllows ? [] :"))
check("the section turning on does not flash the chats already unread",
      model.contains(".filter { a.unread[$0] == nil }"))
check("a cold start seeds the last count", model.contains("reportedGroups = d.integer(forKey: Self.aboveFoldKey)"))
check("Settings names the rule", read("Views/Settings/AppearanceSettingsView.swift")
      .contains("The section appears only when there are more than \\(UnreadPartition.enableAbove) pinned chats and groups."))
check("debug.unread.list shows the count", read("Debug/DebugRPCProviderChat.swift").contains("\"enableAbove\": UnreadPartition.enableAbove,"))
check("no matchedGeometryEffect anywhere in the section",
      !model.contains("matchedGeometryEffect") && !list.contains("matchedGeometryEffect")
      && !read("Views/ContentView/Sidebar/UnreadSectionViews.swift").contains("matchedGeometryEffect"))

print("\n▶️  rows, menu, settings")
check("a read mirror row is dimmed; the chat's own row never is",
      row.contains("guard unreadSource != nil, !badgeStore.hasUnread(for: session.id) else { return false }")
      // [FEAT-261107-09] Recent mode: a running chat keeps the normal colour.
      && row.contains("return !(UnreadPartition.mode == .recent && isActive)")
      && row.contains("color: isReadMirror ? Color(UIColor.secondaryLabel) : Color(UIColor.label)")
      && row.contains(".opacity(isReadMirror ? 0.8 : 1)"))
check("the red dot scales in and out", row.contains(".transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))"))
check("Mark as Read / Mark as Unread in the row menu",
      menu.contains("actions.send(key.unread ? .markRead(key.sid) : .markUnread(key.sid))")
      && menu.contains("var unread: Bool = false"))
check("Settings: Show Unread Section and its size ([FEAT-261107-09] named Recent in Recent mode)",
      settings.contains("Toggle(isOn: $unreadSection.isEnabled)")
      && settings.contains("isRecent ? Text(\"Show Recent Section\") : Text(\"Show Unread Section\")")
      && settings.contains("Picker(selection: $unreadSection.maxVisible)")
      && settings.contains("isRecent ? Text(\"Recent Section Size\") : Text(\"Unread Section Size\")"))
check("on by default, size 5", model.contains("isEnabled = d.object(forKey: Self.enabledKey) as? Bool ?? true")
      && model.contains("maxVisible = Self.sizeChoices.contains(size) ? size : 5"))
check("both Lists carry the scroll probe", list.components(separatedBy: ".background(UnreadListProbe().allowsHitTesting(false))").count == 3)

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
