//
//  SidebarResizeHandle.swift
//  Minis
//
//  [UI-261025-04] The boundary between the two columns: a separator line
//  and a grip that drags the list column wider or narrower.
//

import SwiftUI

/// [UI-261025-04] Drawn at the trailing edge of the list column in two
/// columns (iPad, iPhone Duo's inner screen): a hairline in the system
/// separator colour, so the two columns read as two, and a small capsule grip
/// on it.
///
/// [UI-261025-09] As Notes draws it: the line IS the boundary - on the
/// column's trailing edge, not inset into it (it used to sit 12 pt in and
/// cut through the right edge of the group cards, whose margins are already
/// symmetric about the column) - and runs the full height, through the
/// status bar and the column's toolbar to the bottom. The grip sits on the
/// line's inner side at mid height, inside the list's trailing margin.
/// Shown only while the columns are side by side (SplitColumnsProbe).
///
/// Dragging the grip sideways resizes the list column between
/// `minWidth` and half the window; the width is kept (`committed`, stored by
/// the owner) when the drag ends, and `live` carries it while dragging.
///
/// Only the grip takes touches - the line lets them through to the list, so
/// the rows' trailing edge stays tappable. The drag is measured in the global
/// space, which does not move while the column it sits in resizes.
struct SidebarResizeHandle: View {
    @Binding var committed: Double
    @Binding var live: CGFloat?

    static let minWidth: CGFloat = 280

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.displayScale) private var displayScale
    @State private var dragStart: CGFloat?

    /// Half the window, never less than the minimum.
    static var maxWidth: CGFloat {
        max(minWidth, SceneMetrics.bounds.width * 0.5)
    }

    static func clamp(_ width: CGFloat) -> CGFloat {
        min(max(width, minWidth), maxWidth)
    }

    /// The grip's touch target: narrow, inside the list's trailing margin.
    static let gripTouchWidth: CGFloat = 14

    var body: some View {
        ZStack(alignment: .trailing) {
            Rectangle()
                .fill(Color(UIColor.separator))
                .frame(width: 1 / max(displayScale, 1))
                .frame(maxHeight: .infinity)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            Capsule()
                .fill(Color(UIColor.tertiaryLabel))
                .frame(width: 4, height: 40)
                .opacity(dragStart == nil ? 0.8 : 1)
                // Flush against the line, inside the list's trailing margin
                // (the group cards keep ~6 pt from the boundary on iPad), so
                // it never sits over a card's edge.
                .padding(.trailing, 1)
                // Wider and taller than drawn, for a finger; ends at the line.
                .frame(width: Self.gripTouchWidth, height: 72, alignment: .trailing)
                .contentShape(Rectangle())
                .gesture(drag)
                .accessibilityElement()
                .accessibilityLabel(AppLocalized("Resize sidebar"))
                .accessibilityAdjustableAction { direction in
                    let step: CGFloat = 40
                    let base = CGFloat(committed)
                    let next = direction == .increment ? base + step : base - step
                    committed = Double(Self.clamp(next))
                }
        }
        .frame(width: Self.gripTouchWidth)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { value in
                let start = dragStart ?? CGFloat(committed)
                if dragStart == nil { dragStart = start }
                // Global x grows rightwards; the list column widens towards
                // its trailing side, which is leftwards right-to-left.
                let dx = layoutDirection == .rightToLeft ? -value.translation.width
                                                         : value.translation.width
                live = Self.clamp(start + dx)
            }
            .onEnded { _ in
                if let width = live { committed = Double(width) }
                live = nil
                dragStart = nil
            }
    }
}

