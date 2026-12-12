//
//  ComposerRoom.swift
//  Minis - chat page (AIChatView)
//
//  [FIX-261025-25] How much of the chat page is visible, and how tall a part
//  of the composer may grow inside it.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import SwiftUI
import UIKit

/// [FIX-261025-25] The chat page's visible area, measured live, and the one
/// rule every growable part of the composer is capped by.
///
/// The visible area is the region the composer overlay is laid out in: below
/// the status and navigation bars, above the home indicator and - whenever
/// the composer rides it - the keyboard (`ComposerVisibleAreaProbe`). It is measured, not derived
/// from the screen, so it follows rotation, Split View, Stage Manager, the
/// iPhone Duo's inner and outer screens and the keyboard without any of them
/// being special-cased, and it changes - publishing a new value - whenever
/// any of them does.
///
/// Held by AIChatView in `@State` (which does not observe it); the views
/// that are capped by it observe it.
@MainActor
final class ComposerRoom: ObservableObject {
    /// The visible area, global coordinates. Zero until first measured.
    @Published private(set) var visible: CGRect = .zero

    /// [FIX-261027-04] The voice panel's transcript editor needs the room the
    /// tool preview above the composer takes: the preview leaves the page
    /// (`ComposerYieldCollapse`) until editing ends. Set by the voice panel.
    @Published var toolPreviewYielded = false

    /// Share of the visible height the composer may take, leaving the rest
    /// for the conversation it is part of.
    nonisolated static let composerShare: CGFloat = 0.85

    /// Name of the composer stack's (tool preview + input bar) coordinate
    /// space, which a part measures its offset from the stack's top in.
    nonisolated static let stackSpace = "composerStack"

    /// The probe's frame (SwiftUI, global) and the bars' bottom edge
    /// (UIKit, window space); `visible` is the frame below that edge.
    private var probeFrame: CGRect = .zero
    private var barsBottom: CGFloat = 0
    /// The UIKit half of the probe, read for the bars' bottom edge.
    weak var insetView: ComposerVisibleAreaProbe.InsetView?

    func setProbeFrame(_ frame: CGRect) {
        probeFrame = frame
        refreshBarsBottom()
        publish()
    }

    /// Where the status and navigation bars end: the top of the safe area of
    /// the view controller the chat is shown in. Read from the controller's
    /// own view, which UIKit lays out on every rotation and resize - the
    /// probe view itself is not always laid out again.
    func refreshBarsBottom() {
        guard let view = insetView, let window = view.window else { return }
        var responder: UIResponder? = view
        while let r = responder, !(r is UIViewController) { responder = r.next }
        guard let host = (responder as? UIViewController)?.view else { return }
        barsBottom = host.convert(CGPoint(x: 0, y: host.safeAreaInsets.top), to: window).y
        publish()
    }

    private func publish() {
        guard probeFrame.height > 0 else { return }
        let top = max(probeFrame.minY, barsBottom)
        let rect = CGRect(x: probeFrame.minX, y: top, width: probeFrame.width,
                          height: max(0, probeFrame.maxY - top))
        guard abs(rect.minY - visible.minY) > 0.5 || abs(rect.height - visible.height) > 0.5
                || abs(rect.width - visible.width) > 0.5 else { return }
        visible = rect
    }

    /// Smallest change of a cap worth applying.
    nonisolated static let settleTolerance: CGFloat = 2

    /// The cap to apply next, or nil to keep `current`. Applying a cap moves
    /// the composer, and pixel rounding can move the part's bottom edge by a
    /// fraction of a point with it - enough, with the keyboard up, for the
    /// next measurement to differ by a point, flip the edge back, and loop
    /// (seen on the iPhone simulator: 482 / 483 alternating every frame).
    /// Changes under `settleTolerance` are therefore ignored; anything real -
    /// rotation, keyboard, another screen - is far larger.
    nonisolated static func settle(_ measured: CGFloat, over current: CGFloat?) -> CGFloat? {
        guard let current else { return measured }
        return abs(measured - current) >= settleTolerance ? measured : nil
    }

