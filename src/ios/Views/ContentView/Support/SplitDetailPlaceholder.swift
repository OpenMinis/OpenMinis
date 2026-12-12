//
//  SplitDetailPlaceholder.swift
//  Minis
//
//  [UI-261025-10] What the detail column shows in two columns while no chat
//  is open in it.
//

import SwiftUI

/// [UI-261025-10] The detail column with no chat open, in one of three states
/// instead of always "No Conversation Selected", which read as "something is
/// wrong" while the list was still loading - and the last chat is usually
/// restored a moment later:
/// - `.loading`: the first list load (and the launch's restore of a chat,
///   which runs before that load is marked done) is still under way: a
///   spinner, shown after a short delay so a fast load does not flash it;
/// - `.nothingToSelect`: loaded, and there is no chat at all;
/// - `.notSelected`: loaded, chats exist, none is open - the original text.
struct SplitDetailPlaceholder: View {
    enum Kind: Equatable { case loading, nothingToSelect, notSelected }

    let kind: Kind

    /// A load quicker than this shows an empty column, not a spinner that
    /// blinks in and out.
    static let spinnerDelay: Duration = .milliseconds(250)

    @State private var showsSpinner = false

    var body: some View {
        Group {
            switch kind {
            case .loading:
                VStack(spacing: 12) {
                    if showsSpinner {
                        ProgressView()
                            .controlSize(.large)
                        Text("Loading conversations…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .task {
                    try? await Task.sleep(for: Self.spinnerDelay)
                    withAnimation(.easeIn(duration: 0.2)) { showsSpinner = true }
                }
                .accessibilityElement(children: .combine)
            case .nothingToSelect:
                message(symbol: "bubble.left.and.bubble.right",
                        title: "No Conversations to Select",
                        detail: "Start a new chat to begin")
            case .notSelected:
                message(symbol: "bubble.left.and.bubble.right",
                        title: "No Conversation Selected",
                        detail: "Select a conversation or start a new one")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: kind)
    }

    private func message(symbol: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.bold())
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .transition(.opacity)
    }
}
