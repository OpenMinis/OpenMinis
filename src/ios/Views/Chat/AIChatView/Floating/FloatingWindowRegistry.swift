//
//  FloatingWindowRegistry.swift
//  MinisApp
//
//  [FEAT-261108-03] Which floating windows exist and which chat owns each.
//
//  A floating window belongs to a chat. It is shown only while that chat is
//  on screen, hidden (not destroyed) when the user goes to another chat or
//  back to the list, and destroyed with the chat. Each chat keeps at most
//  `maxPerSession` windows; opening one more replaces the one the user has
//  not touched for the longest time. A window registered for a chat that is
//  not on screen (an agent in a background chat ran `minis-open --float`)
//  waits unseen: the chat list marks that chat until it is opened.
//
//  Pure value code, generic over the window id so the standalone test can
//  use plain integers. MinisTests/Standalone/FloatingWindowLayoutTests.swift
//  compiles this file on its own.
//

import Foundation

// BEGIN FloatingWindowRegistry
struct FloatingWindowRegistry<ID: Hashable> {
    struct Entry: Equatable {
        let id: ID
        /// Monotonic stamp of the last open / touch; the smallest is the
        /// least recently used.
        var lastUsed: UInt64
        /// False until the window has been on screen once.
        var seen: Bool
    }

    static var maxPerSession: Int { 3 }

    private(set) var bySession: [String: [Entry]] = [:]
    private var clock: UInt64 = 0

    var isEmpty: Bool { bySession.isEmpty }
    var allIDs: [ID] { bySession.values.flatMap { $0.map(\.id) } }

    func entries(for key: String) -> [Entry] { bySession[key] ?? [] }

    func sessionKey(of id: ID) -> String? {
        bySession.first(where: { $0.value.contains(where: { $0.id == id }) })?.key
    }

    /// Chats holding a window that has not been on screen yet.
    var unseenSessionKeys: Set<String> {
        Set(bySession.compactMap { key, list in list.contains(where: { !$0.seen }) ? key : nil })
    }

    /// The windows to show while `activeKey`'s chat is on screen, oldest
    /// first (so the newest draws on top). Nothing while no chat is.
    func visibleIDs(activeKey: String?) -> [ID] {
        guard let activeKey else { return [] }
        return entries(for: activeKey).sorted { $0.lastUsed < $1.lastUsed }.map(\.id)
    }

    /// Adds `id` to `key`'s windows. Returns the window it replaced, if the
    /// chat already had `maxPerSession`.
    @discardableResult
    mutating func add(_ id: ID, to key: String, seen: Bool) -> ID? {
        clock += 1
        var list = bySession[key] ?? []
        list.removeAll { $0.id == id }
        var evicted: ID?
        if list.count >= Self.maxPerSession, let oldest = list.min(by: { $0.lastUsed < $1.lastUsed }) {
            evicted = oldest.id
            list.removeAll { $0.id == oldest.id }
        }
        list.append(Entry(id: id, lastUsed: clock, seen: seen))
        bySession[key] = list
        return evicted
    }

    /// The user did something with `id` (dragged, tapped, resized).
    mutating func touch(_ id: ID) {
        guard let key = sessionKey(of: id), var list = bySession[key],
              let i = list.firstIndex(where: { $0.id == id }) else { return }
        clock += 1
        list[i].lastUsed = clock
        bySession[key] = list
    }

    /// Removes one window. Returns the chat it belonged to.
    @discardableResult
    mutating func remove(_ id: ID) -> String? {
        guard let key = sessionKey(of: id) else { return nil }
        var list = bySession[key] ?? []
        list.removeAll { $0.id == id }
        bySession[key] = list.isEmpty ? nil : list
        return key
    }

    /// Removes every window of a chat (deleted or cleared). Returns them.
    mutating func removeSession(_ key: String) -> [ID] {
        let ids = entries(for: key).map(\.id)
        bySession[key] = nil
        return ids
    }

    /// A draft got its real session id on the first send: its windows move
    /// with it. If the real id already had windows (it should not), the two
    /// lists merge and the least recently used beyond the cap are returned.
    mutating func migrate(from old: String, to new: String) -> [ID] {
        guard old != new, let moving = bySession.removeValue(forKey: old) else { return [] }
        var merged = (bySession[new] ?? []) + moving
        merged.sort { $0.lastUsed < $1.lastUsed }
        var evicted: [ID] = []
        while merged.count > Self.maxPerSession {
            evicted.append(merged.removeFirst().id)
        }
        bySession[new] = merged
        return evicted
    }

    /// The chat came on screen: its windows count as seen.
    mutating func markSeen(_ key: String) {
        guard var list = bySession[key] else { return }
        for i in list.indices { list[i].seen = true }
        bySession[key] = list
    }
}

/// What changes when the set of shown windows changes: windows leaving the
/// screen are suspended (a web page stops its media), windows coming back
/// resume. Order is kept so callers act deterministically.
enum FloatingVisibilityDiff {
    static func diff<ID: Hashable>(old: [ID], new: [ID]) -> (hidden: [ID], shown: [ID]) {
        let oldSet = Set(old), newSet = Set(new)
        return (old.filter { !newSet.contains($0) }, new.filter { !oldSet.contains($0) })
    }
}
// END FloatingWindowRegistry
