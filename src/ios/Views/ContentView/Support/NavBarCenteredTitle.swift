//
//  NavBarCenteredTitle.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  Keeps a `.principal` toolbar item on the navigation bar's centre line.
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI
import UIKit

/// [FEAT-261020-10] Centres `content` on the navigation bar, not on the space
/// UIKit hands the principal item.
///
/// UIKit gives `.principal` the gap between the leading and trailing items.
/// The sidebar bar has one button on the leading side (gear) and up to two on
/// the trailing side (alarm, terminal menu), so that gap - and anything
/// centred in it - sits left of the screen's centre line. A `maxWidth:
/// .infinity` frame only centres within the gap.
///
/// This view still claims the whole gap, then measures how far the gap's
/// centre is from the bar's centre (a UIKit probe, since SwiftUI cannot see
/// the bar's frame from inside a toolbar item) and shifts the content back by
/// that much. To keep the shifted content clear of the buttons it is offered
/// only the width that is free on both sides of the centre line; content that
/// adapts to width gets narrower there (the name scales and truncates, the
/// network pills drop their names via their own ViewThatFits).
///
/// When the content does not fit that symmetric width (long localized pill
/// states with the alarm button showing), or the width is too small to be
/// useful (`minCentredWidth`, a narrow iPad sidebar column), centring gives
/// way: the content keeps its width and the shift is capped at the slack on
/// each side - as close to the centre line as it gets without running under
/// a button, and never further off than the old gap-centred placement.
///
/// The bar is the column's bar, so in a split view the content centres on the
/// sidebar column, which is where the eye expects it.
struct NavBarCenteredTitle<Content: View>: View {
    @ViewBuilder var content: Content

    /// Bar centre minus this item's centre, in points (window coordinates).
    @State private var barOffset: CGFloat = 0

    var body: some View {
        BarCentreLayout(barOffset: barOffset) {
            content
        }
        .background {
            NavBarCentreProbe { delta in
                if abs(delta - barOffset) >= 0.5 { barOffset = delta }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Places one subview on the bar's centre line. A Layout, not frames and
/// offsets driven by measured state: the size it reports depends only on the
/// width UIKit proposes, never on `barOffset`. Otherwise shifting the content
/// changes the item's ideal size, UIKit moves the item, the probe reports a
/// new offset, and the bar never settles (seen on device as a hung main
/// thread after popping back to the list).
private struct BarCentreLayout: Layout {
    var barOffset: CGFloat

    /// Below this, centring on the bar would squeeze the content too much.
    private static var minCentredWidth: CGFloat { 120 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified)
        // Claim the whole width offered, like `.frame(maxWidth: .infinity)`.
        let width: CGFloat
        if let w = proposal.width, w.isFinite { width = w } else { width = ideal.width }
        let height = child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let centred = bounds.width - 2 * abs(barOffset)
        // The width the content takes when offered only the space free on
        // both sides of the centre line. Content that adapts (name scales,
        // pills go compact) usually fits; a fixed-size row may not.
        let fitted = child.sizeThatFits(ProposedViewSize(width: centred, height: bounds.height)).width
        let childWidth: CGFloat
        let shift: CGFloat
        if centred >= Self.minCentredWidth, fitted <= centred + 0.5 {
            childWidth = fitted
            shift = barOffset
        } else {
            // Centred, it would run under a button: keep the width and cap
            // the shift at the slack, getting as close to centre as fits.
            childWidth = min(child.sizeThatFits(ProposedViewSize(width: bounds.width, height: bounds.height)).width, bounds.width)
            let slack = max(0, (bounds.width - childWidth) / 2)
            shift = min(max(barOffset, -slack), slack)
        }
        child.place(at: CGPoint(x: (bounds.midX + shift).rounded(), y: bounds.midY),
                    anchor: .center,
                    proposal: ProposedViewSize(width: childWidth, height: bounds.height))
    }
}

/// Reports the horizontal distance from its own centre to the centre of the
/// enclosing `UINavigationBar`. Reports 0 when it is not inside a bar.
private struct NavBarCentreProbe: UIViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.onChange = onChange
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onChange = onChange
        uiView.setNeedsLayout()
    }

    final class ProbeView: UIView {
        var onChange: ((CGFloat) -> Void)?
        private var last: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportAndRecheck()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportAndRecheck()
        }

        /// The bar can move this item without resizing it (a push / pop
        /// transition, a button appearing beside it), which does not lay this
        /// view out again. One delayed re-check after each layout catches the
        /// settled position; it does not schedule further checks.
        private func reportAndRecheck() {
            report()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.report() }
        }

        private func report() {
            guard window != nil else { return }
            var bar: UIView? = superview
            while let v = bar, !(v is UINavigationBar) { bar = v.superview }
            var delta: CGFloat = 0
            if let bar {
                let barMid = bar.convert(CGPoint(x: bar.bounds.midX, y: 0), to: nil).x
                let ownMid = convert(CGPoint(x: bounds.midX, y: 0), to: nil).x
                delta = barMid - ownMid
            }
            guard delta != last else { return }
            last = delta
            // Not during layout: the callback writes SwiftUI state.
            DispatchQueue.main.async { [weak self] in self?.onChange?(delta) }
        }
    }
}
