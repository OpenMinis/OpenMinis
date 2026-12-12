//
//  SessionRow.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  Session list rows and their parts: the category icon map, folder composed
//  icon, SessionRow, FolderSummaryLine, the Face ID lock effect,
//  RemoteSessionRow and the suspended ring.
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI

// MARK: - Session Row

/// category → (SF Symbol, color) for a session's list icon.
///
/// Single source of truth shared by `SessionRow`, `RemoteSessionRow`, and the
/// folder header's composed icon (which stacks the top members' glyphs). It
/// was previously duplicated as two identical private computed properties on
/// the row structs; the composed icon made a third copy untenable.
/// Pure function — safe to call from the `groupedSessions` aggregation pass.
func sessionCategoryIcon(for category: String?) -> (systemName: String, color: Color) {
    switch category {
    case "code":         return ("terminal.fill", .orange)
    case "writing":      return ("doc.text.fill", .blue)
    case "research":     return ("globe.americas.fill", .teal)
    case "analysis":     return ("chart.pie.fill", .indigo)
    case "creative":     return ("paintbrush.pointed.fill", .pink)
    case "chat":         return ("bubble.left.fill", .green)
    case "math":         return ("number.circle.fill", .purple)
    case "translation":  return ("character.bubble", .cyan)
    case "health":       return ("heart.fill", .red)
    case "finance":      return ("banknote.fill", .mint)
    case "travel":       return ("map.fill", .orange)
    case "education":    return ("book.closed.fill", .blue)
    case "design":       return ("paintpalette.fill", .pink)
    case "productivity": return ("calendar.badge.checkmark", .yellow)
    case "support":      return ("gearshape.fill", .brown)
    case "other":        return ("square.grid.2x2.fill", .gray)
    default:             return ("bubble.left.fill", .gray)
    }
}

/// The "grouped list" glyph from the user-provided asset: two rounded
/// square outlines on the left, four list lines on the right. Traced from
/// the 1024-unit SVG; squares are drawn as even-odd rings so the whole
/// glyph is a single fill (no stroke-vs-fill mixing).
struct GroupGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let u = rect.width / 1024.0

        func ring(x: CGFloat, y: CGFloat) {
            // Outer 325.8×325.8 with r 93; inner inset by the 46.5 stroke.
            let outer = CGRect(x: x * u, y: y * u, width: 325.8 * u, height: 325.8 * u)
            let inner = outer.insetBy(dx: 46.5 * u, dy: 46.5 * u)
            p.addRoundedRect(in: outer, cornerSize: CGSize(width: 93 * u, height: 93 * u), style: .continuous)
            p.addRoundedRect(in: inner, cornerSize: CGSize(width: 46.5 * u, height: 46.5 * u), style: .continuous)
        }
        func line(cy: CGFloat) {
            let r = CGRect(x: 558.5 * u, y: (cy - 23.27) * u, width: 325.8 * u, height: 46.5 * u)
            p.addRoundedRect(in: r, cornerSize: CGSize(width: 23.27 * u, height: 23.27 * u))
        }

        ring(x: 139.6, y: 139.6)
        ring(x: 139.6, y: 511.9)
        line(cy: 209.5)
        line(cy: 395.6)
        line(cy: 581.8)
        line(cy: 768.0)
        return p
    }
}

/// [PAR-261022-01] A group's avatar, WeChat style (Windows UI-261022-02/04
/// `member_tile`): a rounded square - session avatars are circles - on a light
/// grey tint, holding one small circle per member from `FolderGlyph.memberTile`
/// (the newest four, newest first) laid out by `cells`. An empty group shows
/// the grouped-list glyph. `spinsActive`: running members' cells turn (the
/// collapsed card, where the members' own rings are hidden).
struct FolderComposedIcon: View {
    let glyphs: [FolderGlyph]
    var diameter: CGFloat = 44
    /// [UI-261023-02] A member is running: a lit arc runs round the tile's
    /// border (`FolderLoadingBorder`).
    var isLoading = false
    /// [UI-261023-05] The border's colour; nil = the accent colour.
    var loadingTint: Color? = nil

