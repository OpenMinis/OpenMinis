//
//  UnreadSectionViews.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  [FEAT-261024-04] The Unread section's own rows: its header (title, count,
//  Mark All as Read, fold), "Show N More", a row's source label and the
//  highlight of a chat that just arrived.
//
//  Value-only views: actions go to the UnreadSectionModel singleton, never
//  through a closure holding a ContentView copy ([T-ios-crash-contextmenu-uaf]).
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI

/// The section's header, drawn as its FIRST ROW (like a group card): a row
/// coming and going is an item insert or delete, never a section insert
/// ([FIX-261023-02]).
struct UnreadSectionHeaderRow: View {
    let unreadCount: Int
    let isCollapsed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// [FEAT-261107-09] "Recent" while the section follows the Recent rules.
    private var sectionTitle: Text {
        UnreadPartition.mode == .recent ? Text("Recent") : Text("Unread")
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                UnreadSectionModel.shared.toggleCollapsed()
            } label: {
                HStack(spacing: 6) {
                    sectionTitle
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(UIColor.secondaryLabel))
                    if unreadCount > 0 {
                        UnreadCountBadge(count: unreadCount)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                        .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sectionTitle)
            .accessibilityValue(Text("\(unreadCount) chats"))
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint(Text(isCollapsed ? "Expand" : "Collapse"))

            if unreadCount > 0 {
                Button {
                    UnreadSectionModel.shared.markAllRead {
                        Set([AIChatViewModel.activeSessionId].compactMap { $0 })
                    }
                } label: {
                    Text("Mark All as Read")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.borderless)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: unreadCount > 0)
        .textCase(nil)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, isCollapsed ? 10 : 4)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .modifier(SelectionDisabledIfAvailable())
    }
}

/// Red count capsule; the digits roll on iOS 17+.
struct UnreadCountBadge: View {
    let count: Int

    var body: some View {
        let text = Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 11, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
        Group {
            if #available(iOS 17.0, *) {
                text.contentTransition(.numericText(value: Double(count)))
            } else {
                text
            }
        }
        .padding(.horizontal, 5)
        .frame(minWidth: 16, minHeight: 16)
        .background(Capsule().fill(Color.red))
        .animation(.easeInOut(duration: 0.2), value: count)
    }
}

/// "Show N More" below the section's rows.
struct UnreadShowMoreRow: View {
    let hiddenCount: Int

    var body: some View {
        Button {
            UnreadSectionModel.shared.expandAll()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                Text("Show \(hiddenCount) More")
                    .font(.system(size: 14, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .modifier(SelectionDisabledIfAvailable())
    }
}

/// Where the chat behind a mirror row lives: its group (name cut at 12
/// characters) or Pinned. Nothing for a loose chat.
struct UnreadSourceLabel: View {
    let systemImage: String
    let text: String
    /// Group names are user data and shown as typed; "Pinned" is a key.
    let isKey: Bool

    init?(source: UnreadPartition.Source) {
        switch source {
        case .none:
            return nil
        case .pinned:
            systemImage = "pin.fill"
            text = "Pinned"
            isKey = true
        case .folder(_, let name):
            systemImage = "rectangle.stack.fill"
            text = name.count > 12 ? String(name.prefix(12)) + "…" : name
            isKey = false
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage)
                .font(.system(size: 9))
            Group {
                if isKey { Text(LocalizedStringKey(text)) } else { Text(verbatim: text) }
            }
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
        }
        .foregroundStyle(Color(UIColor.secondaryLabel))
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color(UIColor.tertiarySystemFill)))
    }

    /// [FIX-261026-07] Narrowest the tag is squeezed to: the icon, about two
    /// characters and the ellipsis.
    static let minWidth: CGFloat = 56
}

