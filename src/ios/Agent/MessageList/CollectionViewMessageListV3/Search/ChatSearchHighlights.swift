//
//  ChatSearchHighlights.swift
//  Minis - V3 chat message list (Agent/MessageList/CollectionViewMessageListV3)
//
//  [T-in-chat-search] How search highlights reach the cells without touching
//  the list.
//
//  Each piece of visible text observes one small token (per unit key), not
//  the search as a whole. Moving to the next result changes two tokens - the
//  unit losing the current mark and the unit gaining it - so exactly those
//  two views redraw, and nothing reconfigures a cell, clears a height cache
//  or re-measures: a highlight never changes a text's size.
//
//    ChatSearchController --apply/setCurrent--> ChatSearchHighlightCenter
//        --token(for: key).state--> SearchHighlightText (SwiftUI Text rows)
//                                 \-> SelectableMarkdownTextView (TextKit,
//                                     draws in MinisLayoutManager)
//
//  The center reaches a cell through the `chatSearchHighlights` environment
//  value, injected by the list's cell configuration (a UIHostingConfiguration
//  does not inherit the chat view's environment). Anything rendered outside
//  the list (share export, previews) has no center and draws plain text.
//
//  File map and split rules: CollectionViewMessageListV3.swift (this folder).
//

import SwiftUI
import UIKit
import Combine

enum ChatSearchHighlightStyle {
    /// Every match: a highlighter-pen yellow.
    static func matchColor(dimmed: Bool) -> UIColor {
        UIColor.systemYellow.withAlphaComponent(dimmed ? 0.9 : 0.45)
    }

    /// The current match: orange, clearly stronger than the others.
    static func currentColor(dimmed: Bool) -> UIColor {
        UIColor.systemOrange.withAlphaComponent(dimmed ? 1 : 0.85)
    }
}

// MARK: - SwiftUI text with highlights

/// Drop-in for `Text(text)` on a searchable row. Outside the message list (no
/// highlight center) it IS `Text(text)`. Font, colour and line limits applied
/// to it reach the inner Text through the environment, as with a plain Text.
///
/// `searchOffset` skips a leading part of `text` that is drawn but not
/// searched (the agent callback card's "Agent result · " label): matches are
/// counted in `text` from that character on, the same string the search unit
/// holds.
struct SearchHighlightText: View {
    let text: String
    let key: ChatSearchUnitKey?
    var searchOffset: Int = 0
    @Environment(\.chatSearchHighlights) private var center
    @Environment(\.chatSearchDimmed) private var dimmed

    init(_ text: String, key: ChatSearchUnitKey?, searchOffset: Int = 0) {
        self.text = text
        self.key = key
        self.searchOffset = searchOffset
    }

    /// For a block's views: the key from the message id in the environment.
    init(_ text: String, blockId: UUID, field: ChatSearchField, messageId: UUID?) {
        self.init(text, key: messageId.map { ChatSearchUnitKey(messageId: $0, blockId: blockId, field: field) })
    }

    var body: some View {
        if let center, let key {
            Observed(token: center.token(for: key), text: text, searchOffset: searchOffset, dimmed: dimmed)
        } else {
            Text(text)
        }
    }

    private struct Observed: View {
        @ObservedObject var token: ChatSearchHighlightToken
        let text: String
        let searchOffset: Int
        let dimmed: Bool

        var body: some View {
            if let state = token.state {
                Text(SearchHighlightText.attributed(text, searchOffset: searchOffset, state: state, dimmed: dimmed))
            } else {
                Text(text)
            }
        }
    }

    /// `text` with its first `state.drawLimit` occurrences backed in yellow
    /// and the current one in orange. Built piecewise, so its cost is linear
    /// in the text however many highlights it carries.
    static func attributed(_ text: String, searchOffset: Int, state: ChatSearchUnitHighlight,
                           dimmed: Bool) -> AttributedString {
        let start = text.index(text.startIndex, offsetBy: min(max(searchOffset, 0), text.count))
        let searchable = text[start...]
        let ranges = ChatSearchMatcher.ranges(of: state.query, in: String(searchable), limit: state.drawLimit)
        guard !ranges.isEmpty else { return AttributedString(text) }
        let searchableString = String(searchable)
        var out = AttributedString(String(text[..<start]))
        var cursor = searchableString.startIndex
        let match = Color(ChatSearchHighlightStyle.matchColor(dimmed: dimmed))
        let current = Color(ChatSearchHighlightStyle.currentColor(dimmed: dimmed))
        for (ordinal, r) in ranges.enumerated() {
            out += AttributedString(String(searchableString[cursor..<r.lowerBound]))
            var hit = AttributedString(String(searchableString[r]))
            hit.backgroundColor = ordinal == state.current ? current : match
            out += hit
            cursor = r.upperBound
        }
        out += AttributedString(String(searchableString[cursor...]))
        return out
    }
}