    /// Tile fill: grey at 16% (light) / 22% (dark), like the Windows tile.
    private static let tileFill = Color(UIColor { traits in
        UIColor.systemGray.resolvedColor(with: traits)
            .withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.22 : 0.16)
    })

    /// (left, top, side) per member on the 44pt tile: 4pt inset, 2pt between
    /// cells. One member sits at a cell's size in the middle (filling the tile
    /// it read as a chat, not a group); two side by side; three as one centred
    /// on top and two below; four in a 2 x 2 grid. Windows `member_tile_cells`.
    static func cells(_ n: Int) -> [(x: CGFloat, y: CGFloat, side: CGFloat)] {
        let pad: CGFloat = 4, gap: CGFloat = 2
        let inner = 44 - 2 * pad
        let cell = (inner - gap) / 2
        let far = pad + cell + gap
        let mid = pad + (inner - cell) / 2
        switch n {
        case 0: return []
        case 1: return [(mid, mid, cell)]
        case 2: return [(pad, mid, cell), (far, mid, cell)]
        case 3: return [(mid, pad, cell), (pad, far, cell), (far, far, cell)]
        default: return [(pad, pad, cell), (far, pad, cell), (pad, far, cell), (far, far, cell)]
        }
    }

    var body: some View {
        let scale = diameter / 44
        let shape = RoundedRectangle(cornerRadius: 12 * scale, style: .continuous)
        ZStack(alignment: .topLeading) {
            shape.fill(Self.tileFill)
            if glyphs.isEmpty {
                GroupGlyphShape()
                    .fill(Color(UIColor.systemGray), style: FillStyle(eoFill: true))
                    .frame(width: diameter * 0.5, height: diameter * 0.5)
                    .frame(width: diameter, height: diameter)
            } else {
                let cells = Self.cells(glyphs.count)
                ForEach(Array(zip(glyphs, cells).enumerated()), id: \.offset) { _, pair in
                    let (glyph, cell) = pair
                    let side = cell.side * scale
                    ZStack {
                        Circle().fill(glyph.color.opacity(0.35))
                        Image(systemName: glyph.systemName)
                            .font(.system(size: side * 0.5))
                            .foregroundStyle(glyph.color)
                    }
                    .frame(width: side, height: side)
                    .offset(x: cell.x * scale, y: cell.y * scale)
                }
            }
        }
        .frame(width: diameter, height: diameter)
        .overlay {
            if isLoading {
                FolderLoadingBorder(cornerRadius: 12 * scale, lineWidth: 2 * scale,
                                    color: loadingTint ?? .accentColor)
            }
        }
    }
}

/// [UI-261023-02] A group's "a task is running" indicator: a faint ring
/// with a bright arc that fades into it, in `color` (UI-261023-05), travelling round the tile's
/// rounded border once every 1.4 s. Replaces the small spinning ring that
/// used to sit on a running member's cell, which was easy to miss.
///
/// The border is drawn inside the tile (`strokeBorder`), so it neither grows
/// the 44pt avatar column nor reaches the cells (4pt inset). It exists only
/// while a member runs; the timeline pauses when the scene is not active, and
/// a List row scrolled off screen leaves the hierarchy and stops with it.
/// Reduce Motion shows the ring lit and still.
struct FolderLoadingBorder: View {
    let cornerRadius: CGFloat
    var lineWidth: CGFloat = 2
    /// [UI-261023-05] The newest running member's avatar colour, or the accent.
    var color: Color = .accentColor

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let period: TimeInterval = 1.4