/// [FIX-261026-07] Views side by side sharing the width when they do not all
/// fit - an Unread mirror row's source tag and its last message
/// ([FIX-261026-10]; the tag first sat by the title, where both were cut to
/// a few characters on the iPhone Duo's narrow drawer). An HStack would give
/// all of the squeeze to one of them. Here each keeps its ideal width while
/// all fit; otherwise the width is split evenly, a view needing less than its
/// share leaving the rest to the others (so a short tag stays whole beside a
/// long message), and none gets less than its minimum (or its ideal width,
/// when that is smaller). All truncate at the tail. Placement is mirrored for
/// right-to-left languages by SwiftUI.
struct TitleTagLayout: Layout {
    var spacing: CGFloat
    /// Minimum width of each subview, in order; missing entries are 0.
    var minWidths: [CGFloat]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = sizes(for: proposal.width, height: proposal.height, subviews: subviews)
        let total = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, subviews.count - 1))
        return CGSize(width: total, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = sizes(for: bounds.width, height: bounds.height, subviews: subviews)
        var x = bounds.minX
        for (view, size) in zip(subviews, sizes) {
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: size.width, height: bounds.height))
            x += size.width + spacing
        }
    }

    /// What each subview takes of its share: truncated text comes back
    /// narrower than offered, and the next one follows it at `spacing`.
    private func sizes(for available: CGFloat?, height: CGFloat?, subviews: Subviews) -> [CGSize] {
        zip(subviews, widths(for: available, subviews: subviews)).map { view, width in
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: height))
            return CGSize(width: min(size.width, width), height: size.height)
        }
    }

    /// The width each subview is given out of `available` (nil: unlimited).
    private func widths(for available: CGFloat?, subviews: Subviews) -> [CGFloat] {
        let ideals = subviews.map { $0.sizeThatFits(.unspecified).width }
        let sum = ideals.reduce(0, +)
        guard let available, sum > 0 else { return ideals }
        let room = max(0, available - spacing * CGFloat(max(0, subviews.count - 1)))
        guard sum > room else { return ideals }
        let floors = ideals.indices.map { min(ideals[$0], $0 < minWidths.count ? minWidths[$0] : 0) }
        // Too narrow even for the minimums: shrink those to fit rather than
        // overflow into the date column.
        let floorSum = floors.reduce(0, +)
        guard floorSum < room else { return floors.map { floorSum > 0 ? room * $0 / floorSum : 0 } }
        // Even shares, narrowest first so what one leaves goes to the rest;
        // then raise any share below its floor and take the difference from
        // the others in proportion to what they have above theirs.
        var widths = ideals
        var left = room
        for (n, i) in ideals.indices.sorted(by: { ideals[$0] < ideals[$1] }).enumerated() {
            widths[i] = min(ideals[i], left / CGFloat(ideals.count - n))
            left -= widths[i]
        }
        let deficit = widths.indices.reduce(CGFloat(0)) { $0 + max(0, floors[$1] - widths[$1]) }
        guard deficit > 0 else { return widths }
        let spare = widths.indices.reduce(CGFloat(0)) { $0 + max(0, widths[$1] - floors[$1]) }
        widths = widths.indices.map { i in
            if widths[i] <= floors[i] { return floors[i] }
            let above = widths[i] - floors[i]
            return floors[i] + max(0, above - (spare > 0 ? deficit * above / spare : 0))
        }
        return widths
    }
}

/// The highlight of a mirror row that just landed in the section: accent at 12%,
/// fading out over 0.6 s, once per flash.
struct UnreadFlashBackground: View {
    let sessionId: String
    @ObservedObject private var flashes = UnreadFlashStore.shared
    @State private var opacity: Double = 0
    @State private var seenToken: Int?

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.accentColor.opacity(opacity))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .allowsHitTesting(false)
            .onAppear { play(flashes.tokens[sessionId]) }
            .onChange(of: flashes.tokens[sessionId]) { play($0) }
    }

    private func play(_ token: Int?) {
        guard let token, token != seenToken else { return }
        seenToken = token
        IOS16TxnProbe.tag(.unreadFlash)
        opacity = 0.12
        withAnimation(.easeOut(duration: 0.6)) { opacity = 0 }
    }
}