/// [UI-261025-09] Whether the split view's two columns are side by side -
/// the list column beside the detail, both fully visible - as opposed to the
/// list as a drawer over a dimmed detail (portrait iPad, iPhone Duo's inner
/// screen when narrow), collapsed into one column, or the list hidden. Read
/// from the hosting UISplitViewController's displayMode / isCollapsed - the
/// actual column state, not the device - by a zero-size view in the list
/// column, which re-reads it whenever it lays out, moves to a window or the
/// size class changes, and once more after a transition settles (a
/// drawer opening or closing is animated).
///
/// The view keeps the Binding only and writes on the next run loop turn,
/// never during a SwiftUI update (as VerticalBarProbe).
///
/// [FIX-261026-05] It also reports whether the list is a drawer over the
/// detail (`drawer`), read from the same display mode.
struct SplitColumnsProbe: UIViewRepresentable {
    @Binding var sideBySide: Bool
    @Binding var drawer: Bool
    /// [UI-261029-01] Given this probe, to answer for the chat page.
    var presence: ListDrawerPresence?

    final class ProbeView: UIView {
        var onChange: ((Bool, Bool) -> Void)?
        private var last: (sideBySide: Bool, drawer: Bool)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isHidden = true
            if #available(iOS 17.0, *) {
                registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (probe: ProbeView, _: UITraitCollection) in
                    probe.reportSoon()
                }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { reportSoon() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        /// Now, and again once a column transition has had time to finish.
        func reportSoon() {
            report()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.report() }
        }

        func report() {
            let mode = Self.displayMode(from: self)
            let value = (sideBySide: mode.map(Self.isSideBySide) ?? false,
                         drawer: mode.map(Self.isDrawer) ?? false)
            guard value.sideBySide != last?.sideBySide || value.drawer != last?.drawer else { return }
            last = value
            let onChange = onChange
            DispatchQueue.main.async { onChange?(value.sideBySide, value.drawer) }
        }

        /// The hosting split view's display mode, nil when it is collapsed
        /// into one column or not found.
        static func displayMode(from view: UIView) -> UISplitViewController.DisplayMode? {
            var responder: UIResponder? = view
            while let r = responder {
                if let split = (r as? UIViewController)?.splitViewController {
                    return split.isCollapsed ? nil : split.displayMode
                }
                responder = r.next
            }
            return nil
        }

        static func isSideBySide(_ mode: UISplitViewController.DisplayMode) -> Bool {
            switch mode {
            case .oneBesideSecondary, .twoBesideSecondary, .twoDisplaceSecondary:
                return true
            default:
                // secondaryOnly (list hidden), oneOverSecondary /
                // twoOverSecondary (a drawer over the detail).
                return false
            }
        }

        static func isDrawer(_ mode: UISplitViewController.DisplayMode) -> Bool {
            mode == .oneOverSecondary || mode == .twoOverSecondary
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        presence?.probe = view
        let sideBySide = $sideBySide
        let drawer = $drawer
        view.onChange = { side, over in
            if sideBySide.wrappedValue != side { sideBySide.wrappedValue = side }
            if drawer.wrappedValue != over { drawer.wrappedValue = over }
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        presence?.probe = uiView
        uiView.reportSoon()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ProbeView, context: Context) -> CGSize? {
        .zero
    }
}

/// [UI-261029-01] Whether the list is a drawer open over the chat, for the
/// chat page (the detail column), which must not raise the keyboard by itself
/// over it. Read-only: it reads the split view's display mode through the
/// probe at the moment it is asked - the same `isDrawer` as
/// `splitListIsDrawer` - instead of a copy of that state, so a drawer that
/// has just closed (a chat chosen in it) is already reported closed, and
/// nothing on the chat page re-renders when the drawer opens or closes.
///
/// Side by side, collapsed into one column or with the list hidden it is
/// false; the one-column stack has no probe and no presence at all.
final class ListDrawerPresence {
    weak var probe: UIView?

    var isOpen: Bool {
        guard let probe, let mode = SplitColumnsProbe.ProbeView.displayMode(from: probe) else { return false }
        return SplitColumnsProbe.ProbeView.isDrawer(mode)
    }
}

private struct ListDrawerPresenceKey: EnvironmentKey {
    static let defaultValue: ListDrawerPresence? = nil
}

extension EnvironmentValues {
    /// [UI-261029-01] Set on the split view's detail column only.
    var listDrawerPresence: ListDrawerPresence? {
        get { self[ListDrawerPresenceKey.self] }
        set { self[ListDrawerPresenceKey.self] = newValue }
    }
}