    /// [FIX-261107-07] No per-frame timeline on iOS 16.
    private static var stillOnThisOS: Bool {
        if #available(iOS 17, *) { return false }
        return true
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        // [FIX-261107-07] iOS 16 (INV-261104-04, crash B): the ring stays lit
        // and still, as with Reduce Motion. It was the only per-frame driver
        // always on screen in the iPad sidebar, ticking through every row
        // removal and scene-phase change - the two moments iOS 16 users
        // report the crash at. iOS 17+ is unchanged.
        let still = reduceMotion || Self.stillOnThisOS
        ZStack {
            shape.strokeBorder(color.opacity(still ? 0.9 : 0.25), lineWidth: lineWidth)
            if !still {
                TimelineView(.animation(minimumInterval: nil, paused: scenePhase != .active)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.period) / Self.period
                    shape.strokeBorder(
                        AngularGradient(
                            gradient: Gradient(stops: [
                                .init(color: color.opacity(0), location: 0),
                                .init(color: color.opacity(0), location: 0.55),
                                .init(color: color, location: 0.97),
                                .init(color: color.opacity(0), location: 1),
                            ]),
                            center: .center,
                            angle: .degrees(t * 360)),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// [UI-261109-badge-opaque] Mask for the 44pt avatar's running / suspended
/// ring: everything, minus a hole under the top-trailing unread dot (8pt at
/// offset -1, 1) and under the bottom-trailing corner badge (16pt at offset
/// 2, 2), each 1.5pt larger all round so the ring stops short of the badge.
struct BadgeCutout: View {
    var unreadDot: Bool
    var cornerBadge: Bool
    static let gap: CGFloat = 1.5

    var body: some View {
        Rectangle()
            .overlay(alignment: .topTrailing) {
                if unreadDot {
                    // Same centre as the 8pt dot: (44 - 1 - 4, 1 + 4).
                    Circle()
                        .frame(width: 8 + 2 * Self.gap, height: 8 + 2 * Self.gap)
                        .offset(x: -1 + Self.gap, y: 1 - Self.gap)
                        .blendMode(.destinationOut)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if cornerBadge {
                    Circle()
                        .frame(width: 16 + 2 * Self.gap, height: 16 + 2 * Self.gap)
                        .offset(x: 2 + Self.gap, y: 2 + Self.gap)
                        .blendMode(.destinationOut)
                }
            }
            .compositingGroup()
    }
}

struct SessionRow: View, Equatable {
    // [T-ios-session-list-equatable-jank] Custom Equatable so `.equatable()` at
    // the call site gates parent-driven re-evaluation on a CHEAP compare of just
    // the fields this row actually renders — instead of SwiftUI deep-comparing
    // the whole `ChatSession` value (the `let session` input). Post the
    // sessionsByIdCache fix, the HangDetector scroll stack still showed
    // AGGraphSetOutputValue → ChatSession.== recursion: it was THIS row's
    // whole-struct input being compared per transaction × visible rows.
    // Comparing only the rendered fields (all short) collapses that to a handful
    // of cheap, short-circuiting comparisons. The @ObservedObject trackers below
    // still drive in-place re-eval on running/lock/font changes (Equatable only
    // gates the parent-push path, not observed-object invalidation).
    static func == (lhs: SessionRow, rhs: SessionRow) -> Bool {
        lhs.session.id == rhs.session.id
            && lhs.session.title == rhs.session.title
            && lhs.session.lastMessage == rhs.session.lastMessage
            && lhs.session.updatedAt == rhs.session.updatedAt
            && lhs.session.pinnedAt == rhs.session.pinnedAt
            && lhs.session.category == rhs.session.category
            && lhs.session.source == rhs.session.source
            && lhs.session.remoteDeviceId == rhs.session.remoteDeviceId
            // [FEAT-261104-01] The auto-grouping glyph.
            && lhs.session.isAutoFiled == rhs.session.isAutoFiled
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.matchSnippet == rhs.matchSnippet
            && lhs.isActiveOverride == rhs.isActiveOverride
            && lhs.isSuspendedOverride == rhs.isSuspendedOverride
            && lhs.topInset == rhs.topInset
            && lhs.bottomInset == rhs.bottomInset
            && lhs.unreadSource == rhs.unreadSource
    }

    let session: ChatSession
    var isHighlighted: Bool = false
    var highlightQuery: String? = nil
    /// When set, replaces the generic `lastMessage` preview in the subtitle
    /// slot with this body-extracted snippet (~100 chars around the first
    /// hit). Only populated when the search hit was on message body —
    /// title matches keep the highlighted title in the title slot and fall
    /// back to `lastMessage` below. (T-search-highlight 8edb74f2)
    var matchSnippet: String? = nil
    /// Running / suspended state passed in as VALUES by the sidebar list so a
    /// flip changes this view's value and re-evaluates `body` in place (same
    /// ForEach identity — no cell rebuild / scroll jump). When nil (e.g. the
    /// bare `SessionRow(session:)` call site) we fall back to reading the
    /// observed trackers directly. [T-ios-ipad-sidebar-running-indicator-stale]
    var isActiveOverride: Bool? = nil
    var isSuspendedOverride: Bool? = nil
    /// [PAR-261022-01] Space above and below the avatar. A loose row keeps
    /// 12: its selection / press fill stays 2pt inside the row, so the avatar
    /// sits 10 from the fill on every side, as from the 6pt-inset fill's left.
    /// A row inside a group card is filled flush, so it takes 10 itself (and
    /// the last member 4 more below, the card's bottom gutter).
    var topInset: CGFloat = 12
    var bottomInset: CGFloat = 12
    /// [FEAT-261024-04] Non-nil: this is the chat's mirror row in the Unread
    /// section, and this is where the chat lives (shown as a small label).
    var unreadSource: UnreadPartition.Source? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var activityTracker = SessionActivityTracker.shared
    @ObservedObject private var concurrencyManager = SessionConcurrencyManager.shared
    @ObservedObject private var lockStore = SessionLockStore.shared
    // [T-ios-session-paused-badge] Observe the badge-state queue so a session's
    // "!" paused badge appears/clears in place (same row identity) when the
    // queue changes. The custom Equatable above gates only the parent-push
    // path; @ObservedObject still drives in-place re-eval on store changes.
    @ObservedObject private var badgeStore = SessionBadgeStore.shared
    /// [FEAT-261108-03] Chats holding a floating window opened while they
    /// were not on screen (an agent ran `minis-open --float`).
    @ObservedObject private var floatingBadges = FloatingPendingBadges.shared
    // [FEAT-261026-20] Publishes only when the set of waiting chats changes.
    @ObservedObject private var userAskIndex = UserAskPendingIndex.shared
    // Observe App Base font scale so the row re-evaluates when the user moves
    // the slider. The row's fonts use hardcoded `.system(size:)` which ignore
    // Dynamic Type, so we must explicitly multiply by the App Base scale.
    @ObservedObject private var fontSettings = FontSettings.shared

    init(session: ChatSession,
         isHighlighted: Bool = false,
         isActive: Bool? = nil,
         isSuspended: Bool? = nil,
         highlightQuery: String? = nil,
         matchSnippet: String? = nil,
         topInset: CGFloat = 12,
         bottomInset: CGFloat = 12,
         unreadSource: UnreadPartition.Source? = nil) {
        self.session = session
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.unreadSource = unreadSource
        self.isHighlighted = isHighlighted
        self.isActiveOverride = isActive
        self.isSuspendedOverride = isSuspended
        self.highlightQuery = highlightQuery
        self.matchSnippet = matchSnippet
    }

    private var isActive: Bool {
        isActiveOverride ?? activityTracker.isActive(session.id)
    }

    private var isSuspended: Bool {
        isSuspendedOverride ?? concurrencyManager.isSuspended(session.id)
    }

    /// True when the row should render the lock affordance — global
    /// toggle on, biometric supported, this session is in the locked set,
    /// AND the user hasn't unlocked it in the current run. Without the
    /// `isCurrentlyUnlocked` check, an already-unlocked session keeps
    /// rendering its title + last-message line blurred even though the
    /// detail view is freely accessible — the row blur outlived its
    /// purpose for the rest of the session.
    private var isVisuallyLocked: Bool {
        lockStore.isVisuallyLocked(session.id)
    }

    /// [FEAT-261026-20] A user_ask card in this chat is waiting for an answer.
    private var awaitsAnswer: Bool {
        userAskIndex.sessionIds.contains(session.id)
    }

    /// The transient badge to render for this row, after suppressing states that
    /// contradict the row's live activity.
    ///
    /// [T-ios-session-running-shows-pause-badge] A session that is actively
    /// running its agent loop (`isActive`, drawn with the SpinningRing) is by
    /// definition NOT paused — yet a transient `canResume=true` flip mid-run
    /// (interrupted-tail detection at load, a Stop case that then resumes, a
    /// background-suspend that's already back in-flight) can leave a stale
    /// `.paused` in the queue. The launch/foreground reconcile already excludes
    /// active sessions; do the same continuously at render so a spinning row can
    /// never also show ⏸. Non-`.paused` queue states are unaffected.
    private var visibleBadge: SessionBadgeState? {
        guard let badge = badgeStore.topCornerBadge(for: session.id) else { return nil }
        if badge == .paused && isActive { return nil }
        return badge
    }

    /// [T-ios-session-unread-badge] Whether to draw the top-trailing red unread
    /// dot — a background task finished and posted its notification, and the user
    /// hasn't opened the session yet. Independent of `visibleBadge` (the
    /// bottom-trailing corner badge), so an unread session can also show ⏸.
    private var showsUnreadDot: Bool {
        guard !isHighlighted else { return false }
        return badgeStore.hasUnread(for: session.id)
    }

    /// [UI-261109-badge-opaque] Whether a bottom-trailing badge is drawn
    /// (the same order as the overlay that draws it).
    private var showsCornerBadge: Bool {
        isVisuallyLocked || awaitsAnswer || visibleBadge != nil
            || floatingBadges.keys.contains(session.id)
            || session.source == "shortcut" || session.isRemote
    }

    /// [FEAT-261025-01] A mirror row whose chat has been read: it stays in
    /// the Unread section for a while, dimmed, and still opens the chat. The
    /// chat's own row is never drawn this way.
    /// [FEAT-261107-09] Recent mode: a running chat is drawn in the normal
    /// colour even after it was read (the spinner says why it is there).
    private var isReadMirror: Bool {
        guard unreadSource != nil, !badgeStore.hasUnread(for: session.id) else { return false }
        return !(UnreadPartition.mode == .recent && isActive)
    }

    var body: some View {
        HStack(spacing: 8) {
            // Provider icon with optional spinning/suspended ring
            providerIcon
                .frame(width: 44, height: 44)
                .background(iconBackgroundColor.opacity(isHighlighted ? 0.35 : 0.18))
                .clipShape(Circle())
                .overlay {
                    // [UI-261109-badge-opaque] The ring's stroke runs right
                    // under the unread dot and the corner badge; drawn
                    // through them the bright arc made the dot look
                    // translucent. The ring is cut away under each badge
                    // (plus a 1.5pt gap), whatever the row's background.
                    Group {
                        if isSuspended {
                            SuspendedRing(color: .yellow)
                                .frame(width: 42, height: 42)
                        } else if isActive {
                            SpinningRing(color: iconBackgroundColor)
                                .frame(width: 42, height: 42)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .mask(BadgeCutout(unreadDot: showsUnreadDot, cornerBadge: showsCornerBadge))
                }
                .overlay(alignment: .bottomTrailing) {
                    // Lock badge takes precedence over source / remote
                    // badges: the locked state is the most important
                    // affordance for the user when scanning the list.
                    if isVisuallyLocked {
                        badgeCircle(icon: "lock.fill", color: .gray)
                            .offset(x: 2, y: 2)
                    } else if awaitsAnswer {
                        // [FEAT-261026-20] A question waiting for an answer
                        // wins over ⏸: answering is what resumes the run.
                        // Shown while the run is active too (the loop is
                        // waiting on this card), unlike ⏸.
                        badgeCircle(icon: UserAskPendingIndex.glyph, color: .accentColor, iconSize: 8)
                            .offset(x: 2, y: 2)
                            .accessibilityLabel(AppLocalized("Waiting for your answer…"))
                    } else if let badge = visibleBadge {
                        // [T-ios-session-paused-badge] Transient queue states win
                        // over the source / iCloud badges. Head-of-queue is shown.
                        badgeCircle(for: badge)
                            .offset(x: 2, y: 2)
                    } else if floatingBadges.keys.contains(session.id) {
                        // [FEAT-261108-03] A floating window waits in this chat.
                        badgeCircle(icon: "pip.fill", color: .accentColor, iconSize: 8)
                            .offset(x: 2, y: 2)
                            .accessibilityLabel(AppLocalized("Floating window waiting"))
                    } else if session.source == "shortcut" {
                        badgeCircle(icon: "bolt.fill", color: .orange)
                            .offset(x: 2, y: 2)
                    } else if session.isRemote {
                        badgeCircle(icon: "icloud.fill", color: .blue, iconSize: 7)
                            .offset(x: 2, y: 2)
                    }
                }
                // [T-ios-session-unread-badge] Top-trailing red unread dot,
                // independent of the bottom-trailing corner badge above so an
                // unread session can also show ⏸ / iCloud without conflict.
                .overlay(alignment: .topTrailing) {
                    if showsUnreadDot {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                            .compositingGroup()
                            .offset(x: -1, y: 1)
                            // [FEAT-261024-04] The dot scales in when a chat
                            // turns unread and out when it is read. Inside
                            // the cell only: no List update.
                            // [UI-261109-badge-opaque] Scale only: never
                            // half-transparent over a running ring (Reduce
                            // Motion keeps its fade).
                            .transition(reduceMotion ? .opacity : .scale)
                    }
                }
                .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.7),
                           value: showsUnreadDot)

            // Title + subtitle. For locked sessions both lines are blurred
            // so neither the conversation topic nor the last message reads
            // as plain text in the list. The avatar and trailing lock-icon
            // overlay sit outside this VStack so they stay crisp.
            VStack(alignment: .leading, spacing: 4) {
                highlightedText(
                    session.title ?? "New Chat",
                    font: .system(size: fontSettings.scaledApp(16), weight: isReadMirror ? .regular : .semibold),
                    color: isReadMirror ? Color(UIColor.secondaryLabel) : Color(UIColor.label)
                )
                .lineLimit(1)

                if let snippet = matchSnippet, !snippet.isEmpty {
                    // During active search, prefer the body-match snippet over
                    // the generic lastMessage preview so the user can see WHY
                    // this session matched. Mirrors Android SessionListScreen
                    // 545d585. The snippet itself is also highlighted so the
                    // keyword stands out inside the ~100-char window.
                    highlightedText(
                        snippet,
                        font: .system(size: fontSettings.scaledApp(14)),
                        color: Color(UIColor.secondaryLabel)
                    )
                    .lineLimit(2)
                } else {
                    // [FIX-261026-10] An Unread mirror row's source tag sits
                    // before the last message, the two sharing the line, so
                    // the title above keeps the whole first line. (The
                    // section is off while searching: no tag by a snippet.)
                    TitleTagLayout(spacing: 6, minWidths: [UnreadSourceLabel.minWidth, fontSettings.scaledApp(14) * 3]) {
                        if let unreadSource, let label = UnreadSourceLabel(source: unreadSource) {
                            label
                        }
                        highlightedText(
                            session.lastMessage ?? "No messages yet",
                            font: .system(size: fontSettings.scaledApp(14)),
                            color: Color(UIColor.secondaryLabel)
                        )
                        .lineLimit(1)
                    }
                }
            }
            // Blur the locked content. Compared to the earlier hard
            // `.clipped()` rectangle, the rounded-rectangle clip + a
            // gentler radius + a soft horizontal fade at the trailing
            // edge let the obfuscated text dissolve into the row
            // background instead of presenting a crisp blurred block.
            //
            // [T-ios16-title-color] The modifier chain (blur+clipShape+mask)
            // is only applied while the session is actually locked. iOS 16's
            // SwiftUI renderer drains color saturation through a stack of
            // even-no-op effect modifiers (mask{Rectangle()} included), which
            // showed up as the session title rendering pale grey on iOS 16
            // while iOS 17+ kept it crisp black. Gating the whole effect
            // chain on the lock flag is the cheapest universal fix.
            .modifier(LockedRowEffect(isLocked: isVisuallyLocked))
            .opacity(isReadMirror ? 0.8 : 1)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isReadMirror)

            Spacer(minLength: 1)

            VStack(alignment: .trailing, spacing: 4) {
                // Date
                Text(relativeDate(session.updatedAt))
                    .font(.system(size: fontSettings.scaledApp(13)))
                    .foregroundStyle(Color(UIColor.tertiaryLabel))
                    // [FIX-261026-07] The title and tag give way first.
                    .fixedSize()
                if isVisuallyLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                } else if session.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                } else if session.isAutoFiled {
                    // [FEAT-261104-01] Put in its group by auto-grouping; the
                    // row menu says so and offers Remove from Group.
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(UIColor.tertiaryLabel))
                        .accessibilityLabel(Text("Added by Auto-Grouping"))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, topInset)
        .padding(.bottom, bottomInset)
        .contentShape(Rectangle())
        // [FEAT-261024-04] The one-off highlight of a mirror row that just
        // landed in the Unread section.
        .background {
            if unreadSource != nil { UnreadFlashBackground(sessionId: session.id) }
        }
        #if DEBUG
        // TEMPORARY height probe — confirms List self-sizing jitter source.
        // PreferenceKey fires on every real layout (incl. the self-size
        // correction), unlike onAppear which fires once pre-layout.
        .background(GeometryReader { g in
            Color.clear.preference(key: RowHeightKey.self, value: g.size.height)
        })
        .onPreferenceChange(RowHeightKey.self) { h in
            probeRowHeight(h, matchSnippet == nil ? "plain" : "snippet")
        }
        #endif
    }

    private func badgeCircle(icon: String, color: Color, iconSize: CGFloat = 9, size: CGFloat = 16) -> some View {
        Image(systemName: icon)
            .font(.system(size: iconSize, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color)
            .clipShape(Circle())
    }

    /// [T-ios-session-paused-badge] Maps a queued badge state to its corner
    /// badge. Reuses the same `badgeCircle` layout/size/position as the iCloud
    /// and lock badges so all session badges sit identically on the icon corner.
    @ViewBuilder
    private func badgeCircle(for state: SessionBadgeState) -> some View {
        switch state {
        case .paused:
            // Pause glyph (⏸), orange to distinguish from the blue iCloud badge.
            badgeCircle(icon: "pause.fill", color: .orange, iconSize: 8)
        case .iCloudSyncing:
            badgeCircle(icon: "icloud.fill", color: .blue, iconSize: 7)
        case .unread:
            // [T-ios-session-unread-badge] `.unread` renders as a separate
            // top-trailing red dot (see the .topTrailing overlay), never through
            // this bottom-trailing corner path. `topCornerBadge` filters it out
            // upstream, so this case is unreachable — render nothing defensively.
            EmptyView()
        }
    }

    @ViewBuilder
    private func highlightedText(_ text: String, font: Font, color: Color) -> some View {
        if let query = highlightQuery, !query.isEmpty,
           SearchKeywords.firstHit(in: text, terms: SearchKeywords.terms(query)) != nil {
            Text(Self.highlightedAttributedString(text: text, query: query, baseColor: color))
                .font(font)
        } else {
            Text(text).font(font).foregroundStyle(color)
        }
    }

    /// Build a SwiftUI `AttributedString` with `backgroundColor` painted on
    /// every case-insensitive occurrence of every keyword of `query`
    /// ([T-search-multi-keyword]: whitespace separates keywords, and a line
    /// holding several has all of them marked). Matches Android
    /// `highlightedAnnotatedString` (commit 545d585) — same theme-aware
    /// tint, same case-insensitive match, same span-style approach.
    /// (T-search-highlight 8edb74f2)
    static func highlightedAttributedString(text: String, query: String, baseColor: Color) -> AttributedString {
        PerfTrace.measure("SessionRow.highlightedAttributedString") {
            highlightedAttributedStringImpl(text: text, query: query, baseColor: baseColor)
        }
    }

    private static func highlightedAttributedStringImpl(text: String, query: String, baseColor: Color) -> AttributedString {
        var attr = AttributedString(text)
        attr.foregroundColor = baseColor
        guard !query.isEmpty else { return attr }
        let highlightBg = Color.accentColor.opacity(0.25)
        let totalChars = text.count
        for range in SearchKeywords.hitRanges(in: text, terms: SearchKeywords.terms(query)) {
            let lo = text.distance(from: text.startIndex, to: range.lowerBound)
            let hi = text.distance(from: text.startIndex, to: range.upperBound)
            // Clamp to attr length; `AttributedString.index(_:offsetByCharacters:)`
            // traps on out-of-range, so we guard up front. AttributedString
            // built from a Swift `String` shares the same character count
            // as `text.count` (grapheme-cluster clusters identical), so a
            // single bounds check is enough.
            guard lo >= 0, hi <= totalChars, lo < hi else { continue }
            let attrLo = attr.index(attr.startIndex, offsetByCharacters: lo)
            let attrHi = attr.index(attr.startIndex, offsetByCharacters: hi)
            let r = attrLo..<attrHi
            attr[r].backgroundColor = highlightBg
            attr[r].foregroundColor = Color.accentColor
            attr[r].inlinePresentationIntent = .stronglyEmphasized
        }
        return attr
    }


    private var categoryIcon: (systemName: String, color: Color) {
        sessionCategoryIcon(for: session.category)
    }

    @ViewBuilder
    private var providerIcon: some View {
        let icon = categoryIcon
        let size: CGFloat = (icon.systemName == "bubble.left.fill" || icon.systemName == "terminal.fill") ? 18 : 20
        Image(systemName: icon.systemName)
            .font(.system(size: size))
            .foregroundStyle(icon.color)
    }

    private var iconBackgroundColor: Color {
        categoryIcon.color
    }

    private func relativeDate(_ date: Date) -> String {
        PerfTrace.measure("SessionRow.relativeDate") {
            Self.relativeDateImpl(date)
        }
    }

    // [T-ios-sessionlist-time-i18n] Row timestamps were hardcoded English
    // ("Yesterday", "N min ago", raw "M/d") while the section headers around
    // them localize via LocalizedStringKey — a zh UI showed "昨天" headers
    // next to "Yesterday" row times. All four phrase keys already exist in
    // Localizable.xcstrings (8 locales); the weekday/short-date fall-backs
    // use localized format templates so e.g. zh renders 7月8日 instead of 7/8.
    // fileprivate (not private): FolderRowHeader shares this exact formatter —
    // a second hand-rolled variant is how the T-ios-sessionlist-time-i18n
    // drift happened the first time.
    static func relativeDateImpl(_ date: Date) -> String {
        let now = Date()
        let calendar = Calendar.current
        let seconds = Int(now.timeIntervalSince(date))
        if calendar.isDateInToday(date) {
            if seconds < 60 {
                return AppLocalized("Just now")
            } else if seconds < 3600 {
                let mins = seconds / 60
                return AppLocalized("\(mins) min ago")
            } else {
                let hrs = seconds / 3600
                return AppLocalized("\(hrs) hr ago")
            }
        } else if calendar.isDateInYesterday(date) {
            return AppLocalized("Yesterday")
        } else {
            let diff = calendar.dateComponents([.day], from: date, to: now)
            let formatter = DateFormatter()
            if let days = diff.day, days < 7 {
                formatter.setLocalizedDateFormatFromTemplate("EEEE")
            } else {
                formatter.setLocalizedDateFormatFromTemplate("Md")
            }
            return formatter.string(from: date)
        }
    }
}

/// Gate the blur + clip + gradient-mask trio on the lock flag so iOS 16
/// doesn't pay the always-on `.mask { Rectangle() }` color-drain cost
/// for unlocked rows (T-ios16-title-color). When unlocked, the row
/// renders with no extra effect modifiers at all.
/// [T-folder-summary-lock] A group's "N chats · <newest member title>" line.
/// The title is the newest member's, so when that member is Face ID locked it
/// is blurred exactly like the member's own row (`LockedRowEffect`) — it used
/// to read in plain text on the group card and in the Move-to-Group picker,
/// defeating the lock. Observes the lock store so it clears in place on unlock
/// and re-blurs on relock. Locked form: the SAME localized "%lld chats · %@"
/// formatted with an empty title (every locale ends in " · %@", so this is the
/// exact prefix, word order included), then the blurred title beside it.
struct FolderSummaryLine: View {
    let count: Int
    let title: String
    let sessionId: String?
    @ObservedObject private var lockStore = SessionLockStore.shared

    var body: some View {
        if let sessionId, lockStore.isVisuallyLocked(sessionId) {
            let noTitle = ""
            HStack(spacing: 4) {
                Text(verbatim: AppLocalized("\(count) chats · \(noTitle)")
                    .trimmingCharacters(in: .whitespaces))
                Text(verbatim: title)
                    .modifier(LockedRowEffect(isLocked: true))
            }
        } else {
            Text("\(count) chats · \(title)")
        }
    }
}

private struct LockedRowEffect: ViewModifier {
    let isLocked: Bool

    func body(content: Content) -> some View {
        if isLocked {
            content
                .blur(radius: 4)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black, location: 0.82),
                            .init(color: .black.opacity(0.0), location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
        } else {
            content
        }
    }
}

/// Row for a session synced from another device, with an iCloud badge on the icon.
struct RemoteSessionRow: View {
    let session: ChatSession

    var body: some View {
        HStack(spacing: 8) {
            // Category icon with iCloud badge
            providerIcon
                .frame(width: 44, height: 44)
                .background(iconColor.opacity(0.18))
                .clipShape(Circle())
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "icloud.fill")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 16, height: 16)
                        .background(Color.blue)
                        .clipShape(Circle())
                        .offset(x: 2, y: 2)
                }

            VStack(alignment: .leading, spacing: 4) {
                Text(session.title ?? "Untitled")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(UIColor.label))
                    .lineLimit(1)
                Text(session.updatedAt, style: .relative)
                    .font(.system(size: 14))
                    .foregroundStyle(Color(UIColor.secondaryLabel))
                    .lineLimit(1)
            }

            Spacer(minLength: 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private var categoryIcon: (systemName: String, color: Color) {
        sessionCategoryIcon(for: session.category)
    }

    private var iconColor: Color { categoryIcon.color }

    @ViewBuilder
    private var providerIcon: some View {
        let icon = categoryIcon
        let size: CGFloat = (icon.systemName == "bubble.left.fill" || icon.systemName == "terminal.fill") ? 18 : 20
        Image(systemName: icon.systemName)
            .font(.system(size: size))
            .foregroundStyle(icon.color)
    }
}

/// A dashed circle ring indicating a session is suspended (waiting for a concurrency slot).
private struct SuspendedRing: View {
    let color: Color

    var body: some View {
        Circle()
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
    }
}