    /// How tall a part of the composer may become so that the composer - its
    /// top `chromeAbove` points above the part's top - reaches no higher than
    /// `share` of the visible height above the visible area's bottom.
    ///
    /// The composer is pinned at the bottom and grows upward, so the part's
    /// bottom edge (`partBottom`, global) and what sits above it stay where
    /// they are as it grows: neither input depends on the height being
    /// capped, which keeps the cap from feeding back into itself. Nil until
    /// the visible area has been measured.
    func maxHeight(partBottom: CGFloat, chromeAbove: CGFloat,
                   share: CGFloat = ComposerRoom.composerShare) -> CGFloat? {
        guard visible.height > 0 else { return nil }
        let topLimit = visible.maxY - share * visible.height
        return partBottom - max(0, chromeAbove) - topLimit
    }

    /// [FIX-261026-01] How tall a part may become when the box it sits in -
    /// `chrome` points of it being everything but the part - may take no
    /// more than `share` of the visible height. For the composer's text
    /// field, whose bottom edge is not a fixed point to measure from (the
    /// box is squeezed once the page is full, and the field moves with it).
    func maxHeight(chrome: CGFloat, share: CGFloat = ComposerRoom.composerShare) -> CGFloat? {
        guard visible.height > 0 else { return nil }
        return Self.maxHeight(visibleHeight: visible.height, chrome: chrome, share: share)
    }

    /// The same, for a visible height the caller holds (AIChatView keeps an
    /// animated copy).
    nonisolated static func maxHeight(visibleHeight: CGFloat, chrome: CGFloat,
                                      share: CGFloat = ComposerRoom.composerShare) -> CGFloat {
        share * visibleHeight - max(0, chrome)
    }
}

/// [FIX-261027-04] Takes a part of the composer stack (the tool preview) off
/// the page without removing it from the view tree, so it comes back as it
/// was: no height, clipped, invisible and untouchable while `collapsed`;
/// unchanged - no frame, no clip - otherwise.
struct ComposerYieldCollapse: ViewModifier {
    let collapsed: Bool

    func body(content: Content) -> some View {
        content
            .frame(height: collapsed ? 0 : nil, alignment: .bottom)
            .clipShape(YieldClip(active: collapsed))
            .opacity(collapsed ? 0 : 1)
            .allowsHitTesting(!collapsed)
            .accessibilityHidden(collapsed)
            .animation(.easeInOut(duration: 0.2), value: collapsed)
    }

    /// The part's bounds while collapsed; a rect far beyond them otherwise,
    /// so the preview window drawn above the bar is not cut.
    private struct YieldClip: Shape {
        var active: Bool

        func path(in rect: CGRect) -> Path {
            Path(active ? rect : rect.insetBy(dx: -10_000, dy: -10_000))
        }
    }
}

/// [FIX-261025-25] Measures `ComposerRoom.visible`. Fills the chat page in an
/// overlay of the message area.
///
/// The frame comes from SwiftUI, which reports it on every rotation, window
/// resize, change of the Duo's screen and keyboard move: the overlay is laid
/// out above the home indicator, and above the keyboard whenever the
/// composer avoids it, so its bottom edge is where the composer's is. The top
/// edge needs UIKit: on this layer SwiftUI reports neither the navigation
/// bar nor the status bar as safe area (the list runs up behind them), while
/// the hosting view controller's safe area starts below both
/// (`ComposerRoom.refreshBarsBottom`).
struct ComposerVisibleAreaProbe: UIViewRepresentable {
    let room: ComposerRoom

    /// The probe with its frame observed.
    static func measuring(room: ComposerRoom) -> some View {
        ComposerVisibleAreaProbe(room: room)
            .allowsHitTesting(false)
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { [room] frame in
                room.setProbeFrame(frame)
                // Again once UIKit has finished the layout that moved it.
                DispatchQueue.main.async { [room] in room.refreshBarsBottom() }
            }
    }

    func makeUIView(context: Context) -> InsetView {
        let view = InsetView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.room = room
        room.insetView = view
        return view
    }

    func updateUIView(_ uiView: InsetView, context: Context) {
        uiView.room = room
        room.insetView = uiView
    }

    final class InsetView: UIView {
        weak var room: ComposerRoom?

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            DispatchQueue.main.async { [weak room] in room?.refreshBarsBottom() }
        }
    }
}
