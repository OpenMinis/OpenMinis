//
//  VerticalBarProbe.swift
//  Minis
//
//  [UI-261025-03] Whether the system puts this window's bars in its vertical
//  bar (iPhone Duo), for SwiftUI views.
//

import SwiftUI
import UIKit

/// [UI-261025-03] Reports whether the system currently uses its vertical bar
/// for this window - `UITraitCollection.verticalBarEdge` (iOS 27.1) is
/// leading or trailing: iPhone Duo's outer screen, its inner screen in
/// landscape. False on every other device, posture and system, where the
/// value is `.unspecified`. SwiftUI has no environment value for it, so a
/// zero-size UIKit view reads the trait and follows its changes (fold,
/// unfold, rotate).
///
/// The view keeps the Binding only, never the SwiftUI view that owns the
/// state (the stale-view-copy crash family), and writes on the next run loop
/// turn, never during a SwiftUI update.
struct VerticalBarProbe: UIViewRepresentable {
    @Binding var usesVerticalBar: Bool

    final class ProbeView: UIView {
        var onChange: ((Bool) -> Void)?
        private var last: Bool?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isHidden = true
            if #available(iOS 27.1, *) {
                registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
                    (probe: ProbeView, _: UITraitCollection) in
                    probe.report()
                }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { report() }
        }

        func report() {
            var vertical = false
            if #available(iOS 27.1, *) {
                vertical = traitCollection.verticalBarEdge != .unspecified
            }
            guard vertical != last else { return }
            last = vertical
            let onChange = onChange
            DispatchQueue.main.async { onChange?(vertical) }
        }
    }

    /// [FIX-261027-01] The same answer read from the foreground scene's key
    /// window right now, to seed the state the probe will keep up to date
    /// (the probe itself only reports once it is in a window, a run loop
    /// turn later). False before iOS 27.1 and when no scene is connected yet.
    @MainActor
    static func sceneUsesVerticalBar() -> Bool {
        guard #available(iOS 27.1, *), let scene = SceneMetrics.activeWindowScene() else { return false }
        let traits = scene.keyWindow?.traitCollection ?? scene.traitCollection
        return traits.verticalBarEdge != .unspecified
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        let binding = $usesVerticalBar
        view.onChange = { value in
            if binding.wrappedValue != value { binding.wrappedValue = value }
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ProbeView, context: Context) -> CGSize? {
        .zero
    }
}
