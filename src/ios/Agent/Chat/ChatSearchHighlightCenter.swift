import SwiftUI
import Combine

/// What one unit highlights: the first `count` occurrences of `query`, with
/// occurrence `current` (if any) drawn as the current result.
struct ChatSearchUnitHighlight: Equatable {
    let query: String
    let count: Int
    let current: Int?

    /// Occurrences to draw: the first `ChatSearchEngine.perUnitLimit`, and
    /// the current one is always among them (it is < count <= limit).
    var drawLimit: Int { min(count, ChatSearchEngine.perUnitLimit) }
}

/// One unit's highlight, observed by the view that draws that unit.
@MainActor
final class ChatSearchHighlightToken: ObservableObject {
    @Published fileprivate(set) var state: ChatSearchUnitHighlight?
    init(state: ChatSearchUnitHighlight?) { self.state = state }
}

@MainActor
final class ChatSearchHighlightCenter {
    /// Opens the chat's search bar with an optional query. Set by the chat
    /// page while it shows this conversation (nil in lists with no search
    /// bar, such as a sub agent's transcript), so the long-press menus can
    /// offer "Search in Chat" without a callback threaded through every cell.
    var openSearch: ((String?) -> Void)?
    /// Which chat page installed `openSearch`, so a page going away cannot
    /// clear the opener a newer page for the same conversation installed.
    var openSearchOwner: UUID?

    private var tokens: [ChatSearchUnitKey: ChatSearchHighlightToken] = [:]
    private var states: [ChatSearchUnitKey: ChatSearchUnitHighlight] = [:]

    /// The token for `key`, created on first use with the current state.
    /// Tokens live as long as the center (one per chat view model), so a view
    /// that keeps its token across cell reuse still receives later updates.
    func token(for key: ChatSearchUnitKey) -> ChatSearchHighlightToken {
        if let t = tokens[key] { return t }
        let t = ChatSearchHighlightToken(state: states[key])
        tokens[key] = t
        return t
    }

    func state(for key: ChatSearchUnitKey) -> ChatSearchUnitHighlight? { states[key] }

    /// A new result set. Only units whose state actually changed publish.
    func apply(result: ChatSearchResult, query: String, current: ChatSearchMatch?) {
        var next: [ChatSearchUnitKey: ChatSearchUnitHighlight] = [:]
        next.reserveCapacity(result.countByUnit.count)
        for (key, count) in result.countByUnit {
            next[key] = ChatSearchUnitHighlight(query: query, count: count,
                                                current: current?.key == key ? current?.ordinal : nil)
        }
        let changed = Set(next.keys).union(states.keys).filter { next[$0] != states[$0] }
        states = next
        for key in changed { tokens[key]?.state = next[key] }
    }

    /// Moves the current mark: touches at most the two units involved.
    func setCurrent(from old: ChatSearchMatch?, to new: ChatSearchMatch?) {
        var keys: [ChatSearchUnitKey] = []
        if let old { keys.append(old.key) }
        if let new, new.key != old?.key { keys.append(new.key) }
        for key in keys {
            guard let s = states[key] else { continue }
            let current = new?.key == key ? new?.ordinal : nil
            let updated = ChatSearchUnitHighlight(query: s.query, count: s.count, current: current)
            guard updated != s else { continue }
            states[key] = updated
            tokens[key]?.state = updated
        }
    }

    /// Search closed: every highlight goes away.
    func clear() {
        let keys = Array(states.keys)
        states.removeAll()
        for key in keys { tokens[key]?.state = nil }
    }
}

// MARK: - Environment

private struct ChatSearchHighlightsKey: EnvironmentKey {
    static let defaultValue: ChatSearchHighlightCenter? = nil
}

private struct ChatSearchDimmedKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ChatSearchMessageIdKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    /// The chat's highlight center; nil outside the message list.
    var chatSearchHighlights: ChatSearchHighlightCenter? {
        get { self[ChatSearchHighlightsKey.self] }
        set { self[ChatSearchHighlightsKey.self] = newValue }
    }

    /// The row is drawn at reduced opacity (compacted history): highlights
    /// use stronger colours so they still read through the fade.
    var chatSearchDimmed: Bool {
        get { self[ChatSearchDimmedKey.self] }
        set { self[ChatSearchDimmedKey.self] = newValue }
    }

    /// The message a block view belongs to, for views that only hold the
    /// block (tool capsule, sub agent card, user_ask card).
    var chatSearchMessageId: UUID? {
        get { self[ChatSearchMessageIdKey.self] }
        set { self[ChatSearchMessageIdKey.self] = newValue }
    }
}

// MARK: - Colours
